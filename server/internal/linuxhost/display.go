package linuxhost

import (
	"bufio"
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
	"sync"
	"time"

	"dev.jync/server/internal/protocol"
)

const (
	VideoConfigH264 byte = 0x01
	VideoFrameIDR   byte = 0x03
	VideoFrameDelta byte = 0x04

	virtualOutputName = "Jync-Display"
)

type DisplayInfo struct {
	Index     int    `json:"index"`
	DisplayID uint32 `json:"displayId"`
	Name      string `json:"name"`
	Width     int    `json:"width"`
	Height    int    `json:"height"`
	IsVirtual bool   `json:"isVirtual"`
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
	mu           sync.RWMutex
	hypr         *HyprlandClient
	send         func(protocol.WireFrame)
	state        DisplayStateEvent
	targetOutput string
	isVirtual    bool
	streamCancel context.CancelFunc
	streamCmd    *exec.Cmd

	cachedConfig []byte
	cachedIDR    []byte
	cachedIDRPts uint64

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
	physical := make([]DisplayInfo, 0, len(mons))
	for _, m := range mons {
		if m.Name == virtualOutputName {
			d.saveVirtualPos(m.X, m.Y)
			continue
		}
		idx := len(physical) + 1
		name := m.Description
		if name == "" {
			name = m.Name
		}
		physical = append(physical, DisplayInfo{
			Index:     idx,
			DisplayID: uint32(m.ID + 1),
			Name:      name,
			Width:     m.Width,
			Height:    m.Height,
			IsVirtual: false,
		})
	}
	d.mu.Lock()
	d.state.Displays = physical
	d.mu.Unlock()
	if broadcast {
		d.BroadcastState()
	}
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
	if fps > 120 {
		fps = 120
	}
	bitrate := req.Bitrate
	if bitrate <= 0 {
		bitrate = 8_000_000
	}

	if !d.hypr.Available() {
		d.setError(mode, "Hyprland IPC not detected (HYPRLAND_INSTANCE_SIGNATURE missing).")
		return
	}

	var outputName string
	var activeIdx int

	if mode == "extend" {
		// Native Hyprland headless virtual display — zero kernel hacks, clean teardown!
		if _, err := d.hypr.Run("output", "create", "headless", virtualOutputName); err != nil {
			d.setError(mode, fmt.Sprintf("Failed to create Hyprland virtual display: %v", err))
			return
		}
		posStr := d.preferredVirtualPosString()
		spec := fmt.Sprintf("%s,%dx%d@%d,%s,1", virtualOutputName, width, height, fps, posStr)
		if _, err := d.hypr.Run("keyword", "monitor", spec); err != nil {
			log.Printf("[jync-linux] monitor keyword warning: %v", err)
		}
		time.Sleep(250 * time.Millisecond)
		outputName = virtualOutputName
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
			if m.Name != virtualOutputName {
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

	ctx, cancel := context.WithCancel(context.Background())
	cmd, stdout, err := buildCaptureCommand(ctx, outputName, width, height, fps, bitrate)
	if err != nil {
		cancel()
		if mode == "extend" {
			_, _ = d.hypr.Run("output", "remove", virtualOutputName)
		}
		d.setError(mode, err.Error())
		return
	}

	if err := cmd.Start(); err != nil {
		cancel()
		if mode == "extend" {
			_, _ = d.hypr.Run("output", "remove", virtualOutputName)
		}
		d.setError(mode, fmt.Sprintf("Failed to start capture (%v)", err))
		return
	}

	idxCopy := activeIdx
	d.mu.Lock()
	d.streamCancel = cancel
	d.streamCmd = cmd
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

	d.BroadcastState()
	go d.streamAnnexBLoop(ctx, cmd, stdout)
}

func (d *DisplayStreamer) Stop() {
	d.StopInternal(true)
}

func (d *DisplayStreamer) StopInternal(broadcast bool) {
	d.mu.Lock()
	cancel := d.streamCancel
	cmd := d.streamCmd
	wasVirtual := d.isVirtual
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
		_, _ = cmd.Process.Wait()
	}
	if wasVirtual {
		// Save current position before removing so arrangement is preserved next time
		d.RefreshDisplays(false)
		_, _ = d.hypr.Run("output", "remove", virtualOutputName)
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
	d.BroadcastState()
}

// buildCaptureCommand selects the best installed Wayland low-latency H.264 capturer on Omarchy:
// 1. wl-screenrec (GPU DMA-BUF zero-copy H.264)
// 2. wf-recorder (standard Wayland screen recorder with VAAPI or ultrafast zerolatency x264)
func buildCaptureCommand(ctx context.Context, output string, w, h, fps, bitrate int) (*exec.Cmd, io.ReadCloser, error) {
	kbps := bitrate / 1000
	if kbps < 2000 {
		kbps = 2000
	}

	if wf, err := exec.LookPath("wf-recorder"); err == nil {
		args := []string{
			"-o", output,
			"-m", "h264",
			"-f", "/dev/stdout",
			"-r", fmt.Sprintf("%d", fps),
		}
		if hasVAAPIRenderNode() {
			args = append(args,
				"-c", "h264_vaapi",
				"-d", "/dev/dri/renderD128",
				"-p", "profile=constrained_baseline",
				"-p", fmt.Sprintf("b=%dk", kbps),
				"-p", fmt.Sprintf("g=%d", fps*2),
			)
		} else {
			args = append(args,
				"-c", "libx264",
				"-p", "preset=ultrafast",
				"-p", "tune=zerolatency",
				"-p", "profile=baseline",
				"-p", fmt.Sprintf("b=%dk", kbps),
				"-p", fmt.Sprintf("g=%d", fps*2),
			)
		}
		cmd := exec.CommandContext(ctx, wf, args...)
		stdout, err := cmd.StdoutPipe()
		if err != nil {
			return nil, nil, err
		}
		return cmd, stdout, nil
	}

	return nil, nil, fmt.Errorf("wf-recorder not installed — run `sudo pacman -S wf-recorder` (or install-omarchy.sh)")
}

func hasVAAPIRenderNode() bool {
	if _, err := os.Stat("/dev/dri/renderD128"); err != nil {
		return false
	}
	// Verify libva drivers exist on Arch/Omarchy
	for _, p := range []string{"/usr/lib/dri/iHD_drv_video.so", "/usr/lib/dri/radeonsi_drv_video.so", "/usr/lib/dri/nvidia_drv_video.so"} {
		if _, err := os.Stat(p); err == nil {
			return true
		}
	}
	return false
}

// streamAnnexBLoop reads a raw Annex-B H.264 byte stream and emits CONFIG_H264, FRAME_IDR,
// and FRAME_DELTA packets over ChanMacDisplayVideo (0x06) matching Android MediaCodec's wire format.
func (d *DisplayStreamer) streamAnnexBLoop(ctx context.Context, cmd *exec.Cmd, stdout io.ReadCloser) {
	defer func() {
		_ = stdout.Close()
		_ = cmd.Wait()
	}()

	reader := bufio.NewReaderSize(stdout, 256*1024)
	var buf bytes.Buffer
	chunk := make([]byte, 64*1024)
	var sps, pps []byte

	for ctx.Err() == nil {
		n, err := reader.Read(chunk)
		if n > 0 {
			buf.Write(chunk[:n])
			nals, rem := ExtractCompleteAnnexBNALs(buf.Bytes())
			buf.Reset()
			buf.Write(rem)

			for _, nal := range nals {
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
				case 1: // Non-IDR delta slice
					pts := uint64(time.Now().UnixMicro())
					d.emitVideo(VideoFrameDelta, pts, nal)
				}
			}
		}
		if err != nil {
			return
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
			if m.Name == virtualOutputName {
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
