package linuxhost

import (
	"encoding/binary"
	"math"
	"os/exec"
	"sync"
	"time"

	"dev.jync/server/internal/protocol"
)

// Input opcodes matching app/Multiplexer/ProtocolMessages.swift & companion WireProtocol.kt.
const (
	InputMacMouseMove    byte = 0x10
	InputMacMouseButton  byte = 0x11
	InputMacScroll       byte = 0x12
	InputMacKeyEvent     byte = 0x13
	InputMacTextInput    byte = 0x14
	InputMacGesture      byte = 0x15
	InputMacDisplayTouch byte = 0x16
)

// Gesture kinds matching MacGestureKind.
const (
	GestureMissionControl byte = 0x01
	GestureAppExpose      byte = 0x02
	GestureSpaceLeft      byte = 0x03
	GestureSpaceRight     byte = 0x04
	GestureShowDesktop    byte = 0x05
	GestureLaunchpad      byte = 0x06
	GestureZoomIn         byte = 0x07
	GestureZoomOut        byte = 0x08
	GestureNavBack        byte = 0x09
	GestureNavForward     byte = 0x0A
)

// DisplayRect describes a monitor's logical bounds in the Hyprland compositor layout.
type DisplayRect struct {
	X      int
	Y      int
	Width  int
	Height int
}

// TrackpadSettings configures sensitivity and scrolling direction for Omarchy Trackpad.
type TrackpadSettings struct {
	Enabled          bool    `json:"enabled"`
	NaturalScrolling bool    `json:"naturalScrolling"`
	Speed            float64 `json:"speed"`
}

// InputInjector translates incoming Jync Trackpad, Gesture, Keyboard, and Direct Monitor Touch
// frames into native kernel /dev/uinput events and Hyprland dispatches.
type InputInjector struct {
	mu                  sync.RWMutex
	enabled             bool
	naturalScrolling    bool
	speed               float64
	uinput              *VirtualInput
	hypr                *HyprlandClient
	activeDisplayBounds func() (*DisplayRect, DisplayRect) // (targetMonitor, totalDesktop)
}

func NewInputInjector(hypr *HyprlandClient, boundsProvider func() (*DisplayRect, DisplayRect)) *InputInjector {
	return &InputInjector{
		enabled:             true,
		naturalScrolling:    true,
		speed:               1.4,
		uinput:              NewVirtualInput(),
		hypr:                hypr,
		activeDisplayBounds: boundsProvider,
	}
}

func (in *InputInjector) Close() {
	in.uinput.Close()
}

func (in *InputInjector) SetEnabled(enabled bool) {
	in.mu.Lock()
	in.enabled = enabled
	in.mu.Unlock()
}

func (in *InputInjector) UpdateSettings(enabled *bool, naturalScrolling *bool, speed *float64) TrackpadSettings {
	in.mu.Lock()
	defer in.mu.Unlock()
	if enabled != nil {
		in.enabled = *enabled
	}
	if naturalScrolling != nil {
		in.naturalScrolling = *naturalScrolling
	}
	if speed != nil {
		s := *speed
		if s < 0.4 {
			s = 0.4
		} else if s > 3.5 {
			s = 3.5
		}
		in.speed = s
	}
	return TrackpadSettings{
		Enabled:          in.enabled,
		NaturalScrolling: in.naturalScrolling,
		Speed:            in.speed,
	}
}

func (in *InputInjector) Settings() TrackpadSettings {
	in.mu.RLock()
	defer in.mu.RUnlock()
	return TrackpadSettings{
		Enabled:          in.enabled,
		NaturalScrolling: in.naturalScrolling,
		Speed:            in.speed,
	}
}

func (in *InputInjector) IsEnabled() bool {
	in.mu.RLock()
	defer in.mu.RUnlock()
	return in.enabled
}

func (in *InputInjector) Status() (bool, string) {
	return in.uinput.Available()
}

func (in *InputInjector) Reinit() (bool, string) {
	return in.uinput.Reinit()
}

