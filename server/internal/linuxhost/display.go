package linuxhost

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"dev.jync/server/internal/protocol"
)

const (
	VideoConfigH264 byte = 0x01
	VideoFrameIDR   byte = 0x03
	VideoFrameDelta byte = 0x04

	defaultVirtualOutputName = "Jync-Display"
)

type DisplayInfo struct {
	Index     int    `json:"index"`
	DisplayID uint32 `json:"displayId"`
	Name      string `json:"name"`
	Width     int    `json:"width"`
	Height    int    `json:"height"`
	IsVirtual bool   `json:"isVirtual"`
}

// MonitorLayoutItem exposes full Hyprland monitor geometry (physical + logical scaled)
// for the Control Center drag-to-arrange canvas.
type MonitorLayoutItem struct {
	Index         int     `json:"index"`
	ID            int     `json:"id"`
	Name          string  `json:"name"`
	Description   string  `json:"description"`
	X             int     `json:"x"`
	Y             int     `json:"y"`
	Width         int     `json:"width"`
	Height        int     `json:"height"`
	LogicalWidth  int     `json:"logicalWidth"`
	LogicalHeight int     `json:"logicalHeight"`
	RefreshRate   float64 `json:"refreshRate"`
	Scale         float64 `json:"scale"`
	IsVirtual     bool    `json:"isVirtual"`
	IsStreaming   bool    `json:"isStreaming"`
}

type DisplayStartRequest struct {
	Mode         string `json:"mode"` // "extend" | "mirror"
	DisplayIndex int    `json:"displayIndex"`
	Width        int    `json:"width"`
	Height       int    `json:"height"`
	FPS          int    `json:"fps"`
	Bitrate      int    `json:"bitrate"`
}

type DisplayStateEvent struct {
	Active             bool          `json:"active"`
	Mode               string        `json:"mode"`
	ActiveDisplayIndex *int          `json:"activeDisplayIndex,omitempty"`
	Width              int           `json:"width"`
	Height             int           `json:"height"`
	FPS                int           `json:"fps"`
	FramesSent         uint64        `json:"framesSent,omitempty"`
	PermissionGranted  bool          `json:"permissionGranted"`
	ErrorMessage       string        `json:"errorMessage,omitempty"`
	Displays           []DisplayInfo `json:"displays"`
}

type savedDisplayPos struct {
	X int `json:"x"`
	Y int `json:"y"`
}

// DisplayStreamer streams either a native Hyprland headless virtual display (`Extend`) or
// any physical Hyprland monitor (`Mirror` D1/D2/...) as low-latency Annex-B H.264 to Android.
type DisplayStreamer struct {
	mu                sync.RWMutex
	hypr              *HyprlandClient
	send              func(protocol.WireFrame)
	state             DisplayStateEvent
	layout            []MonitorLayoutItem
	targetOutput      string
	virtualOutputName string
	isVirtual         bool
	streamCancel      context.CancelFunc
	streamCmd         *exec.Cmd
	framesSent        atomic.Uint64

	cachedConfig []byte
	cachedIDR    []byte
	cachedIDRPts uint64

	previewMu     sync.Mutex
	previewJPEG   []byte
	previewTime   time.Time
	posConfigPath string
}

func NewDisplayStreamer(hypr *HyprlandClient, send func(protocol.WireFrame)) *DisplayStreamer {
	home, _ := os.UserHomeDir()
	ds := &DisplayStreamer{
		hypr: hypr,
		send: send,
		state: DisplayStateEvent{
			Mode:              "extend",
			FPS:               60,
			PermissionGranted: true,
		},
		posConfigPath: filepath.Join(home, ".config", "jync", "display.json"),
	}
	ds.RefreshDisplays(false)
	return ds
}

func (d *DisplayStreamer) State() DisplayStateEvent {
	d.mu.RLock()
	st := d.state
	d.mu.RUnlock()
	st.FramesSent = d.framesSent.Load()
	return st
}

func (d *DisplayStreamer) Layout() []MonitorLayoutItem {
	d.RefreshDisplays(false)
	d.mu.RLock()
	defer d.mu.RUnlock()
	out := make([]MonitorLayoutItem, len(d.layout))
	copy(out, d.layout)
	return out
}

