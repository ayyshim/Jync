package hub

import (
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"dev.jync/server/internal/adb"
)

// KnownDevice stores a previously connected Android device so both macOS and Omarchy
// Control Centers remember devices across restarts and allow 1-click reconnect.
type KnownDevice struct {
	Serial        string `json:"serial"`
	Model         string `json:"model,omitempty"`
	DisplayName   string `json:"displayName"`
	LastHost      string `json:"lastHost,omitempty"`
	LastPort      int    `json:"lastPort,omitempty"`
	LastSeenMs    int64  `json:"lastSeenMs"`
	TransportMode string `json:"transportMode,omitempty"`
}

type KnownDeviceStore struct {
	mu      sync.RWMutex
	path    string
	devices []KnownDevice
}

func NewKnownDeviceStore(customPath string) *KnownDeviceStore {
	p := customPath
	if p == "" {
		home, _ := os.UserHomeDir()
		p = filepath.Join(home, ".config", "jync", "known_devices.json")
	}
	s := &KnownDeviceStore{path: p}
	s.load()
	return s
}

func (s *KnownDeviceStore) List() []KnownDevice {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]KnownDevice, len(s.devices))
	copy(out, s.devices)
	return out
}

func (s *KnownDeviceStore) Remember(dev adb.Device, explicitHost string, explicitPort int, transportMode string) {
	if dev.Serial == "" && dev.Model == "" {
		return
	}
	host := strings.TrimSpace(explicitHost)
	port := explicitPort
	if host == "" || port <= 0 {
		if h, pStr, ok := strings.Cut(dev.Serial, ":"); ok && net.ParseIP(h) != nil {
			if p, err := strconv.Atoi(pStr); err == nil && p > 0 {
				host = h
				port = p
			}
		}
	}

	displayName := strings.TrimSpace(dev.DisplayName)
	if displayName == "" {
		if dev.Model != "" {
			displayName = strings.ReplaceAll(dev.Model, "_", " ")
		} else {
			displayName = dev.Serial
		}
	}

	s.mu.Lock()
	var existing *KnownDevice
	filtered := make([]KnownDevice, 0, len(s.devices)+1)
	for _, old := range s.devices {
		sameSerial := dev.Serial != "" && old.Serial == dev.Serial
		sameModel := dev.Model != "" && old.Model != "" && strings.EqualFold(old.Model, dev.Model)
		if sameSerial || sameModel {
			copyOld := old
			existing = &copyOld
			continue
		}
		filtered = append(filtered, old)
	}

	entry := KnownDevice{
		Serial:        dev.Serial,
		Model:         dev.Model,
		DisplayName:   displayName,
		LastHost:      host,
		LastPort:      port,
		LastSeenMs:    time.Now().UnixMilli(),
		TransportMode: transportMode,
	}
	if existing != nil {
		if entry.Model == "" {
			entry.Model = existing.Model
		}
		if entry.DisplayName == "" {
			entry.DisplayName = existing.DisplayName
		}
		if entry.LastHost == "" {
			entry.LastHost = existing.LastHost
		}
		if entry.LastPort <= 0 {
			entry.LastPort = existing.LastPort
		}
		if entry.TransportMode == "" {
			entry.TransportMode = existing.TransportMode
		}
	}

	filtered = append([]KnownDevice{entry}, filtered...)
	sort.SliceStable(filtered, func(i, j int) bool {
		return filtered[i].LastSeenMs > filtered[j].LastSeenMs
	})
	if len(filtered) > 12 {
		filtered = filtered[:12]
	}
	s.devices = filtered
	s.mu.Unlock()

	s.save()
}

func (s *KnownDeviceStore) UpdateHost(serial, host, transportMode string) {
	if serial == "" || host == "" {
		return
	}
	s.mu.Lock()
	changed := false
	for i := range s.devices {
		if s.devices[i].Serial == serial {
			if net.ParseIP(host) != nil {
				s.devices[i].LastHost = host
			}
			if transportMode != "" {
				s.devices[i].TransportMode = transportMode
			}
			s.devices[i].LastSeenMs = time.Now().UnixMilli()
			changed = true
			break
		}
	}
	s.mu.Unlock()
	if changed {
		s.save()
	}
}

func (s *KnownDeviceStore) Forget(serial string) []KnownDevice {
	serial = strings.TrimSpace(serial)
	s.mu.Lock()
	filtered := make([]KnownDevice, 0, len(s.devices))
	for _, d := range s.devices {
		if d.Serial == serial || (serial != "" && strings.EqualFold(d.Model, serial)) {
			continue
		}
		filtered = append(filtered, d)
	}
	s.devices = filtered
	out := make([]KnownDevice, len(filtered))
	copy(out, filtered)
	s.mu.Unlock()
	s.save()
	return out
}

func (s *KnownDeviceStore) load() {
	b, err := os.ReadFile(s.path)
	if err != nil {
		return
	}
	var list []KnownDevice
	if json.Unmarshal(b, &list) == nil {
		s.devices = list
	}
}

func (s *KnownDeviceStore) save() {
	s.mu.RLock()
	list := make([]KnownDevice, len(s.devices))
	copy(list, s.devices)
	s.mu.RUnlock()

	_ = os.MkdirAll(filepath.Dir(s.path), 0o755)
	if b, err := json.MarshalIndent(list, "", "  "); err == nil {
		_ = os.WriteFile(s.path, b, 0o644)
	}
}
