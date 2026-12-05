package linuxhost

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
)

// HyprMonitor mirrors the JSON output of `hyprctl -j monitors`.
type HyprMonitor struct {
	ID          int     `json:"id"`
	Name        string  `json:"name"`
	Description string  `json:"description"`
	Width       int     `json:"width"`
	Height      int     `json:"height"`
	RefreshRate float64 `json:"refreshRate"`
	X           int     `json:"x"`
	Y           int     `json:"y"`
	Scale       float64 `json:"scale"`
	Focused     bool    `json:"focused"`
	ActiveWS    struct {
		ID   int    `json:"id"`
		Name string `json:"name"`
	} `json:"activeWorkspace"`
}

// HyprClient mirrors the JSON output of `hyprctl -j clients`.
type HyprClient struct {
	Address   string `json:"address"`
	Mapped    bool   `json:"mapped"`
	Hidden    bool   `json:"hidden"`
	At        [2]int `json:"at"`
	Size      [2]int `json:"size"`
	Workspace struct {
		ID   int    `json:"id"`
		Name string `json:"name"`
	} `json:"workspace"`
	Monitor          int    `json:"monitor"`
	Class            string `json:"class"`
	InitialClass     string `json:"initialClass"`
	Title            string `json:"title"`
	PID              int32  `json:"pid"`
	Fullscreen       int    `json:"fullscreen"`
	FullscreenClient int    `json:"fullscreenClient"`
	FocusHistoryID   int    `json:"focusHistoryID"`
}

// HyprActiveWindow mirrors `hyprctl -j activewindow`.
type HyprActiveWindow struct {
	Address string `json:"address"`
	Class   string `json:"class"`
	Title   string `json:"title"`
	PID     int32  `json:"pid"`
}

// MonitorLayoutUpdate represents a dragged monitor position/mode to apply in Hyprland.
type MonitorLayoutUpdate struct {
	Name        string  `json:"name"`
	Width       int     `json:"width"`
	Height      int     `json:"height"`
	RefreshRate float64 `json:"refreshRate"`
	X           int     `json:"x"`
	Y           int     `json:"y"`
	Scale       float64 `json:"scale"`
}

// HyprlandClient wraps `hyprctl` and Hyprland's real-time UNIX event socket (`.socket2.sock`).
// It dynamically discovers `XDG_RUNTIME_DIR`, `HYPRLAND_INSTANCE_SIGNATURE`, and `WAYLAND_DISPLAY`
// so `jyncd` works reliably even when started from `systemd --user` before Hyprland exports env vars.
type HyprlandClient struct {
	hyprctlPath string
}

func NewHyprlandClient() *HyprlandClient {
	p, _ := exec.LookPath("hyprctl")
	return &HyprlandClient{hyprctlPath: p}
}

// ResolveEnv discovers the live XDG_RUNTIME_DIR, active HYPRLAND_INSTANCE_SIGNATURE,
// and active WAYLAND_DISPLAY socket on disk if missing or stale in the process environment.
func (h *HyprlandClient) ResolveEnv() (xdgRuntimeDir, hyprSig, waylandDisplay string) {
	xdgRuntimeDir = os.Getenv("XDG_RUNTIME_DIR")
	if xdgRuntimeDir == "" {
		candidate := fmt.Sprintf("/run/user/%d", os.Getuid())
		if info, err := os.Stat(candidate); err == nil && info.IsDir() {
			xdgRuntimeDir = candidate
		}
	}

	// 1. Validate HYPRLAND_INSTANCE_SIGNATURE from env first; if missing or stale, scan live sockets.
	envSig := os.Getenv("HYPRLAND_INSTANCE_SIGNATURE")
	if envSig != "" && hyprSocketExists(xdgRuntimeDir, envSig) {
		hyprSig = envSig
	} else {
		hyprSig = discoverLiveHyprSignature(xdgRuntimeDir)
	}

	// 2. Validate WAYLAND_DISPLAY from env; if missing or stale, pick active wayland-* socket.
	envWayland := os.Getenv("WAYLAND_DISPLAY")
	if envWayland != "" && xdgRuntimeDir != "" {
		if _, err := os.Stat(filepath.Join(xdgRuntimeDir, envWayland)); err == nil {
			waylandDisplay = envWayland
		}
	}
	if waylandDisplay == "" && xdgRuntimeDir != "" {
		waylandDisplay = discoverLiveWaylandDisplay(xdgRuntimeDir)
	}
	if waylandDisplay == "" {
		waylandDisplay = envWayland
	}

	return xdgRuntimeDir, hyprSig, waylandDisplay
}

