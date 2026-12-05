package hub

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"dev.jync/server/internal/adb"
	"dev.jync/server/internal/protocol"
	"dev.jync/server/internal/updater"
	"dev.jync/server/internal/ws"
)

type Config struct {
	HTTPAddr string
	UDPAddr  string
	ADBPort  int
	ADBPath  string
	Version  string
}

type StatusSnapshot struct {
	ADBInstalled   bool         `json:"adbInstalled"`
	ADBPath        string       `json:"adbPath,omitempty"`
	ActiveDevice   *adb.Device  `json:"activeDevice,omitempty"`
	ADBConnected   bool         `json:"adbConnected"`
	LanWSConnected bool         `json:"lanWsConnected"`
	LanUDPActive   bool         `json:"lanUdpActive"`
	MacConnected   bool         `json:"macConnected"`
	TransportMode  string       `json:"transportMode"` // "direct_lan", "adb_tunnel", "disconnected"
	RTTMs          int64        `json:"rttMs"`
	LANHosts       []string     `json:"lanHosts"`
	WSPort         int          `json:"wsPort"`
	UDPPort        int          `json:"udpPort"`
	LastMessage    string       `json:"lastMessage"`
	UDPPacketCount uint64       `json:"udpPacketCount"`
}

// Hub orchestrates the ADB tunnel, Direct LAN UDP fast-path, Direct LAN WebSocket,
// local Mac WebSocket bridge, and HTTP/WS APIs.
type Hub struct {
	cfg          Config
	adb          *adb.Manager
	updater      *updater.Manager
	knownDevices *KnownDeviceStore
	wsPort       int
	udpPort      int

	tokenHex string
	token8   [protocol.UDPTokenLen]byte

	mu             sync.RWMutex
	activeDevice   *adb.Device
	devices        []adb.Device
	services       []adb.DiscoveredService
	lastMessage    string
	autoConnect    bool
	deckStateJSON  json.RawMessage
	rttMs          atomic.Int64
	lastUDPNano    atomic.Int64
	udpPacketCount atomic.Uint64

	// Outbound channels to macOS Jync.app (prioritized: input > control > video)
	macMu     sync.Mutex
	macConn   *ws.Conn
	macInput  chan []byte
	macCtrl   chan []byte
	macVideo  chan []byte
	macCancel context.CancelFunc

	// Direct LAN WebSocket to Android (prioritized: control/deck/notifications > droppable Mac Display video)
	lanWSMu     sync.Mutex
	lanWSConn   *ws.Conn
	lanWSSend   chan []byte
	lanWSVideo  chan []byte
	lanWSCancel context.CancelFunc

	// ADB loopback TCP socket to Android (video + LAN bootstrap + fallback)
	adbMu   sync.Mutex
	adbConn net.Conn
	adbSend chan []byte

	// Public /ws/events subscribers
	eventsMu   sync.Mutex
	eventConns map[*ws.Conn]struct{}

	// Optional in-process desktop host (used by Omarchy Linux mode so jyncd is a single binary)
	localHostMu        sync.RWMutex
	localHostOnFrame   func(protocol.WireFrame)
	localHostOnConnect func()
	extraRoutes        []func(*http.ServeMux)

	// UDP server socket
	udpConn *net.UDPConn

	seqCounter             atomic.Uint32
	macDispDropWaitingIDR  atomic.Bool
	macDispLastKFReqNano   atomic.Int64
}

func New(cfg Config) *Hub {
	if cfg.HTTPAddr == "" {
		cfg.HTTPAddr = ":27186"
	}
	if cfg.UDPAddr == "" {
		cfg.UDPAddr = ":27185"
	}
	if cfg.ADBPort == 0 {
		cfg.ADBPort = 27183
	}

	var rawTok [16]byte
	_, _ = rand.Read(rawTok[:])
	var tok8 [protocol.UDPTokenLen]byte
	copy(tok8[:], rawTok[:protocol.UDPTokenLen])

	h := &Hub{
		cfg:          cfg,
		adb:          adb.NewManager(cfg.ADBPath),
		knownDevices: NewKnownDeviceStore(""),
		wsPort:       parsePort(cfg.HTTPAddr, 27186),
		udpPort:      parsePort(cfg.UDPAddr, 27185),
		tokenHex:     hex.EncodeToString(rawTok[:]),
		token8:       tok8,
		lastMessage:  "Ready",
		autoConnect:  true,
		eventConns:   make(map[*ws.Conn]struct{}),
	}
	h.rttMs.Store(-1)
	h.updater = updater.NewManager(cfg.Version, h.adb, h.ActiveDeviceSerial)
	return h
}

func (h *Hub) ActiveDeviceSerial() string {
	h.mu.RLock()
	defer h.mu.RUnlock()
	if h.activeDevice != nil {
		return h.activeDevice.Serial
	}
	return ""
}

func (h *Hub) TokenHex() string                 { return h.tokenHex }
func (h *Hub) Token8() [protocol.UDPTokenLen]byte { return h.token8 }
func (h *Hub) ADB() *adb.Manager                { return h.adb }

