package linuxhost

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"

	"dev.jync/server/internal/protocol"
	"dev.jync/server/internal/ws"
)

type CameraState struct {
	Active          bool   `json:"active"`
	Paused          bool   `json:"paused"`
	Lens            string `json:"lens"`
	Torch           bool   `json:"torch"`
	Width           int    `json:"width"`
	Height          int    `json:"height"`
	FPS             int    `json:"fps"`
	RotationDegrees int    `json:"rotationDegrees"`
	V4L2Device      string `json:"v4l2Device,omitempty"`
	ErrorMessage    string `json:"errorMessage,omitempty"`
}

// CameraBridge streams incoming Android Continuity Camera H.264 frames (`ChanCameraVideo = 0x03`)
// both to live WebCodecs `/ws/camera` viewers in Control Center AND (when v4l2loopback is loaded)
// into a Linux virtual webcam (`/dev/videoX`) via `ffmpeg`.
type CameraBridge struct {
	mu      sync.Mutex
	send    func(protocol.WireFrame)
	state   CameraState
	cancel  context.CancelFunc
	cmd     *exec.Cmd
	stdin   io.WriteCloser
	lastCfg []byte

	wsMu     sync.Mutex
	wsConns  map[*ws.Conn]struct{}
	rawCfg   []byte
	rawIDR   []byte
}

func NewCameraBridge(send func(protocol.WireFrame)) *CameraBridge {
	return &CameraBridge{
		send: send,
		state: CameraState{
			Lens:       "rear",
			Width:      1280,
			Height:     720,
			FPS:        30,
			V4L2Device: DetectV4L2LoopbackDevice(),
		},
		wsConns: make(map[*ws.Conn]struct{}),
	}
}

func (c *CameraBridge) State() CameraState {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.state.V4L2Device == "" {
		c.state.V4L2Device = DetectV4L2LoopbackDevice()
	}
	return c.state
}

func (c *CameraBridge) Start(lens string) error {
	if lens == "" {
		lens = "rear"
	}
	c.Stop()

	dev := DetectV4L2LoopbackDevice()
	var v4l2Warn string

	// Start optional v4l2loopback ffmpeg pipe if a virtual webcam device exists.
	// Even without v4l2loopback, live preview works immediately in Control Center via /ws/camera!
	if dev != "" {
		if ffmpeg, err := exec.LookPath("ffmpeg"); err == nil {
			ctx, cancel := context.WithCancel(context.Background())
			cmd := exec.CommandContext(ctx, ffmpeg,
				"-hide_banner", "-loglevel", "error",
				"-fflags", "nobuffer",
				"-flags", "low_delay",
				"-f", "h264",
				"-i", "pipe:0",
				"-vcodec", "rawvideo",
				"-pix_fmt", "yuv420p",
				"-f", "v4l2",
				dev,
			)
			var errBuf bytes.Buffer
			cmd.Stderr = &errBuf
			stdin, pipeErr := cmd.StdinPipe()
			if pipeErr == nil {
				if startErr := cmd.Start(); startErr == nil {
					c.mu.Lock()
					c.cancel = cancel
					c.cmd = cmd
					c.stdin = stdin
					c.mu.Unlock()
					go func(cc *exec.Cmd, eb *bytes.Buffer) {
						_ = cc.Wait()
						if msg := strings.TrimSpace(eb.String()); msg != "" {
							log.Printf("[jync-linux] camera v4l2 ffmpeg exited: %s", msg)
						}
					}(cmd, &errBuf)
				} else {
					cancel()
					v4l2Warn = "v4l2loopback ffmpeg failed: " + startErr.Error()
				}
			} else {
				cancel()
			}
		} else {
			v4l2Warn = "ffmpeg not installed (live preview active; install ffmpeg for v4l2 webcam)"
		}
	}

	c.mu.Lock()
	c.state.Active = true
	c.state.Paused = false
	c.state.Lens = lens
	c.state.Width = 1280
	c.state.Height = 720
	c.state.FPS = 30
	c.state.V4L2Device = dev
	c.state.ErrorMessage = v4l2Warn
	c.lastCfg = nil
	c.mu.Unlock()

	c.wsMu.Lock()
	c.rawCfg = nil
	c.rawIDR = nil
	c.wsMu.Unlock()

	if f, err := protocol.NewJSONFrame(protocol.ChanControl, protocol.CtrlCameraStart, 0, map[string]any{
		"lens":    lens,
		"width":   1280,
		"height":  720,
		"fps":     30,
		"bitrate": 3_000_000,
	}); err == nil && c.send != nil {
		c.send(f)
	}
	return nil
}

// Control updates lens or torch live while streaming.
func (c *CameraBridge) Control(lens *string, torch *bool) {
	payload := map[string]any{}
	c.mu.Lock()
	if lens != nil && *lens != "" {
		c.state.Lens = *lens
		payload["lens"] = *lens
	}
	if torch != nil {
		c.state.Torch = *torch
		payload["torch"] = *torch
	}
	c.mu.Unlock()

	if len(payload) > 0 && c.send != nil {
		if f, err := protocol.NewJSONFrame(protocol.ChanControl, protocol.CtrlCameraControl, 0, payload); err == nil {
			c.send(f)
		}
	}
}