// ActiveDisplayBounds returns the streamed monitor's logical bounds and the full Hyprland desktop bounds
// so direct Android touch coordinates map pixel-accurately onto the streamed monitor (even on HiDPI).
func (d *DisplayStreamer) ActiveDisplayBounds() (*DisplayRect, DisplayRect) {
	d.mu.RLock()
	outName := d.targetOutput
	d.mu.RUnlock()
	if outName == "" {
		return nil, DisplayRect{}
	}
	mons, err := d.hypr.Monitors()
	if err != nil || len(mons) == 0 {
		return nil, DisplayRect{}
	}
	lw0, lh0 := MonitorLogicalSize(mons[0])
	minX, minY := mons[0].X, mons[0].Y
	maxX, maxY := mons[0].X+lw0, mons[0].Y+lh0
	var target *DisplayRect
	for _, m := range mons {
		lw, lh := MonitorLogicalSize(m)
		if m.X < minX {
			minX = m.X
		}
		if m.Y < minY {
			minY = m.Y
		}
		if m.X+lw > maxX {
			maxX = m.X + lw
		}
		if m.Y+lh > maxY {
			maxY = m.Y + lh
		}
		if m.Name == outName {
			r := DisplayRect{X: m.X, Y: m.Y, Width: lw, Height: lh}
			target = &r
		}
	}
	return target, DisplayRect{X: minX, Y: minY, Width: maxX - minX, Height: maxY - minY}
}

func (d *DisplayStreamer) RefreshDisplays(broadcast bool) {
	mons, _ := d.hypr.Monitors()
	d.mu.RLock()
	activeOut := d.targetOutput
	activeNow := d.state.Active
	vName := d.virtualOutputName
	d.mu.RUnlock()

	physical := make([]DisplayInfo, 0, len(mons))
	layout := make([]MonitorLayoutItem, 0, len(mons))
	physIdx := 0

	for _, m := range mons {
		isVirt := m.Name == defaultVirtualOutputName || strings.HasPrefix(m.Name, "HEADLESS-") || (vName != "" && m.Name == vName)
		scale := m.Scale
		if scale <= 0 {
			scale = 1
		}
		lw, lh := MonitorLogicalSize(m)
		if isVirt {
			d.saveVirtualPos(m.X, m.Y)
			layout = append(layout, MonitorLayoutItem{
				Index:         0,
				ID:            m.ID,
				Name:          m.Name,
				Description:   "Jync Display",
				X:             m.X,
				Y:             m.Y,
				Width:         m.Width,
				Height:        m.Height,
				LogicalWidth:  lw,
				LogicalHeight: lh,
				RefreshRate:   m.RefreshRate,
				Scale:         scale,
				IsVirtual:     true,
				IsStreaming:   activeNow && activeOut == m.Name,
			})
			continue
		}
		physIdx++
		name := m.Description
		if name == "" {
			name = m.Name
		}
		physical = append(physical, DisplayInfo{
			Index:     physIdx,
			DisplayID: uint32(m.ID + 1),
			Name:      name,
			Width:     m.Width,
			Height:    m.Height,
			IsVirtual: false,
		})
		layout = append(layout, MonitorLayoutItem{
			Index:         physIdx,
			ID:            m.ID,
			Name:          m.Name,
			Description:   name,
			X:             m.X,
			Y:             m.Y,
			Width:         m.Width,
			Height:        m.Height,
			LogicalWidth:  lw,
			LogicalHeight: lh,
			RefreshRate:   m.RefreshRate,
			Scale:         scale,
			IsVirtual:     false,
			IsStreaming:   activeNow && activeOut == m.Name,
		})
	}
	d.mu.Lock()
	d.state.Displays = physical
	d.layout = layout
	d.mu.Unlock()
	if broadcast {
		d.BroadcastState()
	}
}

// ArrangeMonitors applies dragged monitor coordinates atomically in Hyprland and persists Jync virtual display origin.
func (d *DisplayStreamer) ArrangeMonitors(updates []MonitorLayoutUpdate) error {
	if err := d.hypr.ApplyMonitorLayout(updates); err != nil {
		return err
	}
	d.mu.RLock()
	vName := d.virtualOutputName
	d.mu.RUnlock()
	for _, u := range updates {
		if u.Name == defaultVirtualOutputName || strings.HasPrefix(u.Name, "HEADLESS-") || (vName != "" && u.Name == vName) {
			d.saveVirtualPos(u.X, u.Y)
		}
	}
	time.Sleep(150 * time.Millisecond)
	d.RefreshDisplays(true)
	return nil
}