func (in *InputInjector) HandleFrame(frame protocol.WireFrame) {
	in.mu.RLock()
	enabled := in.enabled
	natural := in.naturalScrolling
	speed := in.speed
	in.mu.RUnlock()
	if !enabled {
		return
	}

	switch frame.Type {
	case InputMacMouseMove:
		if len(frame.Payload) < 4 {
			return
		}
		rawDX := float64(int16(binary.BigEndian.Uint16(frame.Payload[0:2])))
		rawDY := float64(int16(binary.BigEndian.Uint16(frame.Payload[2:4])))
		dx := int32(math.Round(rawDX * speed))
		dy := int32(math.Round(rawDY * speed))
		if dx == 0 && rawDX != 0 {
			if rawDX > 0 {
				dx = 1
			} else {
				dx = -1
			}
		}
		if dy == 0 && rawDY != 0 {
			if rawDY > 0 {
				dy = 1
			} else {
				dy = -1
			}
		}
		in.uinput.MoveRel(dx, dy)

	case InputMacMouseButton:
		if len(frame.Payload) < 2 {
			return
		}
		code := mouseButtonCode(frame.Payload[0])
		switch frame.Payload[1] {
		case 0: // down
			in.uinput.Button(code, true)
		case 1: // up
			in.uinput.Button(code, false)
		case 2: // click
			in.uinput.Button(code, true)
			time.Sleep(8 * time.Millisecond)
			in.uinput.Button(code, false)
		case 3: // doubleClick
			in.uinput.Button(code, true)
			time.Sleep(8 * time.Millisecond)
			in.uinput.Button(code, false)
			time.Sleep(35 * time.Millisecond)
			in.uinput.Button(code, true)
			time.Sleep(8 * time.Millisecond)
			in.uinput.Button(code, false)
		}

	case InputMacScroll:
		if len(frame.Payload) < 4 {
			return
		}
		dx := int32(int16(binary.BigEndian.Uint16(frame.Payload[0:2])))
		dy := int32(int16(binary.BigEndian.Uint16(frame.Payload[2:4])))
		if !natural {
			dx = -dx
			dy = -dy
		}
		in.uinput.Scroll(dx, dy)

	case InputMacGesture:
		if len(frame.Payload) < 1 {
			return
		}
		in.handleGesture(frame.Payload[0])

	case InputMacKeyEvent:
		if len(frame.Payload) < 5 {
			return
		}
		state := frame.Payload[0]
		macKeyCode := binary.BigEndian.Uint16(frame.Payload[1:3])
		modMask := binary.BigEndian.Uint16(frame.Payload[3:5])
		in.handleKeyEvent(state, macKeyCode, modMask)

	case InputMacTextInput:
		if len(frame.Payload) == 0 {
			return
		}
		in.typeText(string(frame.Payload))

	case InputMacDisplayTouch:
		if len(frame.Payload) < 10 {
			return
		}
		action := frame.Payload[0]
		normX := math.Float32frombits(binary.BigEndian.Uint32(frame.Payload[2:6]))
		normY := math.Float32frombits(binary.BigEndian.Uint32(frame.Payload[6:10]))
		in.handleDisplayTouch(action, normX, normY)
	}
}

func (in *InputInjector) handleGesture(kind byte) {
	switch kind {
	case GestureSpaceLeft:
		_ = in.hypr.Dispatch("workspace", "e-1")
	case GestureSpaceRight:
		_ = in.hypr.Dispatch("workspace", "e+1")
	case GestureMissionControl:
		if err := in.hypr.Dispatch("hyprexpo:expo", "toggle"); err != nil {
			_ = in.hypr.Dispatch("togglespecialworkspace", "magic")
		}
	case GestureAppExpose:
		_ = in.hypr.Dispatch("cyclenext")
	case GestureShowDesktop:
		_ = in.hypr.Dispatch("togglespecialworkspace", "desktop")
	case GestureLaunchpad:
		go func() {
			env := in.hypr.CommandEnv()
			for _, bin := range []string{"walker", "wofi", "rofi"} {
				if p, err := exec.LookPath(bin); err == nil {
					cmd := exec.Command(p)
					cmd.Env = env
					_ = cmd.Start()
					return
				}
			}
		}()
	case GestureZoomIn:
		in.uinput.KeyCombo([]uint16{keyLeftCtrl}, keyEqual)
	case GestureZoomOut:
		in.uinput.KeyCombo([]uint16{keyLeftCtrl}, keyMinus)
	case GestureNavBack:
		in.uinput.KeyCombo([]uint16{keyLeftAlt}, keyLeft)
	case GestureNavForward:
		in.uinput.KeyCombo([]uint16{keyLeftAlt}, keyRight)
	}
}

func (in *InputInjector) handleDisplayTouch(action byte, normX, normY float32) {
	if in.activeDisplayBounds == nil {
		return
	}
	target, desktop := in.activeDisplayBounds()
	if target == nil || target.Width <= 0 || target.Height <= 0 || desktop.Width <= 0 || desktop.Height <= 0 {
		return
	}

	nx := math.Max(0, math.Min(1, float64(normX)))
	ny := math.Max(0, math.Min(1, float64(normY)))
	px := target.X + int(math.Round(nx*float64(target.Width)))
	py := target.Y + int(math.Round(ny*float64(target.Height)))

	// Prefer Hyprland `movecursor` for pixel-exact positioning across mixed-scale / headless monitors,
	// falling back to uinput EV_ABS if Hyprland IPC is unavailable.
	movedViaHypr := false
	if in.hypr != nil && in.hypr.Available() {
		if err := in.hypr.MoveCursor(px, py); err == nil {
			movedViaHypr = true
		}
	}
	if !movedViaHypr {
		absX, absY := MapMonitorTouchToDesktopAbs(normX, normY, *target, desktop)
		in.uinput.MoveAbs(absX, absY)
	}

	clickBtn := func(code uint16, pressed bool) {
		if movedViaHypr {
			in.uinput.Button(code, pressed)
		} else {
			in.uinput.AbsButton(code, pressed)
		}
	}

	switch action {
	case 0: // move
	case 1: // down
		clickBtn(btnLeft, true)
	case 2: // up
		clickBtn(btnLeft, false)
	case 3: // click
		clickBtn(btnLeft, true)
		time.Sleep(10 * time.Millisecond)
		clickBtn(btnLeft, false)
	case 4: // doubleClick
		clickBtn(btnLeft, true)
		time.Sleep(10 * time.Millisecond)
		clickBtn(btnLeft, false)
		time.Sleep(35 * time.Millisecond)
		clickBtn(btnLeft, true)
		time.Sleep(10 * time.Millisecond)
		clickBtn(btnLeft, false)
	case 5: // rightClick
		clickBtn(btnRight, true)
		time.Sleep(10 * time.Millisecond)
		clickBtn(btnRight, false)
	}
}

