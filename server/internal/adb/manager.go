package adb

import (
	"archive/zip"
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"
)

var ErrADBNotFound = errors.New("adb binary not found")

type Device struct {
	Serial      string `json:"serial"`
	State       string `json:"state"`
	Model       string `json:"model,omitempty"`
	Product     string `json:"product,omitempty"`
	DisplayName string `json:"displayName"`
	IsOnline    bool   `json:"isOnline"`
}

type DiscoveredService struct {
	Name string `json:"name"`
	Kind string `json:"kind"` // "pairing" or "connect"
	Host string `json:"host"`
	Port int    `json:"port"`
}

// Manager wraps local `adb` discovery, auto-installation, wireless pairing,
// port forwarding, and Android app launch/force-stop.
type Manager struct {
	mu           sync.Mutex
	explicitPath string
	installing   bool
	installLogs  []string
}

func NewManager(explicitPath string) *Manager {
	return &Manager{explicitPath: explicitPath}
}

func (m *Manager) ResolveExecutable() (string, error) {
	var candidates []string
	if m.explicitPath != "" {
		candidates = append(candidates, m.explicitPath)
	}
	if env := os.Getenv("ANDROID_HOME"); env != "" {
		candidates = append(candidates, filepath.Join(env, "platform-tools", "adb"))
	}
	if env := os.Getenv("ANDROID_SDK_ROOT"); env != "" {
		candidates = append(candidates, filepath.Join(env, "platform-tools", "adb"))
	}
	if home, err := os.UserHomeDir(); err == nil {
		candidates = append(candidates,
			filepath.Join(home, "Library", "Application Support", "Jync", "platform-tools", "adb"),
			filepath.Join(home, "Library", "Android", "sdk", "platform-tools", "adb"),
			filepath.Join(home, "Android", "Sdk", "platform-tools", "adb"),
		)
	}
	candidates = append(candidates, "/opt/homebrew/bin/adb", "/usr/local/bin/adb", "/usr/bin/adb")

	for _, p := range candidates {
		if info, err := os.Stat(p); err == nil && !info.IsDir() && (info.Mode()&0111) != 0 {
			return p, nil
		}
	}
	if p, err := exec.LookPath("adb"); err == nil {
		return p, nil
	}
	return "", ErrADBNotFound
}

func (m *Manager) IsInstalled() (bool, string) {
	p, err := m.ResolveExecutable()
	if err != nil {
		return false, ""
	}
	return true, p
}

func (m *Manager) Run(ctx context.Context, args ...string) (string, error) {
	exe, err := m.ResolveExecutable()
	if err != nil {
		return "", err
	}
	if _, hasDeadline := ctx.Deadline(); !hasDeadline {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, 12*time.Second)
		defer cancel()
	}
	cmd := exec.CommandContext(ctx, exe, args...)
	out, err := cmd.CombinedOutput()
	trimmed := strings.TrimSpace(string(out))
	if err != nil {
		if trimmed != "" {
			return trimmed, fmt.Errorf("adb %s failed: %s", strings.Join(args, " "), trimmed)
		}
		return "", fmt.Errorf("adb %s failed: %w", strings.Join(args, " "), err)
	}
	return trimmed, nil
}

func (m *Manager) Devices(ctx context.Context) ([]Device, error) {
	out, err := m.Run(ctx, "devices", "-l")
	if err != nil {
		return nil, err
	}
	return ParseDevices(out), nil
}

func ParseDevices(output string) []Device {
	var devices []Device
	scanner := bufio.NewScanner(strings.NewReader(output))
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" || strings.HasPrefix(line, "List of devices") || strings.HasPrefix(line, "*") {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		dev := Device{
			Serial:   fields[0],
			State:    fields[1],
			IsOnline: fields[1] == "device",
		}
		for _, tok := range fields[2:] {
			if k, v, ok := strings.Cut(tok, ":"); ok {
				switch k {
				case "model":
					dev.Model = strings.ReplaceAll(v, "_", " ")
				case "product":
					dev.Product = v
				}
			}
		}
		if dev.Model != "" {
			dev.DisplayName = dev.Model
		} else {
			dev.DisplayName = dev.Serial
		}
		devices = append(devices, dev)
	}
	return devices
}

func (m *Manager) MDNSServices(ctx context.Context) ([]DiscoveredService, error) {
	out, err := m.Run(ctx, "mdns", "services")
	if err != nil {
		return nil, err
	}
	var services []DiscoveredService
	scanner := bufio.NewScanner(strings.NewReader(out))
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" || strings.HasPrefix(line, "List of") {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < 3 {
			continue
		}
		name, svcType, addr := fields[0], fields[1], fields[2]
		kind := ""
		switch {
		case strings.Contains(svcType, "_adb-tls-pairing"):
			kind = "pairing"
		case strings.Contains(svcType, "_adb-tls-connect"):
			kind = "connect"
		default:
			continue
		}
		host, portStr, ok := strings.Cut(addr, ":")
		if !ok {
			continue
		}
		port, err := strconv.Atoi(portStr)
		if err != nil {
			continue
		}
		services = append(services, DiscoveredService{
			Name: name,
			Kind: kind,
			Host: host,
			Port: port,
		})
	}
	return services, nil
}

