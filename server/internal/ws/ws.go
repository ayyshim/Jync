package ws

import (
	"bufio"
	"crypto/sha1"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"
)

const (
	OpContinuation byte = 0x0
	OpText         byte = 0x1
	OpBinary       byte = 0x2
	OpClose        byte = 0x8
	OpPing         byte = 0x9
	OpPong         byte = 0xA

	wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
)

var (
	ErrNotWebSocket = errors.New("not a valid websocket upgrade request")
	ErrClosed       = errors.New("websocket connection closed")
)

// Conn is a minimal, zero-dependency RFC 6455 WebSocket server connection.
type Conn struct {
	raw net.Conn
	br  *bufio.Reader
	bw  *bufio.Writer
	wmu sync.Mutex

	closed bool
}

// Upgrade hijacks an HTTP request and completes the RFC 6455 server handshake.
func Upgrade(w http.ResponseWriter, r *http.Request) (*Conn, error) {
	if !strings.EqualFold(r.Header.Get("Upgrade"), "websocket") {
		http.Error(w, "expected websocket upgrade", http.StatusUpgradeRequired)
		return nil, ErrNotWebSocket
	}
	key := strings.TrimSpace(r.Header.Get("Sec-WebSocket-Key"))
	if key == "" {
		http.Error(w, "missing Sec-WebSocket-Key", http.StatusBadRequest)
		return nil, ErrNotWebSocket
	}

	hj, ok := w.(http.Hijacker)
	if !ok {
		http.Error(w, "hijacking not supported", http.StatusInternalServerError)
		return nil, errors.New("response writer does not support hijacking")
	}

	raw, rw, err := hj.Hijack()
	if err != nil {
		return nil, err
	}

	if tc, ok := raw.(*net.TCPConn); ok {
		_ = tc.SetNoDelay(true)
		_ = tc.SetKeepAlive(true)
		_ = tc.SetKeepAlivePeriod(15 * time.Second)
		// Keep TCP send buffer modest to avoid kernel bufferbloat lag spikes on Wi-Fi video streams
		_ = tc.SetWriteBuffer(128 * 1024)
	}

	sum := sha1.Sum([]byte(key + wsGUID))
	accept := base64.StdEncoding.EncodeToString(sum[:])

	resp := "HTTP/1.1 101 Switching Protocols\r\n" +
		"Upgrade: websocket\r\n" +
		"Connection: Upgrade\r\n" +
		"Sec-WebSocket-Accept: " + accept + "\r\n\r\n"

	if _, err := rw.WriteString(resp); err != nil {
		_ = raw.Close()
		return nil, err
	}
	if err := rw.Flush(); err != nil {
		_ = raw.Close()
		return nil, err
	}

	return &Conn{
		raw: raw,
		br:  bufio.NewReaderSize(rw.Reader, 64*1024),
		bw:  bufio.NewWriterSize(raw, 64*1024),
	}, nil
}

func (c *Conn) RemoteAddr() net.Addr {
	return c.raw.RemoteAddr()
}

func (c *Conn) Close() error {
	c.wmu.Lock()
	if !c.closed {
		c.closed = true
		_ = c.writeFrameLocked(OpClose, nil)
	}
	c.wmu.Unlock()
	return c.raw.Close()
}

func (c *Conn) WriteBinary(data []byte) error {
	c.wmu.Lock()
	defer c.wmu.Unlock()
	if c.closed {
		return ErrClosed
	}
	return c.writeFrameLocked(OpBinary, data)
}

func (c *Conn) WriteText(data []byte) error {
	c.wmu.Lock()
	defer c.wmu.Unlock()
	if c.closed {
		return ErrClosed
	}
	return c.writeFrameLocked(OpText, data)
}

func (c *Conn) WritePing(payload []byte) error {
	c.wmu.Lock()
	defer c.wmu.Unlock()
	if c.closed {
		return ErrClosed
	}
	return c.writeFrameLocked(OpPing, payload)
}

func (c *Conn) writeFrameLocked(opcode byte, payload []byte) error {
	var hdr [10]byte
	hdr[0] = 0x80 | (opcode & 0x0F)
	n := len(payload)
	var hdrLen int
	switch {
	case n < 126:
		hdr[1] = byte(n)
		hdrLen = 2
	case n <= 65535:
		hdr[1] = 126
		binary.BigEndian.PutUint16(hdr[2:4], uint16(n))
		hdrLen = 4
	default:
		hdr[1] = 127
		binary.BigEndian.PutUint64(hdr[2:10], uint64(n))
		hdrLen = 10
	}
	if _, err := c.bw.Write(hdr[:hdrLen]); err != nil {
		return err
	}
	if n > 0 {
		if _, err := c.bw.Write(payload); err != nil {
			return err
		}
	}
	return c.bw.Flush()
}

// ReadMessage reads a complete (possibly fragmented) WebSocket message, handling control frames automatically.
func (c *Conn) ReadMessage() (byte, []byte, error) {
	var msgOp byte
	var buf []byte

	for {
		var h [2]byte
		if _, err := io.ReadFull(c.br, h[:]); err != nil {
			return 0, nil, err
		}
		fin := (h[0] & 0x80) != 0
		op := h[0] & 0x0F
		masked := (h[1] & 0x80) != 0
		length := uint64(h[1] & 0x7F)

		switch length {
		case 126:
			var ext [2]byte
			if _, err := io.ReadFull(c.br, ext[:]); err != nil {
				return 0, nil, err
			}
			length = uint64(binary.BigEndian.Uint16(ext[:]))
		case 127:
			var ext [8]byte
			if _, err := io.ReadFull(c.br, ext[:]); err != nil {
				return 0, nil, err
			}
			length = binary.BigEndian.Uint64(ext[:])
		}

		if length > 20*1024*1024 {
			return 0, nil, fmt.Errorf("websocket frame too large: %d", length)
		}

		var maskKey [4]byte
		if masked {
			if _, err := io.ReadFull(c.br, maskKey[:]); err != nil {
				return 0, nil, err
			}
		}

		payload := make([]byte, length)
		if length > 0 {
			if _, err := io.ReadFull(c.br, payload); err != nil {
				return 0, nil, err
			}
			if masked {
				for i := range payload {
					payload[i] ^= maskKey[i%4]
				}
			}
		}

		switch op {
		case OpPing:
			c.wmu.Lock()
			_ = c.writeFrameLocked(OpPong, payload)
			c.wmu.Unlock()
			continue
		case OpPong:
			continue
		case OpClose:
			_ = c.Close()
			return OpClose, payload, io.EOF
		case OpText, OpBinary:
			msgOp = op
			if fin && len(buf) == 0 {
				return msgOp, payload, nil
			}
			buf = append(buf, payload...)
		case OpContinuation:
			buf = append(buf, payload...)
		default:
			return 0, nil, fmt.Errorf("unsupported websocket opcode: 0x%x", op)
		}

		if fin {
			return msgOp, buf, nil
		}
	}
}