// MapMonitorTouchToDesktopAbs converts a normalized (0..1, 0..1) touch point on `target`
// into uinput absolute coordinates (0..65535) spanning the full Hyprland `desktop` bounding box.
func MapMonitorTouchToDesktopAbs(normX, normY float32, target, desktop DisplayRect) (int32, int32) {
	nx := float64(normX)
	ny := float64(normY)
	if nx < 0 {
		nx = 0
	} else if nx > 1 {
		nx = 1
	}
	if ny < 0 {
		ny = 0
	} else if ny > 1 {
		ny = 1
	}
	px := float64(target.X) + nx*float64(target.Width)
	py := float64(target.Y) + ny*float64(target.Height)

	ax := int32(math.Round(((px - float64(desktop.X)) / float64(desktop.Width)) * 65535.0))
	ay := int32(math.Round(((py - float64(desktop.Y)) / float64(desktop.Height)) * 65535.0))
	if ax < 0 {
		ax = 0
	} else if ax > 65535 {
		ax = 65535
	}
	if ay < 0 {
		ay = 0
	} else if ay > 65535 {
		ay = 65535
	}
	return ax, ay
}

func (in *InputInjector) handleKeyEvent(state byte, macKeyCode, modMask uint16) {
	linuxKey := macKeyCodeToLinux(macKeyCode)
	if linuxKey == 0 {
		return
	}
	var mods []uint16
	if (modMask & (1 << 0)) != 0 { // Command -> Ctrl on Linux (standard copy/paste/tab shortcuts)
		mods = append(mods, keyLeftCtrl)
	}
	if (modMask & (1 << 1)) != 0 {
		mods = append(mods, keyLeftShift)
	}
	if (modMask & (1 << 2)) != 0 {
		mods = append(mods, keyLeftAlt)
	}
	if (modMask & (1 << 3)) != 0 {
		mods = append(mods, keyLeftCtrl)
	}

	switch state {
	case 0: // down
		in.uinput.Key(linuxKey, true)
	case 1: // up
		in.uinput.Key(linuxKey, false)
	case 2: // press
		in.uinput.KeyCombo(mods, linuxKey)
	}
}

func (in *InputInjector) typeText(text string) {
	env := in.hypr.CommandEnv()
	if p, err := exec.LookPath("wtype"); err == nil {
		cmd := exec.Command(p, text)
		cmd.Env = env
		_ = cmd.Run()
		return
	}
	if p, err := exec.LookPath("ydotool"); err == nil {
		cmd := exec.Command(p, "type", text)
		cmd.Env = env
		_ = cmd.Run()
	}
}

func mouseButtonCode(btn byte) uint16 {
	switch btn {
	case 1:
		return btnRight
	case 2:
		return btnMiddle
	default:
		return btnLeft
	}
}

// Maps macOS virtual keycodes (Carbon kVK_*) sent by Android Companion keyboard to Linux evdev keycodes.
func macKeyCodeToLinux(mac uint16) uint16 {
	switch mac {
	case 0:
		return keyA
	case 1:
		return keyS
	case 2:
		return keyD
	case 3:
		return keyF
	case 4:
		return keyH
	case 5:
		return keyG
	case 6:
		return keyZ
	case 7:
		return keyX
	case 8:
		return keyC
	case 9:
		return keyV
	case 11:
		return keyB
	case 12:
		return keyQ
	case 13:
		return keyW
	case 14:
		return keyE
	case 15:
		return keyR
	case 16:
		return keyY
	case 17:
		return keyT
	case 24:
		return keyEqual
	case 27:
		return keyMinus
	case 31:
		return keyO
	case 32:
		return keyU
	case 34:
		return keyI
	case 35:
		return keyP
	case 36:
		return keyEnter
	case 37:
		return keyL
	case 38:
		return keyJ
	case 40:
		return keyK
	case 45:
		return keyN
	case 46:
		return keyM
	case 48:
		return keyTab
	case 49:
		return keySpace
	case 51:
		return keyBackspace
	case 53:
		return keyEsc
	case 117:
		return keyDelete
	case 123:
		return keyLeft
	case 124:
		return keyRight
	case 125:
		return keyDown
	case 126:
		return keyUp
	default:
		return 0
	}
}
