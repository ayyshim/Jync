package hub

import (
	"path/filepath"
	"testing"

	"dev.jync/server/internal/adb"
)

func TestKnownDeviceStorePersistDedupeAndForget(t *testing.T) {
	path := filepath.Join(t.TempDir(), "known_devices.json")
	store := NewKnownDeviceStore(path)

	store.Remember(adb.Device{Serial: "192.168.1.50:41234", Model: "A059", DisplayName: "A059"}, "", 0, "adb_tunnel")
	store.Remember(adb.Device{Serial: "adb-tls-1", Model: "A059", DisplayName: "A059"}, "", 0, "direct_lan")

	list := store.List()
	if len(list) != 1 {
		t.Fatalf("expected deduplication by model, got %d entries: %+v", len(list), list)
	}
	if list[0].LastHost != "192.168.1.50" || list[0].LastPort != 41234 {
		t.Fatalf("expected preserved lastHost/lastPort across mDNS reconnect, got %+v", list[0])
	}

	// Reload from disk
	reloaded := NewKnownDeviceStore(path)
	if len(reloaded.List()) != 1 || reloaded.List()[0].Model != "A059" {
		t.Fatalf("expected persisted known device on reload, got %+v", reloaded.List())
	}

	remaining := reloaded.Forget("adb-tls-1")
	if len(remaining) != 0 {
		t.Fatalf("expected Forget to remove device, got %+v", remaining)
	}
}
