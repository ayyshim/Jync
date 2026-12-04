package linuxhost

import (
	"encoding/json"
	"os/exec"
	"sync"

	"dev.jync/server/internal/protocol"
)

const (
	NotifPosted  byte = 0x01
	NotifRemoved byte = 0x02
	NotifDismiss byte = 0x03
	NotifReply   byte = 0x04
)

type NotificationItem struct {
	Key            string `json:"key"`
	PackageName    string `json:"packageName"`
	AppName        string `json:"appName"`
	Title          string `json:"title"`
	Text           string `json:"text"`
	TimestampMs    int64  `json:"timestampMs"`
	IconPngBase64  string `json:"iconPngBase64,omitempty"`
	ReplyActionKey string `json:"replyActionKey,omitempty"`
	ReplyLabel     string `json:"replyLabel,omitempty"`
}

type NotificationRemovedEvent struct {
	Key string `json:"key"`
}

// NotificationBridge relays Android notifications to Omarchy's mako/swaync via `notify-send`
// and exposes live active notifications + dismiss/reply actions to the Web Control Center.
type NotificationBridge struct {
	mu      sync.RWMutex
	enabled bool
	active  []NotificationItem
	send    func(protocol.WireFrame)
}

func NewNotificationBridge(send func(protocol.WireFrame)) *NotificationBridge {
	return &NotificationBridge{
		enabled: true,
		send:    send,
	}
}

func (n *NotificationBridge) SetEnabled(enabled bool) {
	n.mu.Lock()
	n.enabled = enabled
	n.mu.Unlock()
}

func (n *NotificationBridge) IsEnabled() bool {
	n.mu.RLock()
	defer n.mu.RUnlock()
	return n.enabled
}

func (n *NotificationBridge) Active() []NotificationItem {
	n.mu.RLock()
	defer n.mu.RUnlock()
	out := make([]NotificationItem, len(n.active))
	copy(out, n.active)
	return out
}

func (n *NotificationBridge) HandleFrame(frame protocol.WireFrame) {
	switch frame.Type {
	case NotifPosted:
		var ev NotificationItem
		if err := json.Unmarshal(frame.Payload, &ev); err != nil {
			return
		}
		n.mu.Lock()
		enabled := n.enabled
		filtered := make([]NotificationItem, 0, len(n.active)+1)
		filtered = append(filtered, ev)
		for _, old := range n.active {
			if old.Key != ev.Key {
				filtered = append(filtered, old)
			}
		}
		if len(filtered) > 50 {
			filtered = filtered[:50]
		}
		n.active = filtered
		n.mu.Unlock()

		if enabled {
			go postDesktopNotification(ev)
		}

	case NotifRemoved:
		var ev NotificationRemovedEvent
		if err := json.Unmarshal(frame.Payload, &ev); err != nil {
			return
		}
		n.mu.Lock()
		filtered := n.active[:0]
		for _, item := range n.active {
			if item.Key != ev.Key {
				filtered = append(filtered, item)
			}
		}
		n.active = filtered
		n.mu.Unlock()
	}
}

func (n *NotificationBridge) Dismiss(key string) {
	n.mu.Lock()
	filtered := n.active[:0]
	for _, item := range n.active {
		if item.Key != key {
			filtered = append(filtered, item)
		}
	}
	n.active = filtered
	n.mu.Unlock()

	if f, err := protocol.NewJSONFrame(protocol.ChanNotifications, NotifDismiss, 0, map[string]string{"key": key}); err == nil && n.send != nil {
		n.send(f)
	}
}

func (n *NotificationBridge) Reply(key, replyKey, text string) {
	payload := map[string]string{
		"key":            key,
		"replyActionKey": replyKey,
		"text":           text,
	}
	if f, err := protocol.NewJSONFrame(protocol.ChanNotifications, NotifReply, 0, payload); err == nil && n.send != nil {
		n.send(f)
	}
}

func postDesktopNotification(ev NotificationItem) {
	bin, err := exec.LookPath("notify-send")
	if err != nil {
		return
	}
	app := ev.AppName
	if app == "" {
		app = "Jync"
	}
	title := ev.Title
	if title == "" {
		title = app
	}
	_ = exec.Command(bin, "-a", app, title, ev.Text).Run()
}
