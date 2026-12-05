package linuxhost

import (
	"context"
	"embed"
	"encoding/json"
	"io/fs"
	"log"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"sync"
	"time"

	"dev.jync/server/internal/protocol"
	"dev.jync/server/internal/ws"
)

//go:embed webui/*
var webUIFS embed.FS

// AndroidAppInfo matches Android's AppCatalogResponse JSON payload.
type AndroidAppInfo struct {
	PackageName   string `json:"packageName"`
	Label         string `json:"label"`
	IconPngBase64 string `json:"iconPngBase64,omitempty"`
}

// Host aggregates every Omarchy Linux continuity subsystem (Trackpad, Hyprland Deck,
// Extended/Mirrored Monitor, Notifications, Continuity Camera, Clipboard, and Web Control Center).
type Host struct {
	send          func(protocol.WireFrame)
	Hypr          *HyprlandClient
	Display       *DisplayStreamer
	Input         *InputInjector
	Deck          *DeckManager
	Notifications *NotificationBridge
	Camera        *CameraBridge

	appsMu      sync.RWMutex
	androidApps []AndroidAppInfo

	// Live Android -> Linux H.264 screen mirror WebSocket subscribers (WebCodecs canvas viewer)
	screenMu    sync.Mutex
	screenConns map[*ws.Conn]struct{}
	screenCfg   []byte
	screenIDR   []byte
}

func NewHost(send func(protocol.WireFrame)) *Host {
	hypr := NewHyprlandClient()
	display := NewDisplayStreamer(hypr, send)
	input := NewInputInjector(hypr, display.ActiveDisplayBounds)
	deck := NewDeckManager(hypr, send)
	notifs := NewNotificationBridge(send)
	cam := NewCameraBridge(send)

	return &Host{
		send:          send,
		Hypr:          hypr,
		Display:       display,
		Input:         input,
		Deck:          deck,
		Notifications: notifs,
		Camera:        cam,
		screenConns:   make(map[*ws.Conn]struct{}),
	}
}

func (h *Host) Start(ctx context.Context) {
	uinputOK, uinputMsg := h.Input.Status()
	log.Printf("[jync-linux] Omarchy Linux host active (hyprland=%v, uinput=%v %s)", h.Hypr.Available(), uinputOK, uinputMsg)

	// Watch Hyprland real-time IPC socket for instant Deck & Monitor sync
	go h.Hypr.WatchEvents(ctx, func(ev, _ string) {
		switch ev {
		case "activewindow", "openwindow", "closewindow", "movewindow", "workspace", "fullscreen":
			h.Deck.SyncNow()
		case "monitoradded", "monitorremoved":
			h.Display.RefreshDisplays(true)
			h.Deck.SyncNow()
		}
	})

	// Periodic lightweight fallback sync (in case Hyprland socket wasn't up yet at startup)
	go func() {
		t := time.NewTicker(8 * time.Second)
		defer t.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-t.C:
				h.Deck.SyncNow()
			}
		}
	}()
}

func (h *Host) Stop() {
	h.Display.Stop()
	h.Camera.Stop()
	h.Input.Close()
}

// sendHello identifies this host as Omarchy Linux so Android Companion adapts
// its keyboard shortcuts, Pad gesture labels, Deck swipes, and Remembered Hosts list.
func (h *Host) sendHello() {
	if h.send == nil {
		return
	}
	hostname, _ := os.Hostname()
	if hostname == "" {
		hostname = "Omarchy Linux"
	}
	payload := map[string]any{
		"protocolVersion": 1,
		"deviceName":      hostname,
		"os":              "omarchy",
		"osVersion":       "Omarchy Linux (Hyprland)",
		"screenWidth":     0,
		"screenHeight":    0,
	}
	if f, err := protocol.NewJSONFrame(protocol.ChanControl, protocol.CtrlHello, 0, payload); err == nil {
		h.send(f)
	}
}

// OnAndroidConnected sends OS-aware Hello, refreshes Deck & Monitor list, and requests the Android app catalog.
func (h *Host) OnAndroidConnected() {
	h.sendHello()
	h.Deck.SyncNow()
	h.Display.RefreshDisplays(true)
	if f, err := protocol.NewJSONFrame(protocol.ChanControl, protocol.CtrlAppCatalogReq, 0, map[string]any{}); err == nil && h.send != nil {
		h.send(f)
	}
}