func (m *Manager) Pair(ctx context.Context, host string, port int, code string) (string, error) {
	return m.Run(ctx, "pair", fmt.Sprintf("%s:%d", host, port), strings.TrimSpace(code))
}

func (m *Manager) Connect(ctx context.Context, host string, port int) (string, error) {
	return m.Run(ctx, "connect", fmt.Sprintf("%s:%d", host, port))
}

func (m *Manager) Forward(ctx context.Context, serial string, localPort int, remoteAbstract string) error {
	_, err := m.Run(ctx, "-s", serial, "forward", fmt.Sprintf("tcp:%d", localPort), "localabstract:"+remoteAbstract)
	return err
}

func (m *Manager) LaunchApp(ctx context.Context, serial, packageName string) error {
	_, _ = m.Run(ctx, "-s", serial, "shell", "input", "keyevent", "KEYCODE_WAKEUP")
	_, err := m.Run(ctx, "-s", serial, "shell", "monkey", "-p", packageName, "-c", "android.intent.category.LAUNCHER", "1")
	return err
}

func (m *Manager) ForceStopApp(ctx context.Context, serial, packageName string) error {
	_, err := m.Run(ctx, "-s", serial, "shell", "am", "force-stop", packageName)
	return err
}

func (m *Manager) InstallLogs() (bool, []string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	cp := make([]string, len(m.installLogs))
	copy(cp, m.installLogs)
	return m.installing, cp
}

func (m *Manager) appendLog(msg string) {
	m.mu.Lock()
	m.installLogs = append(m.installLogs, msg)
	m.mu.Unlock()
}

// InstallPlatformTools downloads and extracts official Google Android Platform-Tools
// into ~/Library/Application Support/Jync/platform-tools/ without sudo or Homebrew.
func (m *Manager) InstallPlatformTools(ctx context.Context) (string, error) {
	m.mu.Lock()
	if m.installing {
		m.mu.Unlock()
		return "", errors.New("adb installation already in progress")
	}
	m.installing = true
	m.installLogs = []string{"Downloading official Google Android Platform-Tools…"}
	m.mu.Unlock()

	defer func() {
		m.mu.Lock()
		m.installing = false
		m.mu.Unlock()
	}()

	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	baseDir := filepath.Join(home, "Library", "Application Support", "Jync")
	if err := os.MkdirAll(baseDir, 0o755); err != nil {
		return "", err
	}

	dlURL := "https://dl.google.com/android/repository/platform-tools-latest-darwin.zip"
	if runtime.GOOS == "linux" {
		dlURL = "https://dl.google.com/android/repository/platform-tools-latest-linux.zip"
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, dlURL, nil)
	if err != nil {
		return "", err
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		m.appendLog("Download failed: " + err.Error())
		return "", err
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		err := fmt.Errorf("download failed: HTTP %d", resp.StatusCode)
		m.appendLog(err.Error())
		return "", err
	}

	zipPath := filepath.Join(baseDir, "platform-tools-latest.zip")
	f, err := os.Create(zipPath)
	if err != nil {
		return "", err
	}
	if _, err := io.Copy(f, resp.Body); err != nil {
		_ = f.Close()
		return "", err
	}
	_ = f.Close()
	defer os.Remove(zipPath)

	m.appendLog("Extracting platform-tools…")
	destDir := filepath.Join(baseDir, "platform-tools")
	_ = os.RemoveAll(destDir)

	if err := unzipArchive(zipPath, baseDir); err != nil {
		m.appendLog("Extract failed: " + err.Error())
		return "", err
	}

	adbPath := filepath.Join(destDir, "adb")
	_ = os.Chmod(adbPath, 0o755)
	if runtime.GOOS == "darwin" {
		_ = exec.Command("xattr", "-dr", "com.apple.quarantine", destDir).Run()
	}

	m.appendLog("Verifying adb version…")
	ver, err := m.Run(ctx, "version")
	if err != nil {
		m.appendLog("Verification failed: " + err.Error())
		return "", err
	}
	firstLine := strings.Split(ver, "\n")[0]
	m.appendLog("✓ Configured: " + firstLine)
	return adbPath, nil
}

func unzipArchive(src, dest string) error {
	zr, err := zip.OpenReader(src)
	if err != nil {
		return err
	}
	defer zr.Close()

	cleanDest := filepath.Clean(dest) + string(os.PathSeparator)
	for _, zf := range zr.File {
		target := filepath.Join(dest, zf.Name)
		if !strings.HasPrefix(filepath.Clean(target)+string(os.PathSeparator), cleanDest) && filepath.Clean(target) != filepath.Clean(dest) {
			return fmt.Errorf("illegal path in zip: %s", zf.Name)
		}
		if zf.FileInfo().IsDir() {
			if err := os.MkdirAll(target, 0o755); err != nil {
				return err
			}
			continue
		}
		if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
			return err
		}
		rc, err := zf.Open()
		if err != nil {
			return err
		}
		out, err := os.OpenFile(target, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, zf.Mode())
		if err != nil {
			_ = rc.Close()
			return err
		}
		_, copyErr := io.Copy(out, rc)
		_ = out.Close()
		_ = rc.Close()
		if copyErr != nil {
			return copyErr
		}
	}
	return nil
}
