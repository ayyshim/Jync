package linuxhost

import (
	"testing"
)

func TestParseHyprMonitorsSortsLeftToRight(t *testing.T) {
	raw := []byte(`[
		{"id":1,"name":"DP-2","description":"Right Monitor","width":1920,"height":1080,"x":1920,"y":0},
		{"id":0,"name":"DP-1","description":"Left Monitor","width":1920,"height":1080,"x":0,"y":0}
	]`)
	mons, err := ParseHyprMonitors(raw)
	if err != nil {
		t.Fatalf("ParseHyprMonitors error: %v", err)
	}
	if len(mons) != 2 || mons[0].Name != "DP-1" || mons[1].Name != "DP-2" {
		t.Fatalf("expected DP-1 then DP-2, got %+v", mons)
	}
}

func TestMapMonitorTouchToDesktopAbs(t *testing.T) {
	// Dual 1920x1080 monitors side-by-side + 1600x720 virtual display on the right
	desktop := DisplayRect{X: 0, Y: 0, Width: 5440, Height: 1080}
	target := DisplayRect{X: 3840, Y: 0, Width: 1600, Height: 720}

	ax, ay := MapMonitorTouchToDesktopAbs(0.5, 0.5, target, desktop)
	// Center of target = (4640, 360) -> (4640/5440)*65535 = 55897, (360/1080)*65535 = 21845
	if ax < 55800 || ax > 56000 {
		t.Fatalf("unexpected absX=%d", ax)
	}
	if ay < 21800 || ay > 21900 {
		t.Fatalf("unexpected absY=%d", ay)
	}
}

func TestExtractCompleteAnnexBNALs(t *testing.T) {
	stream := []byte{
		0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00, 0x1F, // SPS (type 7)
		0x00, 0x00, 0x01, 0x68, 0xCE, 0x38,             // PPS (type 8, 3-byte start code)
		0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84,       // IDR (incomplete tail)
	}
	nals, rem := ExtractCompleteAnnexBNALs(stream)
	if len(nals) != 2 {
		t.Fatalf("expected 2 complete NALs, got %d", len(nals))
	}
	if AnnexBNALType(nals[0]) != 7 || AnnexBNALType(nals[1]) != 8 {
		t.Fatalf("unexpected NAL types: %d, %d", AnnexBNALType(nals[0]), AnnexBNALType(nals[1]))
	}
	if AnnexBNALType(rem) != 5 {
		t.Fatalf("expected IDR remainder (type 5), got %d", AnnexBNALType(rem))
	}

	flushed := ExtractAllAnnexBNALs(rem)
	if len(flushed) != 1 || AnnexBNALType(flushed[0]) != 5 {
		t.Fatalf("expected ExtractAllAnnexBNALs to flush trailing IDR, got %d NALs", len(flushed))
	}
}

func TestTrackpadSettingsAndKeyMapping(t *testing.T) {
	in := NewInputInjector(NewHyprlandClient(), nil)
	defer in.Close()

	nat := false
	spd := 2.2
	st := in.UpdateSettings(nil, &nat, &spd)
	if !st.Enabled || st.NaturalScrolling || st.Speed != 2.2 {
		t.Fatalf("unexpected trackpad settings: %+v", st)
	}
	if macKeyCodeToLinux(8) != keyC || macKeyCodeToLinux(9) != keyV || macKeyCodeToLinux(6) != keyZ {
		t.Fatalf("expected Cmd+C/V/Z keycodes to map to Linux evdev codes")
	}
}

func TestLogicalMonitorSizeAndSliceHeaderDetection(t *testing.T) {
	lw, lh := MonitorLogicalSize(HyprMonitor{Width: 2560, Height: 1600, Scale: 1.6})
	if lw != 1600 || lh != 1000 {
		t.Fatalf("expected 1600x1000 logical size, got %dx%d", lw, lh)
	}
	// first_mb_in_slice == 0 starts with 0x80 bit set
	firstSlice := []byte{0, 0, 0, 1, 0x65, 0x88, 0x84}
	// continuation slice (first_mb_in_slice > 0) starts with 0 bit
	contSlice := []byte{0, 0, 0, 1, 0x65, 0x42, 0x10}
	if !isNewPictureSlice(firstSlice) {
		t.Fatalf("expected first_mb_in_slice=0 to be detected as new picture")
	}
	if isNewPictureSlice(contSlice) {
		t.Fatalf("expected continuation slice to NOT start a new picture")
	}
}