// CapturePreviewJPEG captures a lightweight thumbnail of the active streamed display via `grim` (cached 250ms).
func (d *DisplayStreamer) CapturePreviewJPEG() ([]byte, error) {
	d.mu.RLock()
	active := d.state.Active
	outName := d.targetOutput
	d.mu.RUnlock()
	if !active || outName == "" {
		return nil, fmt.Errorf("no active display stream")
	}

	d.previewMu.Lock()
	defer d.previewMu.Unlock()
	if len(d.previewJPEG) > 0 && time.Since(d.previewTime) < 250*time.Millisecond {
		return d.previewJPEG, nil
	}

	grimPath, err := exec.LookPath("grim")
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 1200*time.Millisecond)
	defer cancel()
	cmd := exec.CommandContext(ctx, grimPath, "-o", outName, "-t", "jpeg", "-q", "55", "-s", "0.35", "-")
	cmd.Env = d.hypr.CommandEnv()
	out, err := cmd.Output()
	if err != nil || len(out) == 0 {
		return nil, fmt.Errorf("grim capture failed: %v", err)
	}
	d.previewJPEG = out
	d.previewTime = time.Now()
	return out, nil
}

func (d *DisplayStreamer) HandleControlFrame(frame protocol.WireFrame) {
	switch frame.Type {
	case protocol.CtrlMacDisplayStart:
		var req DisplayStartRequest
		_ = json.Unmarshal(frame.Payload, &req)
		go d.Start(req)
	case protocol.CtrlMacDisplayStop:
		go d.Stop()
	case protocol.CtrlMacDisplayKeyframe:
		go d.ReplayKeyframe()
	}
}

func (d *DisplayStreamer) Start(req DisplayStartRequest) {
	d.StopInternal(false)

	mode := req.Mode
	if mode != "mirror" {
		mode = "extend"
	}
	width := req.Width
	if width <= 0 {
		width = 1600
	}
	height := req.Height
	if height <= 0 {
		height = 900
	}
	width = (width / 16) * 16
	height = (height / 16) * 16
	if width < 800 {
		width = 800
	}
	if height < 480 {
		height = 480
	}
	fps := req.FPS
	if fps <= 0 {
		fps = 60
	}
	if fps > 60 {
		fps = 60
	}
	bitrate := req.Bitrate
	if bitrate <= 0 {
		bitrate = 6_000_000
	}

	if !d.hypr.Available() {
		d.setError(mode, "Hyprland IPC not detected — verify Hyprland is running in this user session.")
		return
	}

	var outputName string
	var activeIdx int

	if mode == "extend" {
		createdName, err := d.createVirtualHeadlessOutput(width, height, fps)
		if err != nil {
			d.setError(mode, err.Error())
			return
		}
		outputName = createdName
		d.mu.Lock()
		d.virtualOutputName = createdName
		d.mu.Unlock()
		d.RefreshDisplays(false)
		d.mu.RLock()
		activeIdx = len(d.state.Displays) + 1
		d.mu.RUnlock()
	} else {
		mons, err := d.hypr.Monitors()
		if err != nil || len(mons) == 0 {
			d.setError(mode, "No Hyprland monitors found.")
			return
		}
		var physical []HyprMonitor
		for _, m := range mons {
			if m.Name != defaultVirtualOutputName && !strings.HasPrefix(m.Name, "HEADLESS-") {
				physical = append(physical, m)
			}
		}
		if len(physical) == 0 {
			d.setError(mode, "No physical monitors detected.")
			return
		}
		idx := req.DisplayIndex
		if idx < 1 {
			idx = 1
		}
		if idx > len(physical) {
			idx = len(physical)
		}
		chosen := physical[idx-1]
		outputName = chosen.Name
		width = (chosen.Width / 2) * 2
		height = (chosen.Height / 2) * 2
		activeIdx = idx
	}

	if _, err := exec.LookPath("wf-recorder"); err != nil {
		if mode == "extend" {
			_, _ = d.hypr.Run("output", "remove", outputName)
		}
		d.setError(mode, "wf-recorder not installed — run `sudo pacman -S wf-recorder`")
		return
	}

	ctx, cancel := context.WithCancel(context.Background())

	d.framesSent.Store(0)
	idxCopy := activeIdx
	d.mu.Lock()
	d.streamCancel = cancel
	d.targetOutput = outputName
	d.isVirtual = (mode == "extend")
	d.cachedConfig = nil
	d.cachedIDR = nil
	d.state.Active = true
	d.state.Mode = mode
	d.state.ActiveDisplayIndex = &idxCopy
	d.state.Width = width
	d.state.Height = height
	d.state.FPS = fps
	d.state.PermissionGranted = true
	d.state.ErrorMessage = ""
	d.mu.Unlock()

	d.RefreshDisplays(false)
	d.BroadcastState()

	go d.runCaptureWithFallback(ctx, mode, outputName, width, height, fps, bitrate)
}

