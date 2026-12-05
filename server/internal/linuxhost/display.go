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

// MonitorLayoutItem exposes full Hyprland monitor geometry for the Control Center arrangement canvas.
type MonitorLayoutItem struct {
	Index       int     `json:"index"`
	ID          int     `json:"id"`
	Name        string  `json:"name"`
	Description string  `json:"description"`
	X           int     `json:"x"`
	Y           int     `json:"y"`
	Width       int     `json:"width"`
	Height      int     `json:"height"`
	RefreshRate float64 `json:"refreshRate"`
	Scale       float64 `json:"scale"`
	IsVirtual   bool    `json:"isVirtual"`
	IsStreaming bool    `json:"isStreaming"`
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
	defer d.mu.RUnlock()
	return d.state
}

func (d *DisplayStreamer) Layout() []MonitorLayoutItem {
	d.RefreshDisplays(false)
	d.mu.RLock()
	defer d.mu.RUnlock()
	out := make([]MonitorLayoutItem, len(d.layout))
	copy(out, d.layout)
	return out
}

func (d *DisplayStreamer) isVirtualNameLocked(name string) bool {
	if name == defaultVirtualOutputName || strings.HasPrefix(name, "HEADLESS-") {
		return true
	}
	return d.virtualOutputName != "" && name == d.virtualOutputName
}