// CommandEnv builds an environment slice with live Wayland & Hyprland variables injected.
func (h *HyprlandClient) CommandEnv() []string {
	xdg, sig, wl := h.ResolveEnv()
	base := os.Environ()
	out := make([]string, 0, len(base)+4)
	for _, kv := range base {
		if strings.HasPrefix(kv, "XDG_RUNTIME_DIR=") ||
			strings.HasPrefix(kv, "HYPRLAND_INSTANCE_SIGNATURE=") ||
			strings.HasPrefix(kv, "WAYLAND_DISPLAY=") {
			continue
		}
		out = append(out, kv)
	}
	if xdg != "" {
		out = append(out, "XDG_RUNTIME_DIR="+xdg)
	}
	if sig != "" {
		out = append(out, "HYPRLAND_INSTANCE_SIGNATURE="+sig)
	}
	if wl != "" {
		out = append(out, "WAYLAND_DISPLAY="+wl)
	}
	return out
}

func (h *HyprlandClient) Available() bool {
	if h.hyprctlPath == "" {
		if p, err := exec.LookPath("hyprctl"); err == nil {
			h.hyprctlPath = p
		} else {
			return false
		}
	}
	_, sig, _ := h.ResolveEnv()
	return sig != ""
}

func (h *HyprlandClient) Run(args ...string) ([]byte, error) {
	if h.hyprctlPath == "" {
		if p, err := exec.LookPath("hyprctl"); err == nil {
			h.hyprctlPath = p
		} else {
			return nil, fmt.Errorf("hyprctl not found in PATH")
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, h.hyprctlPath, args...)
	cmd.Env = h.CommandEnv()
	return cmd.CombinedOutput()
}

func (h *HyprlandClient) Dispatch(args ...string) error {
	full := append([]string{"dispatch"}, args...)
	_, err := h.Run(full...)
	return err
}

// MoveCursor warps the Wayland cursor to exact global desktop pixel coordinates via Hyprland IPC.
func (h *HyprlandClient) MoveCursor(x, y int) error {
	return h.Dispatch("movecursor", strconv.Itoa(x), strconv.Itoa(y))
}

// ApplyMonitorLayout updates monitor positions in Hyprland via `hyprctl keyword monitor ...`.
func (h *HyprlandClient) ApplyMonitorLayout(updates []MonitorLayoutUpdate) error {
	if !h.Available() {
		return fmt.Errorf("Hyprland IPC not detected")
	}
	for _, u := range updates {
		if u.Name == "" || u.Width <= 0 || u.Height <= 0 {
			continue
		}
		hz := u.RefreshRate
		if hz <= 1 {
			hz = 60
		}
		scale := u.Scale
		if scale <= 0 {
			scale = 1
		}
		spec := fmt.Sprintf("%s,%dx%d@%.2f,%dx%d,%.2f", u.Name, u.Width, u.Height, hz, u.X, u.Y, scale)
		if out, err := h.Run("keyword", "monitor", spec); err != nil {
			return fmt.Errorf("monitor %s: %v (%s)", u.Name, err, strings.TrimSpace(string(out)))
		}
	}
	return nil
}

func (h *HyprlandClient) Monitors() ([]HyprMonitor, error) {
	out, err := h.Run("-j", "monitors")
	if err != nil {
		return nil, err
	}
	return ParseHyprMonitors(out)
}

func (h *HyprlandClient) Clients() ([]HyprClient, error) {
	out, err := h.Run("-j", "clients")
	if err != nil {
		return nil, err
	}
	return ParseHyprClients(out)
}

func (h *HyprlandClient) ActiveWindow() (*HyprActiveWindow, error) {
	out, err := h.Run("-j", "activewindow")
	if err != nil {
		return nil, err
	}
	var w HyprActiveWindow
	if err := json.Unmarshal(out, &w); err != nil {
		return nil, err
	}
	return &w, nil
}

// WatchEvents listens to Hyprland's real-time UNIX socket2 for instant window/monitor/workspace events.
// Dynamically re-discovers the active Hyprland signature on every reconnect.
func (h *HyprlandClient) WatchEvents(ctx context.Context, onEvent func(eventType, payload string)) {
	for ctx.Err() == nil {
		xdg, sig, _ := h.ResolveEnv()
		if sig == "" {
			select {
			case <-ctx.Done():
				return
			case <-time.After(3 * time.Second):
				continue
			}
		}

		candidates := []string{
			filepath.Join(xdg, "hypr", sig, ".socket2.sock"),
			filepath.Join("/tmp/hypr", sig, ".socket2.sock"),
		}

		var conn net.Conn
		for _, sock := range candidates {
			if sock == "" {
				continue
			}
			c, err := net.DialTimeout("unix", sock, 2*time.Second)
			if err == nil {
				conn = c
				break
			}
		}
		if conn == nil {
			select {
			case <-ctx.Done():
				return
			case <-time.After(3 * time.Second):
				continue
			}
		}

		go func(c net.Conn) {
			<-ctx.Done()
			_ = c.Close()
		}(conn)

		sc := bufio.NewScanner(conn)
		for sc.Scan() {
			line := sc.Text()
			if ev, payload, ok := strings.Cut(line, ">>"); ok {
				onEvent(ev, payload)
			}
		}
		_ = conn.Close()

		select {
		case <-ctx.Done():
			return
		case <-time.After(1 * time.Second):
		}
	}
}

func hyprSocketExists(xdgRuntimeDir, sig string) bool {
	if sig == "" {
		return false
	}
	if xdgRuntimeDir != "" {
		if _, err := os.Stat(filepath.Join(xdgRuntimeDir, "hypr", sig, ".socket.sock")); err == nil {
			return true
		}
	}
	if _, err := os.Stat(filepath.Join("/tmp/hypr", sig, ".socket.sock")); err == nil {
		return true
	}
	return false
}

func discoverLiveHyprSignature(xdgRuntimeDir string) string {
	roots := []string{}
	if xdgRuntimeDir != "" {
		roots = append(roots, filepath.Join(xdgRuntimeDir, "hypr"))
	}
	roots = append(roots, "/tmp/hypr")

	type cand struct {
		sig     string
		modTime time.Time
	}
	var found []cand
	for _, root := range roots {
		entries, err := os.ReadDir(root)
		if err != nil {
			continue
		}
		for _, e := range entries {
			if !e.IsDir() {
				continue
			}
			sock := filepath.Join(root, e.Name(), ".socket.sock")
			info, err := os.Stat(sock)
			if err != nil {
				continue
			}
			// Verify the socket is actually listening (not a leftover dead directory).
			if c, err := net.DialTimeout("unix", sock, 200*time.Millisecond); err == nil {
				_ = c.Close()
				found = append(found, cand{sig: e.Name(), modTime: info.ModTime()})
			}
		}
	}
	if len(found) == 0 {
		return ""
	}
	sort.Slice(found, func(i, j int) bool {
		return found[i].modTime.After(found[j].modTime)
	})
	return found[0].sig
}

func discoverLiveWaylandDisplay(xdgRuntimeDir string) string {
	entries, err := os.ReadDir(xdgRuntimeDir)
	if err != nil {
		return ""
	}
	var candidates []string
	for _, e := range entries {
		name := e.Name()
		if !strings.HasPrefix(name, "wayland-") || strings.HasSuffix(name, ".lock") {
			continue
		}
		sock := filepath.Join(xdgRuntimeDir, name)
		if c, err := net.DialTimeout("unix", sock, 200*time.Millisecond); err == nil {
			_ = c.Close()
			candidates = append(candidates, name)
		}
	}
	if len(candidates) == 0 {
		return ""
	}
	sort.Strings(candidates)
	// Prefer wayland-1 (Hyprland default on Omarchy) if present, otherwise first live socket.
	for _, c := range candidates {
		if c == "wayland-1" {
			return c
		}
	}
	return candidates[0]
}

func ParseHyprMonitors(raw []byte) ([]HyprMonitor, error) {
	var mons []HyprMonitor
	if err := json.Unmarshal(raw, &mons); err != nil {
		return nil, err
	}
	sort.Slice(mons, func(i, j int) bool {
		if absInt(mons[i].X-mons[j].X) > 20 {
			return mons[i].X < mons[j].X
		}
		return mons[i].Y < mons[j].Y
	})
	return mons, nil
}

func ParseHyprClients(raw []byte) ([]HyprClient, error) {
	var clients []HyprClient
	if err := json.Unmarshal(raw, &clients); err != nil {
		return nil, err
	}
	return clients, nil
}

func absInt(v int) int {
	if v < 0 {
		return -v
	}
	return v
}