func (d *DisplayStreamer) createVirtualHeadlessOutput(width, height, fps int) (string, error) {
	beforeMons, _ := d.hypr.Monitors()
	existing := make(map[string]bool, len(beforeMons))
	prevFocused := ""
	for _, m := range beforeMons {
		if m.Focused {
			prevFocused = m.Name
		}
		existing[m.Name] = true
		if m.Name == defaultVirtualOutputName {
			_, _ = d.hypr.Run("output", "remove", m.Name)
			time.Sleep(150 * time.Millisecond)
			delete(existing, m.Name)
		}
	}

	if out, err := d.hypr.Run("output", "create", "headless", defaultVirtualOutputName); err != nil {
		log.Printf("[jync-linux] named headless output failed (%v: %s), retrying unnamed headless", err, strings.TrimSpace(string(out)))
		if out2, err2 := d.hypr.Run("output", "create", "headless"); err2 != nil {
			return "", fmt.Errorf("Failed to create Hyprland virtual display: %v (%s)", err2, strings.TrimSpace(string(out2)))
		}
	}

	createdName := ""
	for attempt := 0; attempt < 15; attempt++ {
		time.Sleep(100 * time.Millisecond)
		mons, err := d.hypr.Monitors()
		if err != nil {
			continue
		}
		for _, m := range mons {
			if m.Name == defaultVirtualOutputName || (!existing[m.Name] && strings.HasPrefix(m.Name, "HEADLESS-")) {
				createdName = m.Name
				break
			}
		}
		if createdName != "" {
			break
		}
	}
	if createdName == "" {
		return "", fmt.Errorf("Hyprland created headless output but it did not appear in `hyprctl monitors`")
	}

	posStr := d.preferredVirtualPosString()
	spec := fmt.Sprintf("%s,%dx%d@%d,%s,1", createdName, width, height, fps, posStr)
	if out, err := d.hypr.Run("keyword", "monitor", spec); err != nil {
		log.Printf("[jync-linux] monitor keyword warning (%s): %v (%s)", spec, err, strings.TrimSpace(string(out)))
	}
	time.Sleep(200 * time.Millisecond)

	// Trigger an initial compositor render pass on the brand-new headless output so Frame #1 arrives immediately.
	_ = d.hypr.Dispatch("focusmonitor", createdName)
	if prevFocused != "" {
		time.Sleep(50 * time.Millisecond)
		_ = d.hypr.Dispatch("focusmonitor", prevFocused)
	}

	log.Printf("[jync-linux] Virtual display ready: %s (%dx%d@%d at %s)", createdName, width, height, fps, posStr)
	return createdName, nil
}

type captureProfile struct {
	name    string
	useFIFO bool
	args    func(sink string) []string
}

