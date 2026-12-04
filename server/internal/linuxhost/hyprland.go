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

// HyprlandClient wraps `hyprctl` and Hyprland's real-time UNIX event socket (`.socket2.sock`).
type HyprlandClient struct {
	hyprctlPath string
}

func NewHyprlandClient() *HyprlandClient {
	p, _ := exec.LookPath("hyprctl")
	return &HyprlandClient{hyprctlPath: p}
}

func (h *HyprlandClient) Available() bool {
	return h.hyprctlPath != "" && os.Getenv("HYPRLAND_INSTANCE_SIGNATURE") != ""
}

func (h *HyprlandClient) Run(args ...string) ([]byte, error) {
	if h.hyprctlPath == "" {
		return nil, fmt.Errorf("hyprctl not found in PATH")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, h.hyprctlPath, args...)
	return cmd.CombinedOutput()
}

func (h *HyprlandClient) Dispatch(args ...string) error {
	full := append([]string{"dispatch"}, args...)
	_, err := h.Run(full...)
	return err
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
func (h *HyprlandClient) WatchEvents(ctx context.Context, onEvent func(eventType, payload string)) {
	sig := os.Getenv("HYPRLAND_INSTANCE_SIGNATURE")
	if sig == "" {
		return
	}
	xdg := os.Getenv("XDG_RUNTIME_DIR")
	candidates := []string{
		filepath.Join(xdg, "hypr", sig, ".socket2.sock"),
		filepath.Join("/tmp/hypr", sig, ".socket2.sock"),
	}

	for ctx.Err() == nil {
		var conn net.Conn
		var err error
		for _, sock := range candidates {
			if sock == "" {
				continue
			}
			conn, err = net.DialTimeout("unix", sock, 2*time.Second)
			if err == nil {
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
