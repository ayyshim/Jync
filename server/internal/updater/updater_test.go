package updater

import "testing"

func TestIsNewerVersion(t *testing.T) {
	cases := []struct {
		cur, lat string
		want     bool
	}{
		{"v0.1.0", "v0.1.1", true},
		{"v0.1.0", "v0.2.0", true},
		{"v0.1.1", "v0.1.1", false},
		{"v0.2.0", "v0.1.9", false},
		{"dev", "v0.1.0", true},
		{"0.1.0", "v0.1.2", true},
	}
	for _, tc := range cases {
		if got := IsNewerVersion(tc.cur, tc.lat); got != tc.want {
			t.Fatalf("IsNewerVersion(%q, %q) = %v, want %v", tc.cur, tc.lat, got, tc.want)
		}
	}
}

func TestSelectDesktopAndAndroidAssets(t *testing.T) {
	assets := []ReleaseAsset{
		{Name: "Jync-v0.2.0-macos-arm64.dmg", BrowserDownloadURL: "https://example/dmg"},
		{Name: "jync-omarchy-v0.2.0-linux-amd64.tar.gz", BrowserDownloadURL: "https://example/amd64"},
		{Name: "jync-omarchy-v0.2.0-linux-arm64.tar.gz", BrowserDownloadURL: "https://example/arm64"},
		{Name: "jync-companion-v0.2.0-arm64-v8a.apk", BrowserDownloadURL: "https://example/arm64-apk"},
		{Name: "jync-companion-v0.2.0-armeabi-v7a.apk", BrowserDownloadURL: "https://example/v7a-apk"},
		{Name: "jync-companion-v0.2.0-universal.apk", BrowserDownloadURL: "https://example/univ-apk"},
	}

	if a := SelectDesktopAsset(assets, "darwin", "arm64"); a == nil || a.Name != "Jync-v0.2.0-macos-arm64.dmg" {
		t.Fatalf("unexpected darwin asset: %+v", a)
	}
	if a := SelectDesktopAsset(assets, "linux", "arm64"); a == nil || a.Name != "jync-omarchy-v0.2.0-linux-arm64.tar.gz" {
		t.Fatalf("unexpected linux arm64 asset: %+v", a)
	}
	if a := SelectDesktopAsset(assets, "linux", "amd64"); a == nil || a.Name != "jync-omarchy-v0.2.0-linux-amd64.tar.gz" {
		t.Fatalf("unexpected linux amd64 asset: %+v", a)
	}
	if a := SelectAndroidAsset(assets, "arm64-v8a"); a == nil || a.Name != "jync-companion-v0.2.0-arm64-v8a.apk" {
		t.Fatalf("unexpected arm64-v8a apk: %+v", a)
	}
	if a := SelectAndroidAsset(assets, "riscv64"); a == nil || a.Name != "jync-companion-v0.2.0-universal.apk" {
		t.Fatalf("expected universal fallback apk, got: %+v", a)
	}
}

func TestExtractTagFromRedirectLocation(t *testing.T) {
	got := ExtractTagFromRedirectLocation("https://github.com/ayyshim/jync/releases/tag/v0.1.4")
	if got != "v0.1.4" {
		t.Fatalf("got %q, want v0.1.4", got)
	}
	rel := BuildDeterministicRelease("ayyshim/jync", got)
	if a := SelectDesktopAsset(rel.Assets, "linux", "arm64"); a == nil || a.Name != "jync-omarchy-v0.1.4-linux-arm64.tar.gz" {
		t.Fatalf("unexpected deterministic linux arm64 asset: %+v", a)
	}
	if a := SelectAndroidAsset(rel.Assets, "arm64-v8a"); a == nil || a.Name != "jync-companion-v0.1.4-arm64-v8a.apk" {
		t.Fatalf("unexpected deterministic android asset: %+v", a)
	}
}