// runCaptureWithFallback launches `wf-recorder` writing raw Annex-B H.264 to FD 3 (`pipe:3`)
// or a named FIFO fallback, forcing single-slice baseline yuv420p (`slices=1:sliced-threads=0`)
// for 100% compatibility with Android's hardware low-latency MediaCodec decoder.
func (d *DisplayStreamer) runCaptureWithFallback(ctx context.Context, mode, outputName string, width, height, fps, bitrate int) {
	kbps := bitrate / 1000
	if kbps < 2000 {
		kbps = 2000
	}
	env := d.hypr.CommandEnv()

	profiles := []captureProfile{
		{
			name:    "pipe:3 low-latency single-slice libx264",
			useFIFO: false,
			args: func(sink string) []string {
				return []string{
					"-y",
					"-o", outputName,
					"-m", "h264",
					"-f", sink,
					"-c", "libx264",
					"-x", "yuv420p",
					"-F", fmt.Sprintf("fps=%d", fps),
					"-p", "preset=ultrafast",
					"-p", "tune=zerolatency",
					"-p", "profile=baseline",
					"-p", fmt.Sprintf("x264-params=keyint=%d:min-keyint=%d:scenecut=0:slices=1:sliced-threads=0:vbv-maxrate=%d:vbv-bufsize=%d:repeat-headers=1", fps, fps, kbps, kbps/2),
				}
			},
		},
		{
			name:    "pipe:3 minimal libx264",
			useFIFO: false,
			args: func(sink string) []string {
				return []string{
					"-y",
					"-o", outputName,
					"-m", "h264",
					"-f", sink,
					"-c", "libx264",
					"-x", "yuv420p",
					"-p", "preset=ultrafast",
					"-p", "tune=zerolatency",
					"-p", "x264-params=slices=1:sliced-threads=0:repeat-headers=1",
				}
			},
		},
		{
			name:    "named FIFO minimal libx264",
			useFIFO: true,
			args: func(sink string) []string {
				return []string{
					"-y",
					"-o", outputName,
					"-m", "h264",
					"-f", sink,
					"-c", "libx264",
					"-x", "yuv420p",
					"-p", "preset=ultrafast",
					"-p", "tune=zerolatency",
					"-p", "x264-params=slices=1:sliced-threads=0:repeat-headers=1",
				}
			},
		},
	}

	var lastErr string
	for _, prof := range profiles {
		if ctx.Err() != nil {
			return
		}
		var emitted int
		var errMsg string
		if prof.useFIFO {
			emitted, errMsg = d.runFIFOCapture(ctx, env, prof.args)
		} else {
			emitted, errMsg = d.runPipe3Capture(ctx, env, prof.args)
		}
		if ctx.Err() != nil {
			return
		}
		if emitted > 0 {
			log.Printf("[jync-linux] wf-recorder (%s) stopped after %d frames: %s", prof.name, emitted, errMsg)
			if errMsg != "" {
				d.setError(mode, "Display capture stopped: "+errMsg)
			} else {
				d.Stop()
			}
			return
		}
		lastErr = errMsg
		log.Printf("[jync-linux] wf-recorder (%s) emitted 0 frames (%s), trying next fallback…", prof.name, errMsg)
	}

	if ctx.Err() == nil {
		if lastErr == "" {
			lastErr = "wf-recorder exited without producing video frames"
		}
		if mode == "extend" {
			_, _ = d.hypr.Run("output", "remove", outputName)
		}
		d.mu.Lock()
		d.targetOutput = ""
		d.isVirtual = false
		d.mu.Unlock()
		d.setError(mode, lastErr)
	}
}

func (d *DisplayStreamer) runPipe3Capture(ctx context.Context, env []string, buildArgs func(string) []string) (int, string) {
	wfPath, err := exec.LookPath("wf-recorder")
	if err != nil {
		return 0, "wf-recorder not found"
	}
	pipeR, pipeW, err := os.Pipe()
	if err != nil {
		return 0, err.Error()
	}

	cmd := exec.CommandContext(ctx, wfPath, buildArgs("pipe:3")...)
	cmd.Env = env
	cmd.ExtraFiles = []*os.File{pipeW} // FD 3 in child process

	var logBuf safeLogBuffer
	cmd.Stdout = &logBuf
	cmd.Stderr = &logBuf

	if err := cmd.Start(); err != nil {
		_ = pipeR.Close()
		_ = pipeW.Close()
		return 0, err.Error()
	}
	// Close parent's write end immediately so pipeR sees EOF when wf-recorder exits.
	_ = pipeW.Close()

	d.mu.Lock()
	d.streamCmd = cmd
	d.mu.Unlock()

	emitted := d.streamAnnexBLoop(ctx, pipeR)
	_ = cmd.Wait()

	return emitted, extractLastErrorLine(logBuf.String())
}

func (d *DisplayStreamer) runFIFOCapture(ctx context.Context, env []string, buildArgs func(string) []string) (int, string) {
	wfPath, err := exec.LookPath("wf-recorder")
	if err != nil {
		return 0, "wf-recorder not found"
	}
	fifoPath := filepath.Join(os.TempDir(), fmt.Sprintf("jync-wf-%d-%d.h264", os.Getpid(), time.Now().UnixNano()))
	_ = os.Remove(fifoPath)
	if err := createFIFO(fifoPath); err != nil {
		return 0, fmt.Sprintf("mkfifo failed: %v", err)
	}
	defer os.Remove(fifoPath)

	cmd := exec.CommandContext(ctx, wfPath, buildArgs(fifoPath)...)
	cmd.Env = env

	var logBuf safeLogBuffer
	cmd.Stdout = &logBuf
	cmd.Stderr = &logBuf

	// Open FIFO read-write first (O_RDWR never blocks!) so wf-recorder can open its writer immediately,
	// or open reader concurrently while wf-recorder starts.
	openDone := make(chan *os.File, 1)
	go func() {
		f, err := os.OpenFile(fifoPath, os.O_RDONLY, 0)
		if err == nil {
			openDone <- f
		} else {
			openDone <- nil
		}
	}()

	if err := cmd.Start(); err != nil {
		// Unblock reader goroutine if still waiting on FIFO open
		if w, werr := os.OpenFile(fifoPath, os.O_WRONLY, 0); werr == nil {
			_ = w.Close()
		}
		return 0, err.Error()
	}

	d.mu.Lock()
	d.streamCmd = cmd
	d.mu.Unlock()

	waitCh := make(chan error, 1)
	go func() { waitCh <- cmd.Wait() }()

	var reader *os.File
	select {
	case reader = <-openDone:
	case <-waitCh:
		// Process exited before opening FIFO; unblock openDone
		if w, werr := os.OpenFile(fifoPath, os.O_WRONLY, 0); werr == nil {
			_ = w.Close()
		}
		if f := <-openDone; f != nil {
			_ = f.Close()
		}
		return 0, extractLastErrorLine(logBuf.String())
	case <-ctx.Done():
		_ = cmd.Process.Kill()
		return 0, ""
	}
	if reader == nil {
		return 0, "failed to open FIFO reader"
	}

	emitted := d.streamAnnexBLoop(ctx, reader)
	<-waitCh
	return emitted, extractLastErrorLine(logBuf.String())
}

type safeLogBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (s *safeLogBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.buf.Len() < 8192 {
		s.buf.Write(p)
	}
	return len(p), nil
}

func (s *safeLogBuffer) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.buf.String()
}

func extractLastErrorLine(s string) string {
	lines := strings.Split(strings.TrimSpace(s), "\n")
	for i := len(lines) - 1; i >= 0; i-- {
		line := strings.TrimSpace(lines[i])
		if line != "" && !strings.HasPrefix(line, "selected region") {
			return line
		}
	}
	return ""
}

func (d *DisplayStreamer) Stop() {
	d.StopInternal(true)
}

func (d *DisplayStreamer) StopInternal(broadcast bool) {
	d.mu.Lock()
	cancel := d.streamCancel
	cmd := d.streamCmd
	wasVirtual := d.isVirtual
	vName := d.virtualOutputName
	if vName == "" {
		vName = defaultVirtualOutputName
	}
	d.streamCancel = nil
	d.streamCmd = nil
	d.targetOutput = ""
	d.isVirtual = false
	d.state.Active = false
	d.state.ActiveDisplayIndex = nil
	d.state.Width = 0
	d.state.Height = 0
	d.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if cmd != nil && cmd.Process != nil {
		_ = cmd.Process.Kill()
	}
	if wasVirtual {
		d.RefreshDisplays(false)
		_, _ = d.hypr.Run("output", "remove", vName)
		d.mu.Lock()
		d.virtualOutputName = ""
		d.mu.Unlock()
	}
	d.RefreshDisplays(broadcast)
}

func (d *DisplayStreamer) ReplayKeyframe() {
	d.mu.RLock()
	cfg := d.cachedConfig
	idr := d.cachedIDR
	pts := d.cachedIDRPts
	d.mu.RUnlock()

	if len(cfg) > 0 {
		d.emitVideo(VideoConfigH264, 0, cfg)
	}
	if len(idr) > 0 {
		d.emitVideo(VideoFrameIDR, pts, idr)
	}
}

func (d *DisplayStreamer) BroadcastState() {
	d.mu.RLock()
	st := d.state
	d.mu.RUnlock()
	st.FramesSent = d.framesSent.Load()
	if f, err := protocol.NewJSONFrame(protocol.ChanControl, protocol.CtrlMacDisplayState, 0, st); err == nil && d.send != nil {
		d.send(f)
	}
}

func (d *DisplayStreamer) setError(mode, msg string) {
	d.mu.Lock()
	d.state.Active = false
	d.state.Mode = mode
	d.state.ErrorMessage = msg
	d.mu.Unlock()
	d.RefreshDisplays(false)
	d.BroadcastState()
}

// isNewPictureSlice inspects the H.264 slice header's first_mb_in_slice Exp-Golomb bit.
// In ITU-T H.264 §7.3.3, first_mb_in_slice == 0 encodes as a leading '1' bit (0x80).
func isNewPictureSlice(nal []byte) bool {
	if len(nal) >= 6 && nal[0] == 0 && nal[1] == 0 && nal[2] == 0 && nal[3] == 1 {
		return (nal[5] & 0x80) != 0
	}
	if len(nal) >= 5 && nal[0] == 0 && nal[1] == 0 && nal[2] == 1 {
		return (nal[4] & 0x80) != 0
	}
	return true
}