// AttachLocalHost attaches an in-process host (e.g. Omarchy Linux) directly to Hub frame routing.
func (h *Hub) AttachLocalHost(onFrame func(protocol.WireFrame), onAndroidConnected func()) {
	h.localHostMu.Lock()
	h.localHostOnFrame = onFrame
	h.localHostOnConnect = onAndroidConnected
	h.localHostMu.Unlock()
}

// RegisterExtraRoutes mounts additional HTTP/WebSocket handlers on Hub's HTTP mux.
func (h *Hub) RegisterExtraRoutes(fn func(*http.ServeMux)) {
	h.localHostMu.Lock()
	h.extraRoutes = append(h.extraRoutes, fn)
	h.localHostMu.Unlock()
}

// SendToAndroid sends a WireFrame from an attached local host to the connected Android companion.
func (h *Hub) SendToAndroid(frame protocol.WireFrame) {
	if frame.Sequence == 0 {
		frame.Sequence = h.seqCounter.Add(1)
	}
	if frame.Channel == protocol.ChanControl && frame.Type == protocol.CtrlDeckState {
		h.mu.Lock()
		h.deckStateJSON = append(json.RawMessage(nil), frame.Payload...)
		h.mu.Unlock()
		h.broadcastJSONEvent("deck_state", frame.Payload)
	}
	h.forwardToAndroid(frame)
}

func (h *Hub) Start(ctx context.Context) error {
	if err := h.startUDPServer(ctx); err != nil {
		return fmt.Errorf("udp server: %w", err)
	}

	// Background ADB auto-discovery & reconnect loop
	go h.adbWatchLoop(ctx)
	// Background RTT heartbeat loop
	go h.pingLoop(ctx)

	return nil
}

func (h *Hub) Stop() {
	if h.udpConn != nil {
		_ = h.udpConn.Close()
	}
	h.closeADBConn()
	h.closeLanWSConn()
	h.closeMacConn()
}

func (h *Hub) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/api/health", h.handleHealth)
	mux.HandleFunc("/api/status", h.handleStatus)
	mux.HandleFunc("/api/devices", h.handleDevices)
	mux.HandleFunc("/api/devices/forget", h.handleDeviceForget)
	mux.HandleFunc("/api/adb/install", h.handleADBInstall)
	mux.HandleFunc("/api/adb/pair", h.handleADBPair)
	mux.HandleFunc("/api/adb/connect", h.handleADBConnect)
	mux.HandleFunc("/api/adb/disconnect", h.handleADBDisconnect)
	mux.HandleFunc("/api/apps/launch", h.handleAppLaunch)
	mux.HandleFunc("/api/apps/stop", h.handleAppStop)
	mux.HandleFunc("/api/deck", h.handleDeckGet)
	mux.HandleFunc("/api/deck/action", h.handleDeckAction)
	mux.HandleFunc("/api/update/status", h.handleUpdateStatus)
	mux.HandleFunc("/api/update/check", h.handleUpdateCheck)
	mux.HandleFunc("/api/update/apply", h.handleUpdateApply)

	mux.HandleFunc("/ws/mac", h.handleMacWS)
	mux.HandleFunc("/ws/android", h.handleAndroidWS)
	mux.HandleFunc("/ws/events", h.handleEventsWS)

	h.localHostMu.RLock()
	extras := make([]func(*http.ServeMux), len(h.extraRoutes))
	copy(extras, h.extraRoutes)
	h.localHostMu.RUnlock()
	for _, fn := range extras {
		fn(mux)
	}

	return withCORS(mux)
}

func (h *Hub) Status() StatusSnapshot {
	installed, adbPath := h.adb.IsInstalled()

	h.mu.RLock()
	var activeCopy *adb.Device
	if h.activeDevice != nil {
		d := *h.activeDevice
		activeCopy = &d
	}
	lastMsg := h.lastMessage
	h.mu.RUnlock()

	h.adbMu.Lock()
	adbUp := h.adbConn != nil
	h.adbMu.Unlock()

	h.lanWSMu.Lock()
	lanWSUp := h.lanWSConn != nil
	h.lanWSMu.Unlock()

	h.macMu.Lock()
	macUp := h.macConn != nil
	h.macMu.Unlock()
	if !macUp {
		h.localHostMu.RLock()
		macUp = h.localHostOnFrame != nil
		h.localHostMu.RUnlock()
	}

	lastUDP := h.lastUDPNano.Load()
	udpActive := lastUDP > 0 && time.Since(time.Unix(0, lastUDP)) < 15*time.Second

	mode := "disconnected"
	if lanWSUp || udpActive {
		mode = "direct_lan"
	} else if adbUp {
		mode = "adb_tunnel"
	}

	preferredPeerIP := ""
	if activeCopy != nil {
		if host, _, ok := strings.Cut(activeCopy.Serial, ":"); ok && net.ParseIP(host) != nil {
			preferredPeerIP = host
		}
	}

	return StatusSnapshot{
		ADBInstalled:   installed,
		ADBPath:        adbPath,
		ActiveDevice:   activeCopy,
		ADBConnected:   adbUp,
		LanWSConnected: lanWSUp,
		LanUDPActive:   udpActive,
		MacConnected:   macUp,
		TransportMode:  mode,
		RTTMs:          h.rttMs.Load(),
		LANHosts:       detectLANIPv4s(preferredPeerIP),
		WSPort:         h.wsPort,
		UDPPort:        h.udpPort,
		LastMessage:    lastMsg,
		UDPPacketCount: h.udpPacketCount.Load(),
	}
}

