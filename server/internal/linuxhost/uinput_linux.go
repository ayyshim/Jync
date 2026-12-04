//go:build linux

package linuxhost

import (
	"encoding/binary"
	"fmt"
	"os"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

// Linux input event types & codes (<linux/input-event-codes.h>)
const (
	evSyn = 0x00
	evKey = 0x01
	evRel = 0x02
	evAbs = 0x03

	synReport = 0x00

	relX          = 0x00
	relY          = 0x01
	relHWheel     = 0x06
	relWheel      = 0x08
	relWheelHiRes = 0x0b
	relHWheelHiRes = 0x0c

	absX = 0x00
	absY = 0x01

	btnLeft   = 0x110
	btnRight  = 0x111
	btnMiddle = 0x112
	btnTouch  = 0x14a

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

	busVirtual = 0x06

	// Verified Linux uinput ioctl numbers (identical on amd64 and arm64)
	uiDevCreate  = 0x5501
	uiDevDestroy = 0x5502
	uiSetEvBit   = 0x40045564
	uiSetKeyBit  = 0x40045565
	uiSetRelBit  = 0x40045566
	uiSetAbsBit  = 0x40045567
)

type inputID struct {
	BusType uint16
	Vendor  uint16
	Product uint16
	Version uint16
}

// Legacy uinput_user_dev works universally on every Linux 4.x/5.x/6.x kernel (amd64 & arm64)
// without needing architecture-specific struct alignment for UI_DEV_SETUP.
type uinputUserDev struct {
	Name       [80]byte
	ID         inputID
	FFEffects  uint32
	AbsMax     [64]int32
	AbsMin     [64]int32
	AbsFuzz    [64]int32
	AbsFlat    [64]int32
}

type inputEvent struct {
	Sec   int64
	Usec  int64
	Type  uint16
	Code  uint16
	Value int32
}

// VirtualInput provides zero-CGo kernel /dev/uinput relative mouse/keyboard + absolute touch devices.
type VirtualInput struct {
	mu     sync.Mutex
	relFD  *os.File
	absFD  *os.File
	avail  bool
	reason string
}

func NewVirtualInput() *VirtualInput {
	v := &VirtualInput{}
	relFD, err := openUinputRelKeyboard()
	if err != nil {
		v.reason = fmt.Sprintf("/dev/uinput unavailable (%v) — run install-omarchy.sh to grant input group access", err)
		return v
	}
	absFD, err := openUinputAbsPointer()
	if err != nil {
		_ = relFD.Close()
		v.reason = fmt.Sprintf("/dev/uinput abs device failed (%v)", err)
		return v
	}
	v.relFD = relFD
	v.absFD = absFD
	v.avail = true
	return v
}

func (v *VirtualInput) Available() (bool, string) {
	v.mu.Lock()
	defer v.mu.Unlock()
	return v.avail, v.reason
}

func (v *VirtualInput) Close() {
	v.mu.Lock()
	defer v.mu.Unlock()
	if v.relFD != nil {
		_, _, _ = syscall.Syscall(syscall.SYS_IOCTL, v.relFD.Fd(), uiDevDestroy, 0)
		_ = v.relFD.Close()
		v.relFD = nil
	}
	if v.absFD != nil {
		_, _, _ = syscall.Syscall(syscall.SYS_IOCTL, v.absFD.Fd(), uiDevDestroy, 0)
		_ = v.absFD.Close()
		v.absFD = nil
	}
	v.avail = false
}

func (v *VirtualInput) MoveRel(dx, dy int32) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if v.relFD == nil {
		return
	}
	if dx != 0 {
		writeEvent(v.relFD, evRel, relX, dx)
	}
	if dy != 0 {
		writeEvent(v.relFD, evRel, relY, dy)
	}
	writeEvent(v.relFD, evSyn, synReport, 0)
}

func (v *VirtualInput) Button(code uint16, pressed bool) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if v.relFD == nil {
		return
	}
	val := int32(0)
	if pressed {
		val = 1
	}
	writeEvent(v.relFD, evKey, code, val)
	writeEvent(v.relFD, evSyn, synReport, 0)
}

func (v *VirtualInput) Scroll(dx, dy int32) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if v.relFD == nil {
		return
	}
	// Use high-resolution scroll wheel units (120 = 1 detent) for smooth Wayland scrolling
	if dy != 0 {
		writeEvent(v.relFD, evRel, relWheelHiRes, dy*12)
	}
	if dx != 0 {
		writeEvent(v.relFD, evRel, relHWheelHiRes, dx*12)
	}
	writeEvent(v.relFD, evSyn, synReport, 0)
}

func (v *VirtualInput) Key(code uint16, pressed bool) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if v.relFD == nil {
		return
	}
	val := int32(0)
	if pressed {
		val = 1
	}
	writeEvent(v.relFD, evKey, code, val)
	writeEvent(v.relFD, evSyn, synReport, 0)
}

