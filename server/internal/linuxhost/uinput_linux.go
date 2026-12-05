//go:build linux

package linuxhost

import (
	"encoding/binary"
	"fmt"
	"log"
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

	relX           = 0x00
	relY           = 0x01
	relHWheel      = 0x06
	relWheel       = 0x08
	relWheelHiRes  = 0x0b
	relHWheelHiRes = 0x0c

	absX = 0x00
	absY = 0x01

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

	busUSB = 0x03

	inputPropPointer = 0x00
	inputPropDirect  = 0x01

	// Verified Linux uinput ioctl numbers (identical on amd64 and arm64)
	uiDevCreate  = 0x5501
	uiDevDestroy = 0x5502
	uiSetEvBit   = 0x40045564
	uiSetKeyBit  = 0x40045565
	uiSetRelBit  = 0x40045566
	uiSetAbsBit  = 0x40045567
	uiSetPropBit = 0x4004556e
)

type inputID struct {
	BusType uint16
	Vendor  uint16
	Product uint16
	Version uint16
}

// Legacy uinput_user_dev works universally on every Linux 4.x/5.x/6.x kernel (amd64 & arm64).
type uinputUserDev struct {
	Name      [80]byte
	ID        inputID
	FFEffects uint32
	AbsMax    [64]int32
	AbsMin    [64]int32
	AbsFuzz   [64]int32
	AbsFlat   [64]int32
}

// VirtualInput manages clean, separate libinput-compatible /dev/uinput devices:
//   - mouseFD: pure relative pointer (ID_INPUT_MOUSE=1, BUS_USB, INPUT_PROP_POINTER)
//   - kbdFD:   pure keyboard (ID_INPUT_KEYBOARD=1, BUS_USB)
//   - absFD:   optional absolute pointer (never fails mouse creation)
//
// Separating mouse and keyboard avoids the classic libinput quirk where mixing 248 keyboard
// keys onto a BUS_VIRTUAL mouse causes Wayland/Hyprland to drop relative pointer moves.
type VirtualInput struct {
	mu           sync.Mutex
	mouseFD      *os.File
	kbdFD        *os.File
	absFD        *os.File
	avail        bool
	reason       string
	lastTry      time.Time
	scrollAccumY int32
	scrollAccumX int32
}

func NewVirtualInput() *VirtualInput {
	v := &VirtualInput{}
	v.initLocked()
	return v
}

func (v *VirtualInput) initLocked() {
	v.lastTry = time.Now()
	if v.mouseFD == nil {
		mfd, err := openUinputMouse()
		if err != nil {
			v.avail = false
			v.reason = fmt.Sprintf("/dev/uinput unavailable (%v) — run: sudo setfacl -m u:$USER:rw /dev/uinput", err)
			return
		}
		v.mouseFD = mfd
		log.Printf("[jync-linux] /dev/uinput mouse device ready (Jync Virtual Mouse)")
	}
	if v.kbdFD == nil {
		if kfd, err := openUinputKeyboard(); err == nil {
			v.kbdFD = kfd
		} else {
			log.Printf("[jync-linux] /dev/uinput keyboard warning: %v", err)
		}
	}
	if v.absFD == nil {
		if afd, err := openUinputAbsPointer(); err == nil {
			v.absFD = afd
		}
	}
	v.avail = true
	v.reason = ""
}

// Reinit forces an immediate retry of /dev/uinput device creation (e.g. after fixing permissions).
func (v *VirtualInput) Reinit() (bool, string) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if !v.avail {
		v.initLocked()
	}
	return v.avail, v.reason
}

func (v *VirtualInput) ensureReadyLocked() bool {
	if v.mouseFD != nil {
		return true
	}
	if time.Since(v.lastTry) >= 3*time.Second {
		v.initLocked()
	}
	return v.mouseFD != nil
}

func (v *VirtualInput) Available() (bool, string) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if !v.avail && time.Since(v.lastTry) >= 5*time.Second {
		v.initLocked()
	}
	return v.avail, v.reason
}

func (v *VirtualInput) Close() {
	v.mu.Lock()
	defer v.mu.Unlock()
	closeUinputFD(&v.mouseFD)
	closeUinputFD(&v.kbdFD)
	closeUinputFD(&v.absFD)
	v.avail = false
}

func closeUinputFD(fp **os.File) {
	if *fp != nil {
		_, _, _ = syscall.Syscall(syscall.SYS_IOCTL, (*fp).Fd(), uiDevDestroy, 0)
		_ = (*fp).Close()
		*fp = nil
	}
}

func (v *VirtualInput) MoveRel(dx, dy int32) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if !v.ensureReadyLocked() {
		return
	}
	if dx != 0 {
		writeEvent(v.mouseFD, evRel, relX, dx)
	}
	if dy != 0 {
		writeEvent(v.mouseFD, evRel, relY, dy)
	}
	writeEvent(v.mouseFD, evSyn, synReport, 0)
}