// MARK: - Direct LAN UDP Fast-Path (:27185)

func (h *Hub) startUDPServer(ctx context.Context) error {
	addr, err := net.ResolveUDPAddr("udp4", h.cfg.UDPAddr)
	if err != nil {
		return err
	}
	conn, err := net.ListenUDP("udp4", addr)
	if err != nil {
		return err
	}
	_ = conn.SetReadBuffer(1024 * 1024)
	_ = conn.SetWriteBuffer(256 * 1024)
	h.udpConn = conn
	if la, ok := conn.LocalAddr().(*net.UDPAddr); ok {
		h.udpPort = la.Port
	}

	go func() {
		<-ctx.Done()
		_ = conn.Close()
	}()

	go func() {
		buf := make([]byte, 65536)
		for {
			n, remoteAddr, err := conn.ReadFromUDP(buf)
			if err != nil {
				if ctx.Err() != nil || errors.Is(err, net.ErrClosed) {
					return
				}
				continue
			}
			tok, frame, err := protocol.DecodeUDPPacket(buf[:n])
			if err != nil || tok != h.token8 {
				continue
			}

			h.lastUDPNano.Store(time.Now().UnixNano())
			h.udpPacketCount.Add(1)

			// Respond to UDP ping directly so Android/Mac measure true ~2ms LAN RTT!
			if frame.Channel == protocol.ChanControl && frame.Type == protocol.CtrlPing {
				pong := protocol.WireFrame{
					Channel:  protocol.ChanControl,
					Type:     protocol.CtrlPong,
					Sequence: frame.Sequence,
					Payload:  frame.Payload,
				}
				_, _ = conn.WriteToUDP(protocol.EncodeUDPPacket(h.token8, pong), remoteAddr)
				continue
			}

			if frame.Channel == protocol.ChanControl && frame.Type == protocol.CtrlPong {
				h.recordPongPayload(frame.Payload)
				continue
			}

			// Ultra-fast forwarding of Trackpad input frames straight to macOS Jync.app!
			h.forwardToMac(frame)
		}
	}()

	log.Printf("[jyncd] Direct LAN UDP fast-path listening on %s", conn.LocalAddr().String())
	return nil
}

// MARK: - WebSocket Handlers (/ws/mac, /ws/android, /ws/events)

func (h *Hub) handleMacWS(w http.ResponseWriter, r *http.Request) {
	conn, err := ws.Upgrade(w, r)
	if err != nil {
		return
	}

	h.closeMacConn()

	ctx, cancel := context.WithCancel(context.Background())
	inCh := make(chan []byte, 256)
	ctrlCh := make(chan []byte, 128)
	vidCh := make(chan []byte, 4) // droppable video buffer — never delays mouse input!

	h.macMu.Lock()
	h.macConn = conn
	h.macInput = inCh
	h.macCtrl = ctrlCh
	h.macVideo = vidCh
	h.macCancel = cancel
	h.macMu.Unlock()

	log.Printf("[jyncd] macOS Jync.app connected on /ws/mac")
	h.broadcastStatusEvent()

	// Prioritized writer loop: ALWAYS drain Input before Control before Video.
	go func() {
		defer func() {
			_ = conn.Close()
		}()
		for {
			// Strict priority check for input first
			select {
			case <-ctx.Done():
				return
			case b := <-inCh:
				if err := conn.WriteBinary(b); err != nil {
					return
				}
				continue
			default:
			}

			select {
			case <-ctx.Done():
				return
			case b := <-inCh:
				if err := conn.WriteBinary(b); err != nil {
					return
				}
			case b := <-ctrlCh:
				if err := conn.WriteBinary(b); err != nil {
					return
				}
			case b := <-vidCh:
				if err := conn.WriteBinary(b); err != nil {
					return
				}
			}
		}
	}()

	// Reader loop: frames from macOS Jync.app -> Android
	defer func() {
		cancel()
		h.macMu.Lock()
		if h.macConn == conn {
			h.macConn = nil
			h.macInput = nil
			h.macCtrl = nil
			h.macVideo = nil
			h.macCancel = nil
		}
		h.macMu.Unlock()
		_ = conn.Close()
		log.Printf("[jyncd] macOS Jync.app disconnected")
		h.broadcastStatusEvent()
	}()

	for {
		op, data, err := conn.ReadMessage()
		if err != nil {
			return
		}
		if op != ws.OpBinary {
			continue
		}
		frame, err := protocol.DecodeFrame(data)
		if err != nil {
			continue
		}
		if frame.Channel == protocol.ChanControl && frame.Type == protocol.CtrlDeckState {
			h.mu.Lock()
			h.deckStateJSON = append(json.RawMessage(nil), frame.Payload...)
			h.mu.Unlock()
			h.broadcastJSONEvent("deck_state", frame.Payload)
		}
		h.forwardToAndroid(frame)
	}
}

