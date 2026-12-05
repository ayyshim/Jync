//go:build !linux

package linuxhost

import "fmt"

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
	keyQ         = 16
	keyW         = 17
	keyE         = 18
	keyR         = 19
	keyT         = 20
	keyY         = 21
	keyU         = 22
	keyI         = 23
	keyO         = 24
	keyP         = 25
	keyEnter     = 28
	keyLeftCtrl  = 29
	keyA         = 30
	keyS         = 31
	keyD         = 32
	keyF         = 33
	keyG         = 34
	keyH         = 35
	keyJ         = 36
	keyK         = 37
	keyL         = 38
	keyLeftShift = 42
	keyZ         = 44
	keyX         = 45
	keyC         = 46
	keyV         = 47
	keyB         = 48
	keyN         = 49
	keyM         = 50
	keyLeftAlt   = 56
	keySpace     = 57
	keyUp        = 103
	keyLeft      = 105
	keyRight     = 106
	keyDown      = 108
	keyDelete    = 111
	keyLeftMeta  = 125
)

// VirtualInput is a no-op stub on non-Linux platforms (macOS uses Swift RemoteInputInjector).
type VirtualInput struct{}

func NewVirtualInput() *VirtualInput             { return &VirtualInput{} }
func (v *VirtualInput) Available() (bool, string) { return false, "non-linux platform" }
func (v *VirtualInput) Reinit() (bool, string)    { return false, "non-linux platform" }
func (v *VirtualInput) Close()                    {}
func (v *VirtualInput) MoveRel(dx, dy int32)      {}
func (v *VirtualInput) Button(code uint16, pressed bool) {}
func (v *VirtualInput) Scroll(dx, dy int32)       {}
func (v *VirtualInput) Key(code uint16, pressed bool) {}
func (v *VirtualInput) KeyCombo(mods []uint16, key uint16) {}
func (v *VirtualInput) MoveAbs(x, y int32)        {}
func (v *VirtualInput) AbsButton(code uint16, pressed bool) {}

func createFIFO(_ string) error {
	return fmt.Errorf("mkfifo only supported on linux")
}