// HandleInboundFrame dispatches an incoming Android WireFrame to the matching Linux host subsystem.
func (h *Host) HandleInboundFrame(frame protocol.WireFrame) {
	switch frame.Channel {
	case protocol.ChanInput:
		h.Input.HandleFrame(frame)
	case protocol.ChanNotifications:
		h.Notifications.HandleFrame(frame)
	case protocol.ChanCameraVideo:
		h.Camera.HandleVideoFrame(frame)
	case protocol.ChanScreenVideo:
		h.broadcastScreenVideo(frame)
	case protocol.ChanControl:
		switch frame.Type {
		case protocol.CtrlHello:
			h.sendHello()
			h.Deck.SyncNow()
			h.Display.RefreshDisplays(true)
		case protocol.CtrlDeckAction:
			h.Deck.HandleAction(frame)
		case protocol.CtrlMacDisplayStart, protocol.CtrlMacDisplayStop, protocol.CtrlMacDisplayKeyframe:
			h.Display.HandleControlFrame(frame)
		case protocol.CtrlCameraState:
			h.Camera.HandleControlState(frame)
		case protocol.CtrlAppCatalogRes:
			var res struct {
				Apps []AndroidAppInfo `json:"apps"`
			}
			if json.Unmarshal(frame.Payload, &res) == nil {
				h.appsMu.Lock()
				h.androidApps = res.Apps
				h.appsMu.Unlock()
			}
		case protocol.CtrlClipboardSync:
			var msg struct {
				Text string `json:"text"`
			}
			if json.Unmarshal(frame.Payload, &msg) == nil && msg.Text != "" {
				go setWaylandClipboard(msg.Text)
			}
		}
	}
}

func setWaylandClipboard(text string) {
	if p, err := exec.LookPath("wl-copy"); err == nil {
		cmd := exec.Command(p)
		cmd.Stdin = strings.NewReader(text)
		_ = cmd.Run()
	}
}

func (h *Host) broadcastScreenVideo(frame protocol.WireFrame) {
	raw := frame.Encode()
	h.screenMu.Lock()
	if frame.Type == VideoConfigH264 {
		h.screenCfg = raw
	} else if frame.Type == VideoFrameIDR {
		h.screenIDR = raw
	}
	conns := make([]*ws.Conn, 0, len(h.screenConns))
	for c := range h.screenConns {
		conns = append(conns, c)
	}
	h.screenMu.Unlock()

	for _, c := range conns {
		if err := c.WriteBinary(raw); err != nil {
			h.screenMu.Lock()
			delete(h.screenConns, c)
			h.screenMu.Unlock()
			_ = c.Close()
		}
	}
}

// RegisterRoutes mounts the Omarchy Linux REST API, WebCodecs screen mirror WS, and Web Control Center UI.
func (h *Host) RegisterRoutes(mux *http.ServeMux) {
	sub, err := fs.Sub(webUIFS, "webui")
	if err == nil {
		fileSrv := http.FileServer(http.FS(sub))
		mux.Handle("/", fileSrv)
	}

	mux.HandleFunc("/ws/screen", h.handleScreenWS)
	mux.HandleFunc("/ws/camera", h.handleCameraWS)
	mux.HandleFunc("/api/linux/status", h.handleLinuxStatus)
	mux.HandleFunc("/api/linux/display/start", h.handleDisplayStart)
	mux.HandleFunc("/api/linux/display/stop", h.handleDisplayStop)
	mux.HandleFunc("/api/linux/display/arrange", h.handleDisplayArrange)
	mux.HandleFunc("/api/linux/display/preview.jpg", h.handleDisplayPreview)
	mux.HandleFunc("/api/linux/deck/apps", h.handleDeckApps)
	mux.HandleFunc("/api/linux/deck/pin", h.handleDeckPin)
	mux.HandleFunc("/api/linux/deck/sync", h.handleDeckSync)
	mux.HandleFunc("/api/linux/trackpad", h.handleTrackpadToggle)
	mux.HandleFunc("/api/linux/trackpad/reinit", h.handleTrackpadReinit)
	mux.HandleFunc("/api/linux/notifications", h.handleNotifications)
	mux.HandleFunc("/api/linux/notifications/dismiss", h.handleNotifDismiss)
	mux.HandleFunc("/api/linux/notifications/reply", h.handleNotifReply)
	mux.HandleFunc("/api/linux/camera/start", h.handleCameraStart)
	mux.HandleFunc("/api/linux/camera/stop", h.handleCameraStop)
	mux.HandleFunc("/api/linux/camera/control", h.handleCameraControl)
	mux.HandleFunc("/api/linux/android/apps", h.handleAndroidApps)
	mux.HandleFunc("/api/linux/android/input", h.handleAndroidInput)
}