func (h *Hub) handleAndroidWS(w http.ResponseWriter, r *http.Request) {
	if r.URL.Query().Get("token") != h.tokenHex {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	conn, err := ws.Upgrade(w, r)
	if err != nil {
		return
	}

	h.closeLanWSConn()
	ctx, cancel := context.WithCancel(context.Background())
	sendCh := make(chan []byte, 128)
	vidCh := make(chan []byte, 6) // small jitter buffer that absorbs Wi-Fi bursts without breaking P-frame chains
	h.lanWSMu.Lock()
	h.lanWSConn = conn
	h.lanWSSend = sendCh
	h.lanWSVideo = vidCh
	h.lanWSCancel = cancel
	h.lanWSMu.Unlock()

	log.Printf("[jyncd] Android Companion connected directly via LAN WebSocket (%s)", conn.RemoteAddr())
	if serial := h.ActiveDeviceSerial(); serial != "" && conn.RemoteAddr() != nil {
		if host, _, err := net.SplitHostPort(conn.RemoteAddr().String()); err == nil {
			h.knownDevices.UpdateHost(serial, host, "direct_lan")
		}
	}
	h.broadcastStatusEvent()
	h.localHostMu.RLock()
	onConn := h.localHostOnConnect
	h.localHostMu.RUnlock()
	if onConn != nil {
		go onConn()
	}

	done := make(chan struct{})
	go func() {
		defer close(done)
		for {
			// Strict priority: always drain control/Deck/notifications before Mac Display video!
			select {
			case <-ctx.Done():
				return
			case b := <-sendCh:
				if err := conn.WriteBinary(b); err != nil {
					return
				}
				continue
			default:
			}

			select {
			case <-ctx.Done():
				return
			case b := <-sendCh:
				if err := conn.WriteBinary(b); err != nil {
					return
				}
			case b := <-vidCh:
				if err := conn.WriteBinary(b); err != nil {
					return
				}
			}
		}
	}()

	defer func() {
		cancel()
		h.lanWSMu.Lock()
		if h.lanWSConn == conn {
			h.lanWSConn = nil
			h.lanWSSend = nil
			h.lanWSVideo = nil
			h.lanWSCancel = nil
		}
		h.lanWSMu.Unlock()
		_ = conn.Close()
		<-done
		log.Printf("[jyncd] Android Direct LAN WebSocket disconnected (ADB fallback active)")
		h.broadcastStatusEvent()
	}()

	for {
		op, data, err := conn.ReadMessage()
		if err != nil {
			return
		}
		if op != ws.OpBinary {
			continue
		}
		frame, err := protocol.DecodeFrame(data)
		if err != nil {
			continue
		}
		h.handleAndroidInboundFrame(frame)
	}
}

func (h *Hub) handleEventsWS(w http.ResponseWriter, r *http.Request) {
	conn, err := ws.Upgrade(w, r)
	if err != nil {
		return
	}
	h.eventsMu.Lock()
	h.eventConns[conn] = struct{}{}
	h.eventsMu.Unlock()

	if snap, err := json.Marshal(map[string]any{"event": "status", "data": h.Status()}); err == nil {
		_ = conn.WriteText(snap)
	}

	defer func() {
		h.eventsMu.Lock()
		delete(h.eventConns, conn)
		h.eventsMu.Unlock()
		_ = conn.Close()
	}()

	for {
		if _, _, err := conn.ReadMessage(); err != nil {
			return
		}
	}
}

// MARK: - Frame Routing

func (h *Hub) handleAndroidInboundFrame(frame protocol.WireFrame) {
	if frame.Channel == protocol.ChanControl {
		switch frame.Type {
		case protocol.CtrlPing:
			pong := protocol.WireFrame{
				Channel:  protocol.ChanControl,
				Type:     protocol.CtrlPong,
				Sequence: frame.Sequence,
				Payload:  frame.Payload,
			}
			h.forwardToAndroid(pong)
			return
		case protocol.CtrlPong:
			h.recordPongPayload(frame.Payload)
			// Also forward pong so Jync.app updates its RTT indicator
			h.forwardToMac(frame)
			return
		}
	}
	h.forwardToMac(frame)
}

func (h *Hub) forwardToMac(frame protocol.WireFrame) {
	h.localHostMu.RLock()
	localFn := h.localHostOnFrame
	h.localHostMu.RUnlock()
	if localFn != nil {
		localFn(frame)
	}

	raw := frame.Encode()
	h.macMu.Lock()
	inCh, ctrlCh, vidCh := h.macInput, h.macCtrl, h.macVideo
	h.macMu.Unlock()

	if inCh == nil {
		return
	}

	switch frame.Channel {
	case protocol.ChanInput:
		select {
		case inCh <- raw:
		default:
			// Drop oldest queued move if Mac stalls to keep zero mouse lag.
			select {
			case <-inCh:
			default:
			}
			select {
			case inCh <- raw:
			default:
			}
		}
	case protocol.ChanScreenVideo, protocol.ChanCameraVideo:
		// Never drop H.264 SPS/PPS config (0x01/0x02) or IDR keyframes (0x03) if avoidable.
		if frame.Type <= 0x03 {
			select {
			case vidCh <- raw:
			default:
				select {
				case <-vidCh:
				default:
				}
				select {
				case vidCh <- raw:
				default:
				}
			}
		} else {
			select {
			case vidCh <- raw:
			default:
				// Drop stale delta video frame under backpressure instead of building lag.
			}
		}
	default:
		select {
		case ctrlCh <- raw:
		default:
		}
	}
}

func (h *Hub) forwardToAndroid(frame protocol.WireFrame) {
	raw := frame.Encode()

	// Dedicated low-latency lane for Host -> Android Display H.264 stream over Direct LAN WS.
	// If a delta frame ever overflows under Wi-Fi congestion, skip remaining broken deltas and
	// immediately request a clean IDR keyframe instead of stalling the H.264 decoder!
	if frame.Channel == protocol.ChanMacDisplayVideo {
		h.lanWSMu.Lock()
		vidCh := h.lanWSVideo
		h.lanWSMu.Unlock()
		if vidCh != nil {
			if frame.Type <= 0x03 {
				if frame.Type == 0x03 {
					h.macDispDropWaitingIDR.Store(false)
				}
				// Preserve SPS/PPS (0x01/0x02) and IDR keyframes (0x03) by evicting oldest if full
				select {
				case vidCh <- raw:
				default:
					select {
					case <-vidCh:
					default:
					}
					select {
					case vidCh <- raw:
					default:
					}
				}
			} else {
				if h.macDispDropWaitingIDR.Load() {
					return
				}
				select {
				case vidCh <- raw:
				default:
					// Queue saturated: drop broken P-frame chain and request immediate IDR recovery
					h.macDispDropWaitingIDR.Store(true)
					now := time.Now().UnixNano()
					last := h.macDispLastKFReqNano.Load()
					if now-last > int64(250*time.Millisecond) && h.macDispLastKFReqNano.CompareAndSwap(last, now) {
						h.forwardToMac(protocol.WireFrame{
							Channel: protocol.ChanControl,
							Type:    protocol.CtrlMacDisplayKeyframe,
							Payload: []byte("{}"),
						})
					}
				}
			}
			return
		}
	}

	// Prefer Direct LAN WebSocket for Control, Deck, Notifications, and Mac->Android Input!
	if frame.Channel != protocol.ChanScreenVideo && frame.Channel != protocol.ChanCameraVideo && frame.Channel != protocol.ChanMacDisplayVideo {
		h.lanWSMu.Lock()
		ch := h.lanWSSend
		if ch != nil {
			select {
			case ch <- raw:
				h.lanWSMu.Unlock()
				return
			default:
			}
		}
		h.lanWSMu.Unlock()
	}

	// Fallback (or video when LAN WS is down) over ADB loopback TCP stream.
	h.adbMu.Lock()
	ch := h.adbSend
	if ch != nil {
		select {
		case ch <- raw:
		default:
		}
	}
	h.adbMu.Unlock()
}

// MARK: - ADB Tunnel Watchdog & Zero-Config LAN Bootstrap

func (h *Hub) adbWatchLoop(ctx context.Context) {
	ticker := time.NewTicker(3 * time.Second)
	defer ticker.Stop()

	// Initial attempt right away
	h.ensureADBTunnel(ctx)

	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			h.ensureADBTunnel(ctx)
		}
	}
}

