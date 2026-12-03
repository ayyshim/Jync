package hub

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"dev.jync/server/internal/protocol"
	"dev.jync/server/internal/ws"
)

// Minimal RFC 6455 client helper for end-to-end tests (zero external deps).
func dialTestWS(t *testing.T, httpURL, path string) (net.Conn, *bufio.Reader) {
	t.Helper()
	host := strings.TrimPrefix(httpURL, "http://")
	conn, err := net.DialTimeout("tcp", host, 2*time.Second)
	if err != nil {
		t.Fatalf("dial ws tcp: %v", err)
	}
	var keyBytes [16]byte
	_, _ = rand.Read(keyBytes[:])
	key := base64.StdEncoding.EncodeToString(keyBytes[:])

	req := "GET " + path + " HTTP/1.1\r\n" +
		"Host: " + host + "\r\n" +
		"Upgrade: websocket\r\n" +
		"Connection: Upgrade\r\n" +
		"Sec-WebSocket-Key: " + key + "\r\n" +
		"Sec-WebSocket-Version: 13\r\n\r\n"
	if _, err := conn.Write([]byte(req)); err != nil {
		t.Fatalf("write ws upgrade: %v", err)
	}
	br := bufio.NewReader(conn)
	statusLine, err := br.ReadString('\n')
	if err != nil || !strings.Contains(statusLine, "101") {
		t.Fatalf("unexpected ws status line: %q err=%v", statusLine, err)
	}
	for {
		line, err := br.ReadString('\n')
		if err != nil {
			t.Fatalf("read ws header: %v", err)
		}
		if line == "\r\n" {
			break
		}
	}
	return conn, br
}

func writeMaskedClientBinary(t *testing.T, conn net.Conn, payload []byte) {
	t.Helper()
	var buf bytes.Buffer
	buf.WriteByte(0x80 | ws.OpBinary)
	n := len(payload)
	switch {
	case n < 126:
		buf.WriteByte(0x80 | byte(n))
	default:
		buf.WriteByte(0x80 | 126)
		var ext [2]byte
		binary.BigEndian.PutUint16(ext[:], uint16(n))
		buf.Write(ext[:])
	}
	mask := [4]byte{0x12, 0x34, 0x56, 0x78}
	buf.Write(mask[:])
	masked := make([]byte, n)
	for i := range payload {
		masked[i] = payload[i] ^ mask[i%4]
	}
	buf.Write(masked)
	if _, err := conn.Write(buf.Bytes()); err != nil {
		t.Fatalf("write client ws frame: %v", err)
	}
}

func readServerBinary(t *testing.T, br *bufio.Reader) []byte {
	t.Helper()
	var h [2]byte
	if _, err := io.ReadFull(br, h[:]); err != nil {
		t.Fatalf("read server ws header: %v", err)
	}
	length := int(h[1] & 0x7F)
	if length == 126 {
		var ext [2]byte
		if _, err := io.ReadFull(br, ext[:]); err != nil {
			t.Fatalf("read server ws ext len: %v", err)
		}
		length = int(binary.BigEndian.Uint16(ext[:]))
	}
	payload := make([]byte, length)
	if _, err := io.ReadFull(br, payload); err != nil {
		t.Fatalf("read server ws payload: %v", err)
	}
	return payload
}