func (v *VirtualInput) KeyCombo(mods []uint16, key uint16) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if v.relFD == nil {
		return
	}
	for _, m := range mods {
		writeEvent(v.relFD, evKey, m, 1)
	}
	writeEvent(v.relFD, evKey, key, 1)
	writeEvent(v.relFD, evSyn, synReport, 0)
	time.Sleep(12 * time.Millisecond)
	writeEvent(v.relFD, evKey, key, 0)
	for i := len(mods) - 1; i >= 0; i-- {
		writeEvent(v.relFD, evKey, mods[i], 0)
	}
	writeEvent(v.relFD, evSyn, synReport, 0)
}

// MoveAbs moves the virtual absolute pointer to normalized desktop coordinates (0..65535).
func (v *VirtualInput) MoveAbs(x, y int32) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if v.absFD == nil {
		return
	}
	if x < 0 {
		x = 0
	} else if x > 65535 {
		x = 65535
	}
	if y < 0 {
		y = 0
	} else if y > 65535 {
		y = 65535
	}
	writeEvent(v.absFD, evAbs, absX, x)
	writeEvent(v.absFD, evAbs, absY, y)
	writeEvent(v.absFD, evSyn, synReport, 0)
}

func (v *VirtualInput) AbsButton(code uint16, pressed bool) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if v.absFD == nil {
		return
	}
	val := int32(0)
	if pressed {
		val = 1
	}
	writeEvent(v.absFD, evKey, code, val)
	writeEvent(v.absFD, evSyn, synReport, 0)
}

func ioctl(fd uintptr, req uintptr, arg uintptr) error {
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, fd, req, arg)
	if errno != 0 {
		return errno
	}
	return nil
}

func openUinputRelKeyboard() (*os.File, error) {
	f, err := os.OpenFile("/dev/uinput", os.O_WRONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	fd := f.Fd()
	for _, ev := range []uintptr{evKey, evRel} {
		if err := ioctl(fd, uiSetEvBit, ev); err != nil {
			_ = f.Close()
			return nil, err
		}
	}
	for _, rel := range []uintptr{relX, relY, relWheel, relHWheel, relWheelHiRes, relHWheelHiRes} {
		if err := ioctl(fd, uiSetRelBit, rel); err != nil {
			_ = f.Close()
			return nil, err
		}
	}
	for _, btn := range []uintptr{btnLeft, btnRight, btnMiddle} {
		if err := ioctl(fd, uiSetKeyBit, btn); err != nil {
			_ = f.Close()
			return nil, err
		}
	}
	// Enable full standard keyboard key range (1..248) for shortcuts & typing
	for k := uintptr(1); k <= 248; k++ {
		_ = ioctl(fd, uiSetKeyBit, k)
	}

	var dev uinputUserDev
	copy(dev.Name[:], "Jync Virtual Trackpad & Keyboard")
	dev.ID = inputID{BusType: busVirtual, Vendor: 0x4A59, Product: 0x0001, Version: 1}
	if err := writeUserDev(f, &dev); err != nil {
		_ = f.Close()
		return nil, err
	}
	if err := ioctl(fd, uiDevCreate, 0); err != nil {
		_ = f.Close()
		return nil, err
	}
	return f, nil
}

func openUinputAbsPointer() (*os.File, error) {
	f, err := os.OpenFile("/dev/uinput", os.O_WRONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	fd := f.Fd()
	for _, ev := range []uintptr{evKey, evAbs} {
		if err := ioctl(fd, uiSetEvBit, ev); err != nil {
			_ = f.Close()
			return nil, err
		}
	}
	for _, btn := range []uintptr{btnLeft, btnRight, btnMiddle, btnTouch} {
		if err := ioctl(fd, uiSetKeyBit, btn); err != nil {
			_ = f.Close()
			return nil, err
		}
	}
	for _, abs := range []uintptr{absX, absY} {
		if err := ioctl(fd, uiSetAbsBit, abs); err != nil {
			_ = f.Close()
			return nil, err
		}
	}

	var dev uinputUserDev
	copy(dev.Name[:], "Jync Virtual Monitor Touch")
	dev.ID = inputID{BusType: busVirtual, Vendor: 0x4A59, Product: 0x0002, Version: 1}
	dev.AbsMin[absX] = 0
	dev.AbsMax[absX] = 65535
	dev.AbsMin[absY] = 0
	dev.AbsMax[absY] = 65535
	if err := writeUserDev(f, &dev); err != nil {
		_ = f.Close()
		return nil, err
	}
	if err := ioctl(fd, uiDevCreate, 0); err != nil {
		_ = f.Close()
		return nil, err
	}
	return f, nil
}

func writeUserDev(f *os.File, dev *uinputUserDev) error {
	size := int(unsafe.Sizeof(*dev))
	buf := unsafe.Slice((*byte)(unsafe.Pointer(dev)), size)
	_, err := f.Write(buf)
	return err
}

func writeEvent(f *os.File, typ, code uint16, val int32) {
	var buf [24]byte
	now := time.Now()
	binary.LittleEndian.PutUint64(buf[0:8], uint64(now.Unix()))
	binary.LittleEndian.PutUint64(buf[8:16], uint64(now.Nanosecond()/1000))
	binary.LittleEndian.PutUint16(buf[16:18], typ)
	binary.LittleEndian.PutUint16(buf[18:20], code)
	binary.LittleEndian.PutUint32(buf[20:24], uint32(val))
	_, _ = f.Write(buf[:])
}