func (h *Hub) ensureADBTunnel(ctx context.Context) {
	h.mu.RLock()
	auto := h.autoConnect
	h.mu.RUnlock()
	if !auto {
		return
	}
	if ok, _ := h.adb.IsInstalled(); !ok {
		return
	}

	h.adbMu.Lock()
	alreadyUp := h.adbConn != nil
	h.adbMu.Unlock()
	if alreadyUp {
		return
	}

	devs, err := h.adb.Devices(ctx)
	if err != nil {
		return
	}
	svcs, _ := h.adb.MDNSServices(ctx)

	h.mu.Lock()
	h.devices = devs
	h.services = svcs
	h.mu.Unlock()

	dev := pickPreferredOnline(devs)
	if dev == nil {
		for _, s := range svcs {
			if s.Kind == "connect" {
				if _, err := h.adb.Connect(ctx, s.Host, s.Port); err == nil {
					if refreshed, err := h.adb.Devices(ctx); err == nil {
						dev = pickPreferredOnline(refreshed)
					}
				}
				break
			}
		}
	}
	if dev == nil {
		return
	}

	_ = h.connectADBTunnel(ctx, *dev)
}

func (h *Hub) connectADBTunnel(ctx context.Context, dev adb.Device) error {
	if err := h.adb.Forward(ctx, dev.Serial, h.cfg.ADBPort, "jync_mux"); err != nil {
		h.setLastMessage("ADB forward failed: " + err.Error())
		return err
	}

	dialer := net.Dialer{Timeout: 3 * time.Second}
	conn, err := dialer.DialContext(ctx, "tcp", fmt.Sprintf("127.0.0.1:%d", h.cfg.ADBPort))
	if err != nil {
		h.setLastMessage("Waiting for Android Companion…")
		return err
	}
	if tc, ok := conn.(*net.TCPConn); ok {
		_ = tc.SetNoDelay(true)
		_ = tc.SetKeepAlive(true)
	}

	h.closeADBConn()
	sendCh := make(chan []byte, 128)
	h.adbMu.Lock()
	h.adbConn = conn
	h.adbSend = sendCh
	h.adbMu.Unlock()

	h.mu.Lock()
	dCopy := dev
	h.activeDevice = &dCopy
	h.lastMessage = fmt.Sprintf("Connected to %s (ADB tunnel ready)", dev.DisplayName)
	h.mu.Unlock()
	h.knownDevices.Remember(dev, "", 0, "adb_tunnel")

	log.Printf("[jyncd] ADB tunnel established to %s (%s)", dev.DisplayName, dev.Serial)
	h.broadcastStatusEvent()

	// Writer goroutine
	go func() {
		bw := bufio.NewWriterSize(conn, 64*1024)
		for raw := range sendCh {
			if _, err := bw.Write(raw); err != nil {
				_ = conn.Close()
				return
			}
			if err := bw.Flush(); err != nil {
				_ = conn.Close()
				return
			}
		}
	}()

	// Immediately push LAN_CONFIG (0x04) to Android so it upgrades to 2ms Direct LAN UDP + WS!
	h.sendLanConfigToAndroid(dev.Serial)

	// Reader goroutine
	go func() {
		br := bufio.NewReaderSize(conn, 128*1024)
		defer func() {
			h.adbMu.Lock()
			if h.adbConn == conn {
				h.adbConn = nil
				close(sendCh)
				h.adbSend = nil
			}
			h.adbMu.Unlock()
			_ = conn.Close()
			h.setLastMessage("ADB tunnel closed — reconnecting…")
			h.broadcastStatusEvent()
		}()

		for {
			frame, err := protocol.ReadFrame(br)
			if err != nil {
				return
			}
			h.handleAndroidInboundFrame(frame)
		}
	}()

	return nil
}