// streamAnnexBLoop reads raw Annex-B H.264 bytes, assembles full Access Units (combining any
// multi-slice pictures into one atomic frame), and emits CONFIG_H264, FRAME_IDR, and FRAME_DELTA.
// A 12ms idle flush ensures static desktop frames (like Frame #1 of Extend) render immediately.
func (d *DisplayStreamer) streamAnnexBLoop(ctx context.Context, stream io.ReadCloser) int {
	defer stream.Close()

	chunkCh := make(chan []byte, 32)
	go func() {
		defer close(chunkCh)
		tmp := make([]byte, 64*1024)
		for {
			n, err := stream.Read(tmp)
			if n > 0 {
				cp := make([]byte, n)
				copy(cp, tmp[:n])
				select {
				case chunkCh <- cp:
				case <-ctx.Done():
					return
				}
			}
			if err != nil {
				return
			}
		}
	}()

	var buf bytes.Buffer
	var sps, pps []byte
	var auBuf bytes.Buffer
	var auIsIDR bool
	emittedFrames := 0

	flushAU := func() {
		if auBuf.Len() == 0 {
			return
		}
		frameBytes := append([]byte(nil), auBuf.Bytes()...)
		isIDR := auIsIDR
		auBuf.Reset()
		auIsIDR = false

		pts := uint64(time.Now().UnixMicro())
		if isIDR {
			d.mu.Lock()
			cfg := d.cachedConfig
			d.cachedIDR = frameBytes
			d.cachedIDRPts = pts
			d.mu.Unlock()
			if len(cfg) > 0 {
				d.emitVideo(VideoConfigH264, pts, cfg)
			}
			d.emitVideo(VideoFrameIDR, pts, frameBytes)
		} else {
			d.emitVideo(VideoFrameDelta, pts, frameBytes)
		}
		emittedFrames++
		total := d.framesSent.Add(1)
		if total == 1 {
			log.Printf("[jync-linux] First Monitor H.264 frame emitted (%d bytes, idr=%v)", len(frameBytes), isIDR)
		}
	}

	flushTimer := time.NewTimer(time.Hour)
	if !flushTimer.Stop() {
		select {
		case <-flushTimer.C:
		default:
		}
	}
	defer flushTimer.Stop()
	timerArmed := false

	processNAL := func(nal []byte) {
		nalType := AnnexBNALType(nal)
		switch nalType {
		case 7: // SPS
			flushAU()
			sps = append([]byte(nil), nal...)
		case 8: // PPS
			flushAU()
			pps = append([]byte(nil), nal...)
			if len(sps) > 0 {
				cfg := make([]byte, 0, len(sps)+len(pps))
				cfg = append(cfg, sps...)
				cfg = append(cfg, pps...)
				d.mu.Lock()
				d.cachedConfig = cfg
				d.mu.Unlock()
				d.emitVideo(VideoConfigH264, 0, cfg)
			}
		case 9: // AUD (Access Unit Delimiter)
			flushAU()
		case 5: // IDR slice
			if auBuf.Len() > 0 && (!auIsIDR || isNewPictureSlice(nal)) {
				flushAU()
			}
			auIsIDR = true
			auBuf.Write(nal)
		case 1: // Non-IDR delta slice
			if auBuf.Len() > 0 && (auIsIDR || isNewPictureSlice(nal)) {
				flushAU()
			}
			auBuf.Write(nal)
		}
	}

	for {
		select {
		case <-ctx.Done():
			return emittedFrames
		case chunk, ok := <-chunkCh:
			if !ok {
				for _, nal := range ExtractAllAnnexBNALs(buf.Bytes()) {
					processNAL(nal)
				}
				flushAU()
				return emittedFrames
			}
			buf.Write(chunk)
			nals, rem := ExtractCompleteAnnexBNALs(buf.Bytes())
			buf.Reset()
			buf.Write(rem)
			for _, nal := range nals {
				processNAL(nal)
			}
			if buf.Len() > 4 || auBuf.Len() > 0 {
				if timerArmed && !flushTimer.Stop() {
					select {
					case <-flushTimer.C:
					default:
					}
				}
				flushTimer.Reset(12 * time.Millisecond)
				timerArmed = true
			}
		case <-flushTimer.C:
			timerArmed = false
			if buf.Len() > 4 {
				for _, nal := range ExtractAllAnnexBNALs(buf.Bytes()) {
					processNAL(nal)
				}
				buf.Reset()
			}
			flushAU()
		}
	}
}