func (c *CameraBridge) Stop() {
	c.mu.Lock()
	cancel := c.cancel
	cmd := c.cmd
	stdin := c.stdin
	wasActive := c.state.Active
	c.cancel = nil
	c.cmd = nil
	c.stdin = nil
	c.state.Active = false
	c.state.Torch = false
	c.mu.Unlock()

	if stdin != nil {
		_ = stdin.Close()
	}
	if cancel != nil {
		cancel()
	}
	if cmd != nil && cmd.Process != nil {
		_ = cmd.Process.Kill()
	}
	if wasActive && c.send != nil {
		if f, err := protocol.NewJSONFrame(protocol.ChanControl, protocol.CtrlCameraStop, 0, map[string]any{}); err == nil {
			c.send(f)
		}
	}
}

func (c *CameraBridge) HandleVideoFrame(frame protocol.WireFrame) {
	// ContinuityCameraStreamer sends:
	//   - VideoConfigH264 (0x01): raw Annex-B SPS/PPS bytes (NO 8-byte PTS header!)
	//   - VideoFrameIDR (0x03) / VideoFrameDelta (0x04): 8-byte Big-Endian ptsUs + Annex-B NALUs
	var annexB []byte
	if frame.Type == VideoConfigH264 {
		annexB = frame.Payload
	} else {
		if len(frame.Payload) <= 8 {
			return
		}
		annexB = frame.Payload[8:]
	}
	if len(annexB) == 0 {
		return
	}

	// 1. Feed optional v4l2loopback ffmpeg pipe
	c.mu.Lock()
	if frame.Type == VideoConfigH264 {
		c.lastCfg = append([]byte(nil), annexB...)
	}
	stdin := c.stdin
	c.mu.Unlock()

	if stdin != nil {
		_, _ = stdin.Write(annexB)
	}

	// 2. Broadcast binary WireFrame to live WebCodecs /ws/camera subscribers
	raw := frame.Encode()
	c.wsMu.Lock()
	if frame.Type == VideoConfigH264 {
		c.rawCfg = raw
	} else if frame.Type == VideoFrameIDR {
		c.rawIDR = raw
	}
	conns := make([]*ws.Conn, 0, len(c.wsConns))
	for conn := range c.wsConns {
		conns = append(conns, conn)
	}
	c.wsMu.Unlock()

	for _, conn := range conns {
		if err := conn.WriteBinary(raw); err != nil {
			c.wsMu.Lock()
			delete(c.wsConns, conn)
			c.wsMu.Unlock()
			_ = conn.Close()
		}
	}
}

func (c *CameraBridge) ServeWS(conn *ws.Conn) {
	c.wsMu.Lock()
	c.wsConns[conn] = struct{}{}
	cfg := c.rawCfg
	idr := c.rawIDR
	c.wsMu.Unlock()

	if len(cfg) > 0 {
		_ = conn.WriteBinary(cfg)
	}
	if len(idr) > 0 {
		_ = conn.WriteBinary(idr)
	}

	defer func() {
		c.wsMu.Lock()
		delete(c.wsConns, conn)
		c.wsMu.Unlock()
		_ = conn.Close()
	}()

	for {
		if _, _, err := conn.ReadMessage(); err != nil {
			return
		}
	}
}

func (c *CameraBridge) HandleControlState(frame protocol.WireFrame) {
	var ev struct {
		Active          bool   `json:"active"`
		Paused          bool   `json:"paused"`
		Lens            string `json:"lens"`
		Torch           bool   `json:"torch"`
		Width           int    `json:"width"`
		Height          int    `json:"height"`
		FPS             int    `json:"fps"`
		RotationDegrees int    `json:"rotationDegrees"`
	}
	if json.Unmarshal(frame.Payload, &ev) != nil {
		return
	}
	c.mu.Lock()
	c.state.Active = ev.Active
	c.state.Paused = ev.Paused
	if ev.Lens != "" {
		c.state.Lens = ev.Lens
	}
	c.state.Torch = ev.Torch
	if ev.Width > 0 {
		c.state.Width = ev.Width
	}
	if ev.Height > 0 {
		c.state.Height = ev.Height
	}
	if ev.FPS > 0 {
		c.state.FPS = ev.FPS
	}
	c.state.RotationDegrees = ev.RotationDegrees
	c.mu.Unlock()
}

// DetectV4L2LoopbackDevice finds a virtual v4l2loopback video node (preferring one labeled "Jync").
func DetectV4L2LoopbackDevice() string {
	entries, err := os.ReadDir("/sys/devices/virtual/video4linux")
	if err != nil {
		return ""
	}
	fallback := ""
	for _, e := range entries {
		name := e.Name()
		if !strings.HasPrefix(name, "video") {
			continue
		}
		devPath := filepath.Join("/dev", name)
		labelBytes, _ := os.ReadFile(filepath.Join("/sys/devices/virtual/video4linux", name, "name"))
		label := strings.TrimSpace(string(labelBytes))
		if strings.Contains(strings.ToLower(label), "jync") {
			return devPath
		}
		if fallback == "" {
			fallback = devPath
		}
	}
	return fallback
}