// ActiveDisplayBounds returns the streamed monitor's bounds and the full Hyprland desktop bounds
// so direct Android touch coordinates map pixel-accurately onto the streamed monitor.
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
	minX, minY := mons[0].X, mons[0].Y
	maxX, maxY := mons[0].X+mons[0].Width, mons[0].Y+mons[0].Height
	var target *DisplayRect
	for _, m := range mons {
		if m.X < minX {
			minX = m.X
		}
		if m.Y < minY {
			minY = m.Y
		}
		if m.X+m.Width > maxX {
			maxX = m.X + m.Width
		}
		if m.Y+m.Height > maxY {
			maxY = m.Y + m.Height
		}
		if m.Name == outName {
			r := DisplayRect{X: m.X, Y: m.Y, Width: m.Width, Height: m.Height}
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
		if isVirt {
			d.saveVirtualPos(m.X, m.Y)
			layout = append(layout, MonitorLayoutItem{
				Index:       0,
				ID:          m.ID,
				Name:        m.Name,
				Description: "Jync Display",
				X:           m.X,
				Y:           m.Y,
				Width:       m.Width,
				Height:      m.Height,
				RefreshRate: m.RefreshRate,
				Scale:       scale,
				IsVirtual:   true,
				IsStreaming: activeNow && activeOut == m.Name,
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
			Index:       physIdx,
			ID:          m.ID,
			Name:        m.Name,
			Description: name,
			X:           m.X,
			Y:           m.Y,
			Width:       m.Width,
			Height:      m.Height,
			RefreshRate: m.RefreshRate,
			Scale:       scale,
			IsVirtual:   false,
			IsStreaming: activeNow && activeOut == m.Name,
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

// ArrangeMonitors applies dragged monitor coordinates live in Hyprland and persists Jync virtual display origin.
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
	time.Sleep(120 * time.Millisecond)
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
	for _, m := range beforeMons {
		existing[m.Name] = true
		// Clean up any leftover Jync-Display from an earlier crash
		if m.Name == defaultVirtualOutputName {
			_, _ = d.hypr.Run("output", "remove", m.Name)
			time.Sleep(150 * time.Millisecond)
			delete(existing, m.Name)
		}
	}

	// Hyprland >= 0.42 supports custom name; older versions require 0 name args and assign HEADLESS-N.
	if out, err := d.hypr.Run("output", "create", "headless", defaultVirtualOutputName); err != nil {
		log.Printf("[jync-linux] named headless output failed (%v: %s), retrying unnamed headless", err, strings.TrimSpace(string(out)))
		if out2, err2 := d.hypr.Run("output", "create", "headless"); err2 != nil {
			return "", fmt.Errorf("Failed to create Hyprland virtual display: %v (%s)", err2, strings.TrimSpace(string(out2)))
		}
	}

	// Poll Hyprland for the newly created headless output name (up to 1.5s)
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
	time.Sleep(250 * time.Millisecond)
	log.Printf("[jync-linux] Virtual display ready: %s (%dx%d@%d at %s)", createdName, width, height, fps, posStr)
	return createdName, nil
}

// runCaptureWithFallback launches `wf-recorder` with low-latency baseline H.264 flags and
// automatically retries with minimal compatible flags if an encoder option is rejected.
func (d *DisplayStreamer) runCaptureWithFallback(ctx context.Context, mode, outputName string, width, height, fps, bitrate int) {
	kbps := bitrate / 1000
	if kbps < 2000 {
		kbps = 2000
	}
	env := d.hypr.CommandEnv()

	profiles := [][]string{
		// Profile 1: Ultra-low-latency libx264 yuv420p (universal across Intel/AMD/NVIDIA & headless outputs)
		{
			"-y",
			"-o", outputName,
			"-m", "h264",
			"-f", "-",
			"-c", "libx264",
			"-x", "yuv420p",
			"-F", fmt.Sprintf("fps=%d", fps),
			"-p", "preset=ultrafast",
			"-p", "tune=zerolatency",
			"-p", "profile=baseline",
			"-p", fmt.Sprintf("x264-params=keyint=%d:min-keyint=%d:scenecut=0:vbv-maxrate=%d:vbv-bufsize=%d:repeat-headers=1", fps, fps, kbps, kbps/2),
		},
		// Profile 2: Minimal fallback without -F or x264-params (in case older wf-recorder/ffmpeg rejects them)
		{
			"-y",
			"-o", outputName,
			"-m", "h264",
			"-f", "-",
			"-c", "libx264",
			"-x", "yuv420p",
			"-p", "preset=ultrafast",
			"-p", "tune=zerolatency",
		},
	}

	var lastErr string
	for idx, args := range profiles {
		if ctx.Err() != nil {
			return
		}
		emitted, errMsg := d.runSingleCapture(ctx, env, args)
		if ctx.Err() != nil {
			return
		}
		if emitted > 0 {
			// Stream ran and later ended unexpectedly (e.g. monitor disconnected)
			log.Printf("[jync-linux] wf-recorder stopped after %d frames: %s", emitted, errMsg)
			if errMsg != "" {
				d.setError(mode, "Display capture stopped: "+errMsg)
			} else {
				d.Stop()
			}
			return
		}
		lastErr = errMsg
		log.Printf("[jync-linux] wf-recorder profile #%d emitted 0 frames (%s), trying fallback…", idx+1, errMsg)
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

func (d *DisplayStreamer) runSingleCapture(ctx context.Context, env []string, args []string) (int, string) {
	wfPath, err := exec.LookPath("wf-recorder")
	if err != nil {
		return 0, "wf-recorder not found"
	}
	cmd := exec.CommandContext(ctx, wfPath, args...)
	cmd.Env = env

	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return 0, err.Error()
	}
	stderr, err := cmd.StderrPipe()
	if err != nil {
		return 0, err.Error()
	}

	if err := cmd.Start(); err != nil {
		return 0, err.Error()
	}

	d.mu.Lock()
	d.streamCmd = cmd
	d.mu.Unlock()

	var stderrBuf bytes.Buffer
	var stderrDone sync.WaitGroup
	stderrDone.Add(1)
	go func() {
		defer stderrDone.Done()
		buf := make([]byte, 4096)
		for {
			n, rerr := stderr.Read(buf)
			if n > 0 {
				if stderrBuf.Len() < 8192 {
					stderrBuf.Write(buf[:n])
				}
			}
			if rerr != nil {
				return
			}
		}
	}()

	emitted := d.streamAnnexBLoop(ctx, stdout)
	_ = cmd.Wait()
	stderrDone.Wait()

	errSummary := extractLastErrorLine(stderrBuf.String())
	return emitted, errSummary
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
		// Save current position before removing so arrangement is preserved next time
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

// streamAnnexBLoop reads a raw Annex-B H.264 byte stream and emits CONFIG_H264, FRAME_IDR,
// and FRAME_DELTA packets over ChanMacDisplayVideo (0x06).
// Uses a 12ms idle flush timer so static frames (e.g. Frame #1 of a fresh Extend desktop)
// flush immediately instead of waiting for the next Wayland damage event.
func (d *DisplayStreamer) streamAnnexBLoop(ctx context.Context, stdout io.ReadCloser) int {
	defer stdout.Close()

	chunkCh := make(chan []byte, 32)
	go func() {
		defer close(chunkCh)
		tmp := make([]byte, 64*1024)
		for {
			n, err := stdout.Read(tmp)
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
	emittedFrames := 0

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
			sps = append([]byte(nil), nal...)
		case 8: // PPS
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
		case 5: // IDR keyframe
			pts := uint64(time.Now().UnixMicro())
			d.mu.Lock()
			cfg := d.cachedConfig
			d.cachedIDR = append([]byte(nil), nal...)
			d.cachedIDRPts = pts
			d.mu.Unlock()
			if len(cfg) > 0 {
				d.emitVideo(VideoConfigH264, pts, cfg)
			}
			d.emitVideo(VideoFrameIDR, pts, nal)
			emittedFrames++
		case 1: // Non-IDR delta slice
			pts := uint64(time.Now().UnixMicro())
			d.emitVideo(VideoFrameDelta, pts, nal)
			emittedFrames++
		}
	}

	for {
		select {
		case <-ctx.Done():
			return emittedFrames
		case chunk, ok := <-chunkCh:
			if !ok {
				// EOF: flush any final trailing NAL cleanly
				for _, nal := range ExtractAllAnnexBNALs(buf.Bytes()) {
					processNAL(nal)
				}
				return emittedFrames
			}
			buf.Write(chunk)
			nals, rem := ExtractCompleteAnnexBNALs(buf.Bytes())
			buf.Reset()
			buf.Write(rem)
			for _, nal := range nals {
				processNAL(nal)
			}
			if buf.Len() > 4 {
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
	// Default: place cleanly to the right of all physical monitors (never wedged between D1 and D2)
	mons, err := d.hypr.Monitors()
	if err == nil && len(mons) > 0 {
		maxRight := 0
		alignedY := 0
		for _, m := range mons {
			if m.Name == defaultVirtualOutputName || strings.HasPrefix(m.Name, "HEADLESS-") {
				continue
			}
			if m.X+m.Width >= maxRight {
				maxRight = m.X + m.Width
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