func (d *DisplayStreamer) emitVideo(opcode byte, ptsUs uint64, annexB []byte) {
	if d.send == nil || len(annexB) == 0 {
		return
	}
	payload := make([]byte, 8+len(annexB))
	binary.BigEndian.PutUint64(payload[0:8], ptsUs)
	copy(payload[8:], annexB)
	d.send(protocol.WireFrame{
		Channel: protocol.ChanMacDisplayVideo,
		Type:    opcode,
		Payload: payload,
	})
}

func (d *DisplayStreamer) preferredVirtualPosString() string {
	if b, err := os.ReadFile(d.posConfigPath); err == nil {
		var p savedDisplayPos
		if json.Unmarshal(b, &p) == nil {
			return fmt.Sprintf("%dx%d", p.X, p.Y)
		}
	}
	mons, err := d.hypr.Monitors()
	if err == nil && len(mons) > 0 {
		maxRight := 0
		alignedY := 0
		for _, m := range mons {
			if m.Name == defaultVirtualOutputName || strings.HasPrefix(m.Name, "HEADLESS-") {
				continue
			}
			lw, _ := MonitorLogicalSize(m)
			if m.X+lw >= maxRight {
				maxRight = m.X + lw
				alignedY = m.Y
			}
		}
		return fmt.Sprintf("%dx%d", maxRight, alignedY)
	}
	return "auto"
}

func (d *DisplayStreamer) saveVirtualPos(x, y int) {
	_ = os.MkdirAll(filepath.Dir(d.posConfigPath), 0o755)
	if b, err := json.Marshal(savedDisplayPos{X: x, Y: y}); err == nil {
		_ = os.WriteFile(d.posConfigPath, b, 0o644)
	}
}

// ExtractCompleteAnnexBNALs splits all complete NAL units (starting with 0x00 0x00 0x00 0x01
// or 0x00 0x00 0x01) from `data`, returning complete NALs and the trailing incomplete remainder.
func ExtractCompleteAnnexBNALs(data []byte) ([][]byte, []byte) {
	starts := findAnnexBStartCodes(data)
	if len(starts) < 2 {
		return nil, data
	}
	nals := make([][]byte, 0, len(starts)-1)
	for i := 0; i < len(starts)-1; i++ {
		s, e := starts[i], starts[i+1]
		if e > s {
			nals = append(nals, normalizeStartCode4(data[s:e]))
		}
	}
	rem := append([]byte(nil), data[starts[len(starts)-1]:]...)
	return nals, rem
}

// ExtractAllAnnexBNALs flushes all NAL units including the final trailing NAL (used on idle flush / EOF).
func ExtractAllAnnexBNALs(data []byte) [][]byte {
	starts := findAnnexBStartCodes(data)
	if len(starts) == 0 {
		return nil
	}
	nals := make([][]byte, 0, len(starts))
	for i := 0; i < len(starts); i++ {
		s := starts[i]
		e := len(data)
		if i+1 < len(starts) {
			e = starts[i+1]
		}
		if e > s {
			nals = append(nals, normalizeStartCode4(data[s:e]))
		}
	}
	return nals
}

func findAnnexBStartCodes(data []byte) []int {
	var starts []int
	for i := 0; i+3 < len(data); i++ {
		if data[i] == 0 && data[i+1] == 0 {
			if data[i+2] == 1 {
				starts = append(starts, i)
				i += 2
			} else if i+3 < len(data) && data[i+2] == 0 && data[i+3] == 1 {
				starts = append(starts, i)
				i += 3
			}
		}
	}
	return starts
}

func normalizeStartCode4(nal []byte) []byte {
	if len(nal) >= 4 && nal[0] == 0 && nal[1] == 0 && nal[2] == 0 && nal[3] == 1 {
		cp := make([]byte, len(nal))
		copy(cp, nal)
		return cp
	}
	if len(nal) >= 3 && nal[0] == 0 && nal[1] == 0 && nal[2] == 1 {
		cp := make([]byte, len(nal)+1)
		cp[0], cp[1], cp[2], cp[3] = 0, 0, 0, 1
		copy(cp[4:], nal[3:])
		return cp
	}
	return nal
}

// AnnexBNALType returns the H.264 NAL unit type (bits 0..4 of the header byte).
func AnnexBNALType(nal []byte) byte {
	if len(nal) >= 5 && nal[0] == 0 && nal[1] == 0 && nal[2] == 0 && nal[3] == 1 {
		return nal[4] & 0x1F
	}
	if len(nal) >= 4 && nal[0] == 0 && nal[1] == 0 && nal[2] == 1 {
		return nal[3] & 0x1F
	}
	return 0
}
