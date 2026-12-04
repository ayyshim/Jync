package linuxhost

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"

	"dev.jync/server/internal/protocol"
)

type CameraState struct {
	Active       bool   `json:"active"`
	Paused       bool   `json:"paused"`
	Lens         string `json:"lens"`
	Torch        bool   `json:"torch"`
	Width        int    `json:"width"`
	Height       int    `json:"height"`
	FPS          int    `json:"fps"`
	V4L2Device   string `json:"v4l2Device,omitempty"`
	ErrorMessage string `json:"errorMessage,omitempty"`
}

// CameraBridge pipes incoming Android Continuity Camera H.264 frames (`ChanCameraVideo = 0x03`)
// directly into a Linux `v4l2loopback` virtual webcam (`/dev/videoX`) via `ffmpeg`.
type CameraBridge struct {
	mu      sync.Mutex
	send    func(protocol.WireFrame)
	state   CameraState
	cancel  context.CancelFunc
	cmd     *exec.Cmd
	stdin   io.WriteCloser
}

func NewCameraBridge(send func(protocol.WireFrame)) *CameraBridge {
	return &CameraBridge{
		send: send,
		state: CameraState{
			Lens:       "rear",
			Width:      1920,
			Height:     1080,
			FPS:        30,
			V4L2Device: DetectV4L2LoopbackDevice(),
		},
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
	dev := DetectV4L2LoopbackDevice()
	if dev == "" {
		c.mu.Lock()
		c.state.ErrorMessage = "No v4l2loopback camera found. Run: sudo modprobe v4l2loopback card_label=\"Jync Camera\" exclusive_caps=1"
		c.mu.Unlock()
		return fmt.Errorf("%s", c.state.ErrorMessage)
	}
	ffmpeg, err := exec.LookPath("ffmpeg")
	if err != nil {
		c.mu.Lock()
		c.state.ErrorMessage = "ffmpeg not installed — run `sudo pacman -S ffmpeg`"
		c.mu.Unlock()
		return fmt.Errorf("%s", c.state.ErrorMessage)
	}

	c.Stop()

	ctx, cancel := context.WithCancel(context.Background())
	cmd := exec.CommandContext(ctx, ffmpeg,
		"-hide_banner", "-loglevel", "error",
		"-fflags", "nobuffer",
		"-flags", "low_delay",
		"-f", "h264",
		"-i", "pipe:0",
		"-vf", "format=yuv420p",
		"-f", "v4l2",
		dev,
	)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		cancel()
		return err
	}
	if err := cmd.Start(); err != nil {
		cancel()
		return err
	}

	c.mu.Lock()
	c.cancel = cancel
	c.cmd = cmd
	c.stdin = stdin
	c.state.Active = true
	c.state.Lens = lens
	c.state.V4L2Device = dev
	c.state.ErrorMessage = ""
	c.mu.Unlock()

	if f, err := protocol.NewJSONFrame(protocol.ChanControl, protocol.CtrlCameraStart, 0, map[string]any{
		"lens":    lens,
		"width":   1920,
		"height":  1080,
		"fps":     30,
		"bitrate": 4_000_000,
	}); err == nil && c.send != nil {
		c.send(f)
	}
	return nil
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
	c.mu.Unlock()

	if stdin != nil {
		_ = stdin.Close()
	}
	if cancel != nil {
		cancel()
	}
	if cmd != nil && cmd.Process != nil {
		_ = cmd.Process.Kill()
		_, _ = cmd.Process.Wait()
	}
	if wasActive && c.send != nil {
		if f, err := protocol.NewJSONFrame(protocol.ChanControl, protocol.CtrlCameraStop, 0, map[string]any{}); err == nil {
			c.send(f)
		}
	}
}

func (c *CameraBridge) HandleVideoFrame(frame protocol.WireFrame) {
	if len(frame.Payload) <= 8 {
		return
	}
	annexB := frame.Payload[8:]
	c.mu.Lock()
	stdin := c.stdin
	c.mu.Unlock()
	if stdin != nil {
		_, _ = stdin.Write(annexB)
	}
}

func (c *CameraBridge) HandleControlState(frame protocol.WireFrame) {
	var ev struct {
		Active bool   `json:"active"`
		Paused bool   `json:"paused"`
		Lens   string `json:"lens"`
		Torch  bool   `json:"torch"`
		Width  int    `json:"width"`
		Height int    `json:"height"`
		FPS    int    `json:"fps"`
	}
	if json.Unmarshal(frame.Payload, &ev) != nil {
		return
	}
	c.mu.Lock()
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