func (h *Hub) sendLanConfigToAndroid(serial string) {
	peerIP := ""
	if host, _, ok := strings.Cut(serial, ":"); ok && net.ParseIP(host) != nil {
		peerIP = host
	}
	hosts := detectLANIPv4s(peerIP)
	if len(hosts) == 0 {
		return
	}
	msg := protocol.LanConfigMessage{
		Hosts:   hosts,
		WSPort:  h.wsPort,
		UDPPort: h.udpPort,
		Token:   h.tokenHex,
	}
	frame, err := protocol.NewJSONFrame(
		protocol.ChanControl,
		protocol.CtrlLanConfig,
		h.seqCounter.Add(1),
		msg,
	)
	if err != nil {
		return
	}

	// Send over ADB directly so Android discovers our Mac LAN IP + session token with zero config.
	raw := frame.Encode()
	h.adbMu.Lock()
	if h.adbSend != nil {
		select {
		case h.adbSend <- raw:
		default:
		}
	}
	h.adbMu.Unlock()
}

func (h *Hub) pingLoop(ctx context.Context) {
	ticker := time.NewTicker(3 * time.Second)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			h.adbMu.Lock()
			adbUp := h.adbConn != nil
			h.adbMu.Unlock()
			h.lanWSMu.Lock()
			wsUp := h.lanWSConn != nil
			h.lanWSMu.Unlock()

			if !adbUp && !wsUp {
				h.rttMs.Store(-1)
				continue
			}

			payload, _ := json.Marshal(map[string]int64{
				"timestampMs": time.Now().UnixMilli(),
			})
			frame := protocol.WireFrame{
				Channel:  protocol.ChanControl,
				Type:     protocol.CtrlPing,
				Sequence: h.seqCounter.Add(1),
				Payload:  payload,
			}
			h.forwardToAndroid(frame)
		}
	}
}

func (h *Hub) recordPongPayload(payload []byte) {
	var msg struct {
		TimestampMs int64 `json:"timestampMs"`
	}
	if err := json.Unmarshal(payload, &msg); err == nil && msg.TimestampMs > 0 {
		rtt := time.Now().UnixMilli() - msg.TimestampMs
		if rtt < 0 {
			rtt = 0
		}
		h.rttMs.Store(rtt)
	}
}

// MARK: - REST API Handlers

func (h *Hub) handleHealth(w http.ResponseWriter, r *http.Request) {
	ver := h.cfg.Version
	if ver == "" {
		ver = "0.1.0"
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      true,
		"service": "jyncd",
		"version": ver,
		"wsPort":  h.wsPort,
		"udpPort": h.udpPort,
	})
}

func (h *Hub) handleUpdateStatus(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, h.updater.Status())
}

func (h *Hub) handleUpdateCheck(w http.ResponseWriter, r *http.Request) {
	st, _ := h.updater.Check(r.Context())
	writeJSON(w, http.StatusOK, st)
}

func (h *Hub) handleUpdateApply(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	var req struct {
		Target string `json:"target"` // "both" | "desktop" | "companion"
	}
	_ = json.NewDecoder(r.Body).Decode(&req)
	st, err := h.updater.Apply(req.Target)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error(), "status": st})
		return
	}
	writeJSON(w, http.StatusOK, st)
}