func (v *VirtualInput) Button(code uint16, pressed bool) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if !v.ensureReadyLocked() {
		return
	}
	val := int32(0)
	if pressed {
		val = 1
	}
	writeEvent(v.mouseFD, evKey, code, val)
	writeEvent(v.mouseFD, evSyn, synReport, 0)
}

func (v *VirtualInput) Scroll(dx, dy int32) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if !v.ensureReadyLocked() {
		return
	}
	if dy != 0 {
		hiY := dy * 15
		writeEvent(v.mouseFD, evRel, relWheelHiRes, hiY)
		v.scrollAccumY += hiY
		if notches := v.scrollAccumY / 120; notches != 0 {
			writeEvent(v.mouseFD, evRel, relWheel, notches)
			v.scrollAccumY -= notches * 120
		}
	}
	if dx != 0 {
		hiX := dx * 15
		writeEvent(v.mouseFD, evRel, relHWheelHiRes, hiX)
		v.scrollAccumX += hiX
		if notches := v.scrollAccumX / 120; notches != 0 {
			writeEvent(v.mouseFD, evRel, relHWheel, notches)
			v.scrollAccumX -= notches * 120
		}
	}
	writeEvent(v.mouseFD, evSyn, synReport, 0)
}

func (v *VirtualInput) Key(code uint16, pressed bool) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if !v.ensureReadyLocked() || v.kbdFD == nil {
		return
	}
	val := int32(0)
	if pressed {
		val = 1
	}
	writeEvent(v.kbdFD, evKey, code, val)
	writeEvent(v.kbdFD, evSyn, synReport, 0)
}

func (v *VirtualInput) KeyCombo(mods []uint16, key uint16) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if !v.ensureReadyLocked() || v.kbdFD == nil {
		return
	}
	for _, m := range mods {
		writeEvent(v.kbdFD, evKey, m, 1)
	}
	writeEvent(v.kbdFD, evKey, key, 1)
	writeEvent(v.kbdFD, evSyn, synReport, 0)
	time.Sleep(12 * time.Millisecond)
	writeEvent(v.kbdFD, evKey, key, 0)
	for i := len(mods) - 1; i >= 0; i-- {
		writeEvent(v.kbdFD, evKey, mods[i], 0)
	}
	writeEvent(v.kbdFD, evSyn, synReport, 0)
}

// MoveAbs moves the virtual absolute pointer to normalized desktop coordinates (0..65535).
func (v *VirtualInput) MoveAbs(x, y int32) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if !v.ensureReadyLocked() || v.absFD == nil {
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
	if !v.ensureReadyLocked() {
		return
	}
	target := v.absFD
	if target == nil {
		target = v.mouseFD
	}
	val := int32(0)
	if pressed {
		val = 1
	}
	writeEvent(target, evKey, code, val)
	writeEvent(target, evSyn, synReport, 0)
}

func ioctl(fd uintptr, req uintptr, arg uintptr) error {
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, fd, req, arg)
	if errno != 0 {
		return errno
	}
	return nil
}

func openUinputMouse() (*os.File, error) {
	f, err := os.OpenFile("/dev/uinput", os.O_WRONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	fd := f.Fd()
	for _, ev := range []uintptr{evSyn, evKey, evRel} {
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
	_ = ioctl(fd, uiSetPropBit, inputPropPointer)

	var dev uinputUserDev
	copy(dev.Name[:], "Jync Virtual Mouse")
	dev.ID = inputID{BusType: busUSB, Vendor: 0x4A59, Product: 0x0001, Version: 1}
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

func openUinputKeyboard() (*os.File, error) {
	f, err := os.OpenFile("/dev/uinput", os.O_WRONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	fd := f.Fd()
	for _, ev := range []uintptr{evSyn, evKey} {
		if err := ioctl(fd, uiSetEvBit, ev); err != nil {
			_ = f.Close()
			return nil, err
		}
	}
	for k := uintptr(1); k <= 248; k++ {
		_ = ioctl(fd, uiSetKeyBit, k)
	}

	var dev uinputUserDev
	copy(dev.Name[:], "Jync Virtual Keyboard")
	dev.ID = inputID{BusType: busUSB, Vendor: 0x4A59, Product: 0x0002, Version: 1}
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
	for _, ev := range []uintptr{evSyn, evKey, evAbs} {
		if err := ioctl(fd, uiSetEvBit, ev); err != nil {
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
	for _, abs := range []uintptr{absX, absY} {
		if err := ioctl(fd, uiSetAbsBit, abs); err != nil {
			_ = f.Close()
			return nil, err
		}
	}
	_ = ioctl(fd, uiSetPropBit, inputPropDirect)

	var dev uinputUserDev
	copy(dev.Name[:], "Jync Virtual Monitor Touch")
	dev.ID = inputID{BusType: busUSB, Vendor: 0x4A59, Product: 0x0003, Version: 1}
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

func createFIFO(path string) error {
	return syscall.Mkfifo(path, 0o600)
}