func TestHubEndToEndUDPWebSocketAndREST(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	h := New(Config{
		HTTPAddr: "127.0.0.1:0",
		UDPAddr:  "127.0.0.1:0",
		ADBPath:  "/nonexistent-adb-for-test",
	})
	if err := h.startUDPServer(ctx); err != nil {
		t.Fatalf("startUDPServer failed: %v", err)
	}
	defer h.Stop()

	ts := httptest.NewServer(h.Handler())
	defer ts.Close()

	// 1. Health check endpoint
	resp, err := http.Get(ts.URL + "/api/health")
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("health check failed: status=%v err=%v", resp, err)
	}
	resp.Body.Close()

	// 2. Connect Mac client (/ws/mac) & Android Direct LAN client (/ws/android)
	macConn, macBR := dialTestWS(t, ts.URL, "/ws/mac")
	defer macConn.Close()

	andConn, andBR := dialTestWS(t, ts.URL, "/ws/android?token="+h.TokenHex())
	defer andConn.Close()

	// 3. Test Direct LAN UDP Ping -> Pong + Trackpad Input -> Mac WS routing
	udpAddr := h.udpConn.LocalAddr().(*net.UDPAddr)
	udpClient, err := net.DialUDP("udp4", nil, udpAddr)
	if err != nil {
		t.Fatalf("dial udp: %v", err)
	}
	defer udpClient.Close()

	pingPayload := []byte(`{"timestampMs":123456}`)
	pingFrame := protocol.WireFrame{Channel: protocol.ChanControl, Type: protocol.CtrlPing, Sequence: 1, Payload: pingPayload}
	if _, err := udpClient.Write(protocol.EncodeUDPPacket(h.Token8(), pingFrame)); err != nil {
		t.Fatalf("write udp ping: %v", err)
	}
	_ = udpClient.SetReadDeadline(time.Now().Add(2 * time.Second))
	pongBuf := make([]byte, 1024)
	n, err := udpClient.Read(pongBuf)
	if err != nil {
		t.Fatalf("read udp pong: %v", err)
	}
	_, pongFrame, err := protocol.DecodeUDPPacket(pongBuf[:n])
	if err != nil || pongFrame.Type != protocol.CtrlPong || !bytes.Equal(pongFrame.Payload, pingPayload) {
		t.Fatalf("unexpected udp pong: %+v err=%v", pongFrame, err)
	}

	// Send UDP mouse move -> must arrive on /ws/mac
	moveFrame := protocol.WireFrame{Channel: protocol.ChanInput, Type: 0x10, Sequence: 2, Payload: []byte{0x00, 0x0A, 0xFF, 0xF6}}
	if _, err := udpClient.Write(protocol.EncodeUDPPacket(h.Token8(), moveFrame)); err != nil {
		t.Fatalf("write udp mouse move: %v", err)
	}
	_ = macConn.SetReadDeadline(time.Now().Add(2 * time.Second))
	rawMac := readServerBinary(t, macBR)
	gotMove, err := protocol.DecodeFrame(rawMac)
	if err != nil || gotMove.Channel != protocol.ChanInput || !bytes.Equal(gotMove.Payload, moveFrame.Payload) {
		t.Fatalf("mac did not receive udp mouse move: %+v err=%v", gotMove, err)
	}

	// 4. Send DECK_STATE from Mac -> must arrive on Android WS AND be cached by GET /api/deck
	deckPayload := []byte(`{"apps":[{"bundleId":"com.apple.Safari","name":"Safari","isRunning":true}]}`)
	deckFrame := protocol.WireFrame{Channel: protocol.ChanControl, Type: protocol.CtrlDeckState, Sequence: 3, Payload: deckPayload}
	writeMaskedClientBinary(t, macConn, deckFrame.Encode())

	_ = andConn.SetReadDeadline(time.Now().Add(2 * time.Second))
	rawAnd := readServerBinary(t, andBR)
	gotDeck, err := protocol.DecodeFrame(rawAnd)
	if err != nil || gotDeck.Type != protocol.CtrlDeckState || !bytes.Equal(gotDeck.Payload, deckPayload) {
		t.Fatalf("android did not receive deck state: %+v err=%v", gotDeck, err)
	}

	deckResp, err := http.Get(ts.URL + "/api/deck")
	if err != nil {
		t.Fatalf("GET /api/deck failed: %v", err)
	}
	defer deckResp.Body.Close()
	var parsed map[string]any
	if err := json.NewDecoder(deckResp.Body).Decode(&parsed); err != nil {
		t.Fatalf("decode /api/deck json: %v", err)
	}
	apps, ok := parsed["apps"].([]any)
	if !ok || len(apps) != 1 {
		t.Fatalf("expected 1 cached deck app, got %+v", parsed)
	}
}