func (h *Hub) handleStatus(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, h.Status())
}

func (h *Hub) handleDevices(w http.ResponseWriter, r *http.Request) {
	installed, adbPath := h.adb.IsInstalled()
	if !installed {
		writeJSON(w, http.StatusOK, map[string]any{
			"adbInstalled": false,
			"devices":      []adb.Device{},
			"services":     []adb.DiscoveredService{},
			"knownDevices": h.knownDevices.List(),
		})
		return
	}
	devs, err := h.adb.Devices(r.Context())
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	svcs, _ := h.adb.MDNSServices(r.Context())
	h.mu.Lock()
	h.devices = devs
	h.services = svcs
	h.mu.Unlock()

	writeJSON(w, http.StatusOK, map[string]any{
		"adbInstalled": true,
		"adbPath":      adbPath,
		"devices":      devs,
		"services":     svcs,
		"knownDevices": h.knownDevices.List(),
	})
}

func (h *Hub) handleDeviceForget(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	var req struct {
		Serial string `json:"serial"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil || strings.TrimSpace(req.Serial) == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "serial required"})
		return
	}
	remaining := h.knownDevices.Forget(req.Serial)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "knownDevices": remaining})
}

func (h *Hub) handleADBInstall(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	path, err := h.adb.InstallPlatformTools(r.Context())
	_, logs := h.adb.InstallLogs()
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error(), "logs": logs})
		return
	}
	go h.ensureADBTunnel(context.Background())
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "adbPath": path, "logs": logs})
}

func (h *Hub) handleADBPair(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	var req struct {
		Address string `json:"address"`
		Host    string `json:"host"`
		Port    int    `json:"port"`
		Code    string `json:"code"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid json"})
		return
	}
	if req.Host == "" && req.Address != "" {
		if host, portStr, err := net.SplitHostPort(strings.TrimSpace(req.Address)); err == nil {
			req.Host = host
			if p, err := strconv.Atoi(portStr); err == nil {
				req.Port = p
			}
		}
	}
	if req.Host == "" || req.Port <= 0 {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "Enter IP:Port (e.g. 192.168.1.73:37123)"})
		return
	}
	out, err := h.adb.Pair(r.Context(), req.Host, req.Port, req.Code)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error(), "output": out})
		return
	}
	h.setLastMessage(out)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "output": out})
}

func (h *Hub) handleADBConnect(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	var req struct {
		Address string `json:"address"`
		Serial  string `json:"serial"`
		Host    string `json:"host"`
		Port    int    `json:"port"`
	}
	_ = json.NewDecoder(r.Body).Decode(&req)

	if req.Host == "" && req.Address != "" {
		if host, portStr, err := net.SplitHostPort(strings.TrimSpace(req.Address)); err == nil {
			req.Host = host
			if p, err := strconv.Atoi(portStr); err == nil {
				req.Port = p
			}
		}
	}

	h.mu.Lock()
	h.autoConnect = true
	h.mu.Unlock()

	if req.Host != "" && req.Port > 0 {
		out, err := h.adb.Connect(r.Context(), req.Host, req.Port)
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error(), "output": out})
			return
		}
		if req.Serial == "" {
			req.Serial = fmt.Sprintf("%s:%d", req.Host, req.Port)
		}
	}

	devs, err := h.adb.Devices(r.Context())
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
		return
	}

	var target *adb.Device
	if req.Serial != "" {
		for i := range devs {
			if devs[i].Serial == req.Serial && devs[i].IsOnline {
				target = &devs[i]
				break
			}
		}
	}
	if target == nil {
		target = pickPreferredOnline(devs)
	}
	if target == nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"ok": false, "error": "no online android device found"})
		return
	}

	if err := h.connectADBTunnel(r.Context(), *target); err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "status": h.Status()})
}

