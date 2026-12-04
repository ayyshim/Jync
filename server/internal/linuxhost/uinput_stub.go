//go:build !linux

package linuxhost

// Linux input codes exposed identically on non-Linux builds so shared input logic & tests compile everywhere.
const (
	btnLeft   = 0x110
	btnRight  = 0x111
	btnMiddle = 0x112

	keyEsc       = 1
	keyMinus     = 12
	keyEqual     = 13
	keyBackspace = 14
	keyTab       = 15
	keyEnter     = 28
	keyLeftCtrl  = 29
	keyLeftShift = 42
	keyLeftAlt   = 56
	keySpace     = 57
	keyLeft      = 105
	keyRight     = 106
	keyUp        = 103
	keyDown      = 108
	keyDelete    = 111
	keyLeftMeta  = 125
)

// VirtualInput is a no-op stub on non-Linux platforms (macOS uses Swift RemoteInputInjector).
type VirtualInput struct{}

func NewVirtualInput() *VirtualInput         { return &VirtualInput{} }
func (v *VirtualInput) Available() (bool, string) { return false, "non-linux platform" }
func (v *VirtualInput) Close()               {}
func (v *VirtualInput) MoveRel(dx, dy int32) {}
func (v *VirtualInput) Button(code uint16, pressed bool) {}
func (v *VirtualInput) Scroll(dx, dy int32)  {}
func (v *VirtualInput) Key(code uint16, pressed bool) {}
func (v *VirtualInput) KeyCombo(mods []uint16, key uint16) {}
func (v *VirtualInput) MoveAbs(x, y int32)   {}
func (v *VirtualInput) AbsButton(code uint16, pressed bool) {}