func (h *Host) handleScreenWS(w http.ResponseWriter, r *http.Request) {
	conn, err := ws.Upgrade(w, r)
	if err != nil {
		return
	}
	h.screenMu.Lock()
	h.screenConns[conn] = struct{}{}
	cfg := h.screenCfg
	idr := h.screenIDR
	h.screenMu.Unlock()

	if len(cfg) > 0 {
		_ = conn.WriteBinary(cfg)
	}
	if len(idr) > 0 {
		_ = conn.WriteBinary(idr)
	}

	defer func() {
		h.screenMu.Lock()
		delete(h.screenConns, conn)
		h.screenMu.Unlock()
		_ = conn.Close()
	}()

	for {
		op, data, err := conn.ReadMessage()
		if err != nil {
			return
		}
		if op == ws.OpBinary {
			if frame, err := protocol.DecodeFrame(data); err == nil && h.send != nil {
				h.send(frame)
			}
		}
	}
}

func (h *Host) handleLinuxStatus(w http.ResponseWriter, _ *http.Request) {
	uinputOK, uinputMsg := h.Input.Status()
	_, hyprSig, wlDisp := h.Hypr.ResolveEnv()
	tpSettings := h.Input.Settings()
	writeJSON(w, map[string]any{
		"os":                   "omarchy-linux",
		"hyprlandAvailable":    h.Hypr.Available(),
		"hyprSignature":        hyprSig,
		"waylandDisplay":       wlDisp,
		"uinputAvailable":      uinputOK,
		"uinputMessage":        uinputMsg,
		"trackpadEnabled":      tpSettings.Enabled,
		"trackpad":             tpSettings,
		"notificationsEnabled": h.Notifications.IsEnabled(),
		"display":              h.Display.State(),
		"displayLayout":        h.Display.Layout(),
		"camera":               h.Camera.State(),
		"deckCount":            len(h.Deck.State().Apps),
		"notificationCount":    len(h.Notifications.Active()),
	})
}

func (h *Host) handleDisplayStart(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST required", http.StatusMethodNotAllowed)
		return
	}
	var req DisplayStartRequest
	_ = json.NewDecoder(r.Body).Decode(&req)
	go h.Display.Start(req)
	writeJSON(w, map[string]any{"ok": true})
}

func (h *Host) handleDisplayStop(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST required", http.StatusMethodNotAllowed)
		return
	}
	go h.Display.Stop()
	writeJSON(w, map[string]any{"ok": true})
}

func (h *Host) handleDisplayArrange(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST required", http.StatusMethodNotAllowed)
		return
	}
	var body struct {
		Monitors []MonitorLayoutUpdate `json:"monitors"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		http.Error(w, "invalid json", http.StatusBadRequest)
		return
	}
	if err := h.Display.ArrangeMonitors(body.Monitors); err != nil {
		w.WriteHeader(http.StatusBadRequest)
		writeJSON(w, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, map[string]any{"ok": true, "displayLayout": h.Display.Layout()})
}

func (h *Host) handleDisplayPreview(w http.ResponseWriter, _ *http.Request) {
	jpg, err := h.Display.CapturePreviewJPEG()
	if err != nil {
		http.Error(w, err.Error(), http.StatusNoContent)
		return
	}
	w.Header().Set("Content-Type", "image/jpeg")
	w.Header().Set("Cache-Control", "no-store")
	_, _ = w.Write(jpg)
}

func (h *Host) handleDeckSync(w http.ResponseWriter, _ *http.Request) {
	h.Deck.SyncNow()
	writeJSON(w, map[string]any{"ok": true, "live": h.Deck.State().Apps})
}

func (h *Host) handleDeckApps(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, map[string]any{
		"installed": h.Deck.InstalledApps(),
		"pinned":    h.Deck.PinnedIDs(),
		"live":      h.Deck.State().Apps,
	})
}

func (h *Host) handleDeckPin(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST required", http.StatusMethodNotAllowed)
		return
	}
	var body struct {
		Pinned []string `json:"pinned"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		http.Error(w, "invalid json", http.StatusBadRequest)
		return
	}
	h.Deck.SetPinnedIDs(body.Pinned)
	writeJSON(w, map[string]any{"ok": true, "pinned": h.Deck.PinnedIDs()})
}