func (h *Hub) handleADBDisconnect(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	h.mu.Lock()
	h.autoConnect = false
	h.lastMessage = "Disconnected"
	h.mu.Unlock()

	h.closeLanWSConn()
	h.closeADBConn()
	h.broadcastStatusEvent()
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (h *Hub) handleAppLaunch(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	var req struct {
		PackageName string `json:"packageName"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.PackageName == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "packageName required"})
		return
	}
	serial := h.activeSerial()
	if serial == "" {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "no active android device"})
		return
	}
	if err := h.adb.LaunchApp(r.Context(), serial, req.PackageName); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (h *Hub) handleAppStop(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	var req struct {
		PackageName string `json:"packageName"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.PackageName == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "packageName required"})
		return
	}
	serial := h.activeSerial()
	if serial == "" {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "no active android device"})
		return
	}
	if err := h.adb.ForceStopApp(r.Context(), serial, req.PackageName); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (h *Hub) handleDeckGet(w http.ResponseWriter, r *http.Request) {
	h.mu.RLock()
	raw := h.deckStateJSON
	h.mu.RUnlock()
	if len(raw) == 0 {
		writeJSON(w, http.StatusOK, map[string]any{"apps": []any{}})
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(raw)
}

func (h *Hub) handleDeckAction(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	var req struct {
		BundleID    string `json:"bundleId"`
		Action      string `json:"action"`
		WindowID    uint32 `json:"windowId,omitempty"`
		PID         int32  `json:"pid,omitempty"`
		WindowTitle string `json:"windowTitle,omitempty"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.BundleID == "" || req.Action == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "bundleId and action required"})
		return
	}
	frame, err := protocol.NewJSONFrame(
		protocol.ChanControl,
		protocol.CtrlDeckAction,
		h.seqCounter.Add(1),
		req,
	)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	h.forwardToMac(frame)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// MARK: - Helpers

func (h *Hub) activeSerial() string {
	h.mu.RLock()
	defer h.mu.RUnlock()
	if h.activeDevice != nil {
		return h.activeDevice.Serial
	}
	return ""
}

func (h *Hub) setLastMessage(msg string) {
	h.mu.Lock()
	h.lastMessage = msg
	h.mu.Unlock()
}

func (h *Hub) closeMacConn() {
	h.macMu.Lock()
	c := h.macConn
	cancel := h.macCancel
	h.macConn = nil
	h.macInput = nil
	h.macCtrl = nil
	h.macVideo = nil
	h.macCancel = nil
	h.macMu.Unlock()
	if cancel != nil {
		cancel()
	}
	if c != nil {
		_ = c.Close()
	}
}

func (h *Hub) closeLanWSConn() {
	h.lanWSMu.Lock()
	c := h.lanWSConn
	cancel := h.lanWSCancel
	h.lanWSConn = nil
	h.lanWSSend = nil
	h.lanWSVideo = nil
	h.lanWSCancel = nil
	h.lanWSMu.Unlock()
	if cancel != nil {
		cancel()
	}
	if c != nil {
		_ = c.Close()
	}
}

func (h *Hub) closeADBConn() {
	h.adbMu.Lock()
	c := h.adbConn
	ch := h.adbSend
	h.adbConn = nil
	h.adbSend = nil
	h.adbMu.Unlock()
	if ch != nil {
		close(ch)
	}
	if c != nil {
		_ = c.Close()
	}
}

func (h *Hub) broadcastStatusEvent() {
	b, err := json.Marshal(map[string]any{"event": "status", "data": h.Status()})
	if err != nil {
		return
	}
	h.broadcastRawText(b)
}

func (h *Hub) broadcastJSONEvent(event string, rawData json.RawMessage) {
	b, err := json.Marshal(map[string]any{"event": event, "data": rawData})
	if err != nil {
		return
	}
	h.broadcastRawText(b)
}

func (h *Hub) broadcastRawText(b []byte) {
	h.eventsMu.Lock()
	conns := make([]*ws.Conn, 0, len(h.eventConns))
	for c := range h.eventConns {
		conns = append(conns, c)
	}
	h.eventsMu.Unlock()
	for _, c := range conns {
		_ = c.WriteText(b)
	}
}

func pickPreferredOnline(devs []adb.Device) *adb.Device {
	var fallback *adb.Device
	for i := range devs {
		if !devs[i].IsOnline {
			continue
		}
		if !strings.Contains(devs[i].Serial, "._adb-tls-") {
			d := devs[i]
			return &d
		}
		if fallback == nil {
			d := devs[i]
			fallback = &d
		}
	}
	return fallback
}

// detectLANIPv4s returns active private IPv4 addresses sorted with the subnet matching peerIP first.
func detectLANIPv4s(peerIP string) []string {
	ifaces, err := net.Interfaces()
	if err != nil {
		return nil
	}
	peerPrefix := ""
	if parts := strings.Split(peerIP, "."); len(parts) == 4 {
		peerPrefix = parts[0] + "." + parts[1] + "." + parts[2] + "."
	}

	var matched []string
	var others []string

	for _, iface := range ifaces {
		if (iface.Flags&net.FlagUp) == 0 || (iface.Flags&net.FlagLoopback) != 0 {
			continue
		}
		// Skip virtual bridge/utun/awdl interfaces when picking primary Wi-Fi LAN IP
		name := iface.Name
		if strings.HasPrefix(name, "utun") || strings.HasPrefix(name, "awdl") || strings.HasPrefix(name, "llw") || strings.HasPrefix(name, "bridge") {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		for _, a := range addrs {
			ipNet, ok := a.(*net.IPNet)
			if !ok {
				continue
			}
			v4 := ipNet.IP.To4()
			if v4 == nil || v4.IsLoopback() || v4.IsLinkLocalUnicast() {
				continue
			}
			ipStr := v4.String()
			if peerPrefix != "" && strings.HasPrefix(ipStr, peerPrefix) {
				matched = append(matched, ipStr)
			} else {
				others = append(others, ipStr)
			}
		}
	}
	return append(matched, others...)
}

func parsePort(addr string, fallback int) int {
	_, portStr, err := net.SplitHostPort(addr)
	if err != nil {
		return fallback
	}
	if p, err := strconv.Atoi(portStr); err == nil && p > 0 {
		return p
	}
	return fallback
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func withCORS(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Access-Control-Allow-Origin", "*")
		w.Header().Set("Access-Control-Allow-Headers", "Content-Type")
		w.Header().Set("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
		if r.Method == http.MethodOptions {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		next.ServeHTTP(w, r)
	})
}