func (h *Host) handleTrackpadToggle(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST required", http.StatusMethodNotAllowed)
		return
	}
	var body struct {
		Enabled          *bool    `json:"enabled"`
		NaturalScrolling *bool    `json:"naturalScrolling"`
		Speed            *float64 `json:"speed"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		http.Error(w, "invalid json", http.StatusBadRequest)
		return
	}
	st := h.Input.UpdateSettings(body.Enabled, body.NaturalScrolling, body.Speed)
	writeJSON(w, map[string]any{"ok": true, "enabled": st.Enabled, "trackpad": st})
}

func (h *Host) handleTrackpadReinit(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST required", http.StatusMethodNotAllowed)
		return
	}
	ok, msg := h.Input.Reinit()
	writeJSON(w, map[string]any{"ok": ok, "uinputAvailable": ok, "uinputMessage": msg})
}

func (h *Host) handleNotifications(w http.ResponseWriter, r *http.Request) {
	if r.Method == http.MethodPost {
		var body struct {
			Enabled bool `json:"enabled"`
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err == nil {
			h.Notifications.SetEnabled(body.Enabled)
		}
	}
	writeJSON(w, map[string]any{
		"enabled":       h.Notifications.IsEnabled(),
		"notifications": h.Notifications.Active(),
	})
}

func (h *Host) handleNotifDismiss(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST required", http.StatusMethodNotAllowed)
		return
	}
	var body struct {
		Key string `json:"key"`
	}
	_ = json.NewDecoder(r.Body).Decode(&body)
	h.Notifications.Dismiss(body.Key)
	writeJSON(w, map[string]any{"ok": true})
}

func (h *Host) handleNotifReply(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST required", http.StatusMethodNotAllowed)
		return
	}
	var body struct {
		Key            string `json:"key"`
		ReplyActionKey string `json:"replyActionKey"`
		Text           string `json:"text"`
	}
	_ = json.NewDecoder(r.Body).Decode(&body)
	h.Notifications.Reply(body.Key, body.ReplyActionKey, body.Text)
	writeJSON(w, map[string]any{"ok": true})
}

func (h *Host) handleCameraStart(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST required", http.StatusMethodNotAllowed)
		return
	}
	var body struct {
		Lens string `json:"lens"`
	}
	_ = json.NewDecoder(r.Body).Decode(&body)
	if err := h.Camera.Start(body.Lens); err != nil {
		w.WriteHeader(http.StatusBadRequest)
		writeJSON(w, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, map[string]any{"ok": true, "camera": h.Camera.State()})
}

func (h *Host) handleCameraWS(w http.ResponseWriter, r *http.Request) {
	conn, err := ws.Upgrade(w, r)
	if err != nil {
		return
	}
	h.Camera.ServeWS(conn)
}

func (h *Host) handleCameraControl(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST required", http.StatusMethodNotAllowed)
		return
	}
	var body struct {
		Lens  *string `json:"lens"`
		Torch *bool   `json:"torch"`
	}
	_ = json.NewDecoder(r.Body).Decode(&body)
	h.Camera.Control(body.Lens, body.Torch)
	writeJSON(w, map[string]any{"ok": true, "camera": h.Camera.State()})
}

func (h *Host) handleCameraStop(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST required", http.StatusMethodNotAllowed)
		return
	}
	h.Camera.Stop()
	writeJSON(w, map[string]any{"ok": true, "camera": h.Camera.State()})
}

func (h *Host) handleAndroidApps(w http.ResponseWriter, _ *http.Request) {
	h.appsMu.RLock()
	apps := append([]AndroidAppInfo(nil), h.androidApps...)
	h.appsMu.RUnlock()
	if len(apps) == 0 && h.send != nil {
		if f, err := protocol.NewJSONFrame(protocol.ChanControl, protocol.CtrlAppCatalogReq, 0, map[string]any{}); err == nil {
			h.send(f)
		}
	}
	writeJSON(w, map[string]any{"apps": apps})
}

func (h *Host) handleAndroidInput(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST required", http.StatusMethodNotAllowed)
		return
	}
	var body struct {
		Opcode byte   `json:"opcode"`
		Action byte   `json:"action"`
		NormX  float64 `json:"normX"`
		NormY  float64 `json:"normY"`
		Text   string `json:"text"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		http.Error(w, "invalid json", http.StatusBadRequest)
		return
	}
	if h.send == nil {
		writeJSON(w, map[string]any{"ok": false})
		return
	}
	switch body.Opcode {
	case 0x01: // androidTouch (5 bytes: action, normX uint16 BE, normY uint16 BE)
		nx := uint16(max(0, min(65535, int(body.NormX*65535))))
		ny := uint16(max(0, min(65535, int(body.NormY*65535))))
		payload := []byte{body.Action, byte(nx >> 8), byte(nx), byte(ny >> 8), byte(ny)}
		h.send(protocol.WireFrame{Channel: protocol.ChanInput, Type: 0x01, Payload: payload})
	case 0x04: // androidText
		h.send(protocol.WireFrame{Channel: protocol.ChanInput, Type: 0x04, Payload: []byte(body.Text)})
	case 0x05: // androidNav (1=back, 2=home, 3=recents)
		h.send(protocol.WireFrame{Channel: protocol.ChanInput, Type: 0x05, Payload: []byte{body.Action}})
	}
	writeJSON(w, map[string]any{"ok": true})
}

func writeJSON(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(v)
}
