package updater

import (
	"archive/tar"
	"compress/gzip"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"

	"dev.jync/server/internal/adb"
)

const DefaultRepo = "ayyshim/jync"

type ReleaseAsset struct {
	Name               string `json:"name"`
	BrowserDownloadURL string `json:"browser_download_url"`
	Size               int64  `json:"size"`
}

type githubRelease struct {
	TagName     string         `json:"tag_name"`
	Name        string         `json:"name"`
	HTMLURL     string         `json:"html_url"`
	PublishedAt string         `json:"published_at"`
	Assets      []ReleaseAsset `json:"assets"`
}

type Status struct {
	Repo             string `json:"repo"`
	CurrentVersion   string `json:"currentVersion"`
	LatestVersion    string `json:"latestVersion,omitempty"`
	UpdateAvailable  bool   `json:"updateAvailable"`
	ReleaseURL       string `json:"releaseUrl,omitempty"`
	PublishedAt      string `json:"publishedAt,omitempty"`
	DesktopAssetName string `json:"desktopAssetName,omitempty"`
	AndroidAssetName string `json:"androidAssetName,omitempty"`
	AndroidABI       string `json:"androidAbi,omitempty"`
	AndroidConnected bool   `json:"androidConnected"`
	InProgress       bool   `json:"inProgress"`
	Stage            string `json:"stage"` // idle | checking | updating | done | error
	Message          string `json:"message,omitempty"`
	Error            string `json:"error,omitempty"`
}

// Manager checks GitHub Releases and performs 1-click updates for both the desktop host
// (macOS Jync.app .dmg or Omarchy Linux tarball) and the connected Android Companion split APK.
type Manager struct {
	mu              sync.RWMutex
	repo            string
	currentVersion  string
	adb             *adb.Manager
	activeSerialFn  func() string
	status          Status
	desktopAssetURL string
	androidAssetURL string
	httpClient      *http.Client
}

func NewManager(currentVersion string, adbMgr *adb.Manager, activeSerialFn func() string) *Manager {
	repo := strings.TrimSpace(os.Getenv("JYNC_UPDATE_REPO"))
	if repo == "" {
		repo = DefaultRepo
	}
	if currentVersion == "" {
		currentVersion = "dev"
	}
	return &Manager{
		repo:           repo,
		currentVersion: currentVersion,
		adb:            adbMgr,
		activeSerialFn: activeSerialFn,
		status: Status{
			Repo:           repo,
			CurrentVersion: currentVersion,
			Stage:          "idle",
			Message:        "Ready to check for updates",
		},
		httpClient: &http.Client{Timeout: 60 * time.Second},
	}
}

func (m *Manager) Status() Status {
	m.mu.RLock()
	st := m.status
	m.mu.RUnlock()
	if m.activeSerialFn != nil {
		st.AndroidConnected = m.activeSerialFn() != ""
	}
	return st
}

// Check queries GitHub's latest release API and resolves matching desktop + split Android APK assets.
func (m *Manager) Check(ctx context.Context) (Status, error) {
	m.mu.Lock()
	if m.status.InProgress {
		st := m.status
		m.mu.Unlock()
		return st, nil
	}
	m.status.Stage = "checking"
	m.status.Error = ""
	m.status.Message = "Checking GitHub Releases…"
	m.mu.Unlock()

	url := fmt.Sprintf("https://github.com/%s/releases/latest", m.repo)
	rel, err := m.fetchLatestReleaseRedirect(ctx, url)
	if err != nil {
		// Fallback to GitHub REST API only if redirect resolution fails
		rel, err = m.fetchLatestReleaseAPI(ctx)
		if err != nil {
			return m.failCheck(err)
		}
	}

	serial := ""
	if m.activeSerialFn != nil {
		serial = m.activeSerialFn()
	}
	abi := ""
	if serial != "" {
		abi = m.detectAndroidABI(ctx, serial)
	}

	deskAsset := SelectDesktopAsset(rel.Assets, runtime.GOOS, runtime.GOARCH)
	andAsset := SelectAndroidAsset(rel.Assets, abi)
	avail := IsNewerVersion(m.currentVersion, rel.TagName)

	m.mu.Lock()
	m.status.LatestVersion = rel.TagName
	m.status.UpdateAvailable = avail
	m.status.ReleaseURL = rel.HTMLURL
	m.status.PublishedAt = rel.PublishedAt
	m.status.AndroidConnected = serial != ""
	m.status.AndroidABI = abi
	m.status.Stage = "idle"
	m.status.Error = ""
	if deskAsset != nil {
		m.status.DesktopAssetName = deskAsset.Name
		m.desktopAssetURL = deskAsset.BrowserDownloadURL
	} else {
		m.status.DesktopAssetName = ""
		m.desktopAssetURL = ""
	}
	if andAsset != nil {
		m.status.AndroidAssetName = andAsset.Name
		m.androidAssetURL = andAsset.BrowserDownloadURL
	} else {
		m.status.AndroidAssetName = ""
		m.androidAssetURL = ""
	}
	if avail {
		m.status.Message = fmt.Sprintf("Update available: %s (current: %s)", rel.TagName, m.currentVersion)
	} else {
		m.status.Message = fmt.Sprintf("Up to date (%s)", rel.TagName)
	}
	st := m.status
	m.mu.Unlock()
	return st, nil
}

// Apply downloads and installs updates for "both", "desktop", or "companion" in the background.
func (m *Manager) Apply(target string) (Status, error) {
	if target == "" {
		target = "both"
	}
	if target != "both" && target != "desktop" && target != "companion" {
		return m.Status(), fmt.Errorf("invalid target %q (expected both, desktop, or companion)", target)
	}

	m.mu.Lock()
	if m.status.InProgress {
		st := m.status
		m.mu.Unlock()
		return st, nil
	}
	m.status.InProgress = true
	m.status.Stage = "updating"
	m.status.Error = ""
	m.status.Message = "Preparing update…"
	m.mu.Unlock()

	go m.runApply(target)
	return m.Status(), nil
}

func (m *Manager) runApply(target string) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()

	// Always refresh release metadata before downloading
	m.mu.Lock()
	m.status.InProgress = false
	m.mu.Unlock()
	if _, err := m.Check(ctx); err != nil {
		m.finishError(err)
		return
	}

	m.mu.Lock()
	m.status.InProgress = true
	m.status.Stage = "updating"
	deskURL := m.desktopAssetURL
	deskName := m.status.DesktopAssetName
	andURL := m.androidAssetURL
	andName := m.status.AndroidAssetName
	latestTag := m.status.LatestVersion
	m.mu.Unlock()

	workDir, err := os.MkdirTemp("", "jync-update-*")
	if err != nil {
		m.finishError(err)
		return
	}

	var notes []string

	// 1. Update Android Companion first (before restarting desktop host!)
	if target == "both" || target == "companion" {
		serial := ""
		if m.activeSerialFn != nil {
			serial = m.activeSerialFn()
		}
		if serial == "" {
			if target == "companion" {
				m.finishError(fmt.Errorf("no Android device connected via ADB"))
				return
			}
			notes = append(notes, "Companion skipped (no ADB device connected)")
		} else if andURL == "" {
			if target == "companion" {
				m.finishError(fmt.Errorf("no Android APK asset found in release %s", latestTag))
				return
			}
			notes = append(notes, "Companion APK missing in release")
		} else {
			m.setProgress(fmt.Sprintf("Downloading %s…", andName))
			apkPath := filepath.Join(workDir, andName)
			if err := m.downloadFile(ctx, andURL, apkPath); err != nil {
				m.finishError(fmt.Errorf("companion download failed: %w", err))
				return
			}
			m.setProgress(fmt.Sprintf("Installing %s on Android (%s)…", andName, serial))
			if err := m.installAndroidAPK(ctx, serial, apkPath); err != nil {
				m.finishError(fmt.Errorf("companion install failed: %w", err))
				return
			}
			notes = append(notes, fmt.Sprintf("Companion updated (%s)", andName))
		}
	}

	// 2. Update Desktop Host (macOS Jync.app or Omarchy Linux jyncd)
	if target == "both" || target == "desktop" {
		if deskURL == "" {
			m.finishError(fmt.Errorf("no desktop release asset found for %s/%s in %s", runtime.GOOS, runtime.GOARCH, latestTag))
			return
		}
		m.setProgress(fmt.Sprintf("Downloading %s…", deskName))
		pkgPath := filepath.Join(workDir, deskName)
		if err := m.downloadFile(ctx, deskURL, pkgPath); err != nil {
			m.finishError(fmt.Errorf("desktop download failed: %w", err))
			return
		}

		if runtime.GOOS == "darwin" {
			m.setProgress("Installing macOS Jync.app update & relaunching…")
			if err := m.applyMacOSDMG(ctx, pkgPath, workDir); err != nil {
				m.finishError(err)
				return
			}
			notes = append(notes, fmt.Sprintf("macOS Jync.app updated to %s (relaunching…)", latestTag))
		} else if runtime.GOOS == "linux" {
			m.setProgress("Installing Omarchy Linux jyncd update & restarting service…")
			if err := m.applyLinuxTarball(pkgPath, workDir); err != nil {
				m.finishError(err)
				return
			}
			notes = append(notes, fmt.Sprintf("Omarchy jyncd updated to %s (restarting…)", latestTag))
		}
	}

	m.mu.Lock()
	m.status.InProgress = false
	m.status.Stage = "done"
	m.status.Error = ""
	if len(notes) > 0 {
		m.status.Message = strings.Join(notes, " · ")
	} else {
		m.status.Message = fmt.Sprintf("Updated to %s", latestTag)
	}
	m.mu.Unlock()
}

func (m *Manager) applyMacOSDMG(ctx context.Context, dmgPath, workDir string) error {
	targetApp := detectMacAppBundlePath()
	if targetApp == "" {
		return fmt.Errorf("could not locate running Jync.app bundle")
	}

	mntDir := filepath.Join(workDir, "mnt")
	_ = os.MkdirAll(mntDir, 0o755)
	if out, err := exec.CommandContext(ctx, "hdiutil", "attach", "-nobrowse", "-readonly", "-mountpoint", mntDir, dmgPath).CombinedOutput(); err != nil {
		return fmt.Errorf("failed to mount DMG: %v (%s)", err, strings.TrimSpace(string(out)))
	}

	stagedApp := filepath.Join(workDir, "Jync.app")
	srcApp := filepath.Join(mntDir, "Jync.app")
	if out, err := exec.CommandContext(ctx, "ditto", srcApp, stagedApp).CombinedOutput(); err != nil {
		_ = exec.Command("hdiutil", "detach", mntDir, "-force").Run()
		return fmt.Errorf("failed to copy Jync.app from DMG: %v (%s)", err, strings.TrimSpace(string(out)))
	}
	_ = exec.Command("hdiutil", "detach", mntDir, "-force").Run()

	// Strip any quarantine attributes so self-updated Jync.app opens cleanly without Gatekeeper prompts.
	_ = exec.CommandContext(ctx, "xattr", "-cr", stagedApp).Run()

	// Preserve user's local persistent code signing identity ("Jync Local Dev") if installed
	// so macOS Accessibility & Screen Recording permissions survive self-updates!
	signCmd := `if security find-identity -v -p codesigning 2>/dev/null | grep -Fq '"Jync Local Dev"'; then
  codesign --force --deep --sign "Jync Local Dev" --requirements '=designated => identifier "dev.jync.macos.app" and certificate leaf[subject.CN] = "Jync Local Dev"' "$1"
fi`
	_ = exec.CommandContext(ctx, "sh", "-c", signCmd, "--", stagedApp).Run()

	// Detached swap & relaunch script so this HTTP request finishes before Jync.app restarts
	swapScript := fmt.Sprintf(`sleep 1
pkill -x JyncApp 2>/dev/null || true
sleep 0.5
rm -rf %q
mv %q %q
open %q
rm -rf %q
`, targetApp, stagedApp, targetApp, targetApp, workDir)

	cmd := exec.Command("sh", "-c", swapScript)
	return cmd.Start()
}

func (m *Manager) applyLinuxTarball(tarGzPath, workDir string) error {
	extractDir := filepath.Join(workDir, "extracted")
	if err := extractTarGz(tarGzPath, extractDir); err != nil {
		return fmt.Errorf("extract failed: %w", err)
	}

	var newBin, newWaybar string
	_ = filepath.Walk(extractDir, func(path string, info os.FileInfo, err error) error {
		if err != nil || info.IsDir() {
			return nil
		}
		switch filepath.Base(path) {
		case "jyncd":
			newBin = path
		case "jync-waybar.sh":
			newWaybar = path
		}
		return nil
	})
	if newBin == "" {
		return fmt.Errorf("jyncd binary not found inside release archive")
	}

	exePath, err := os.Executable()
	if err != nil || exePath == "" {
		exePath = "/usr/local/bin/jyncd"
	}
	exePath, _ = filepath.EvalSymlinks(exePath)

	// Try direct atomic replace first (works when installed in user-writable path),
	// otherwise use pkexec (native Omarchy/Wayland polkit auth prompt) or sudo -n.
	if err := atomicCopyExecutable(newBin, exePath); err != nil {
		helper := fmt.Sprintf("install -Dm755 %q %q", newBin, exePath)
		if newWaybar != "" {
			helper += fmt.Sprintf(" && install -Dm755 %q /usr/local/bin/jync-waybar", newWaybar)
		}
		var cmd *exec.Cmd
		if p, lookErr := exec.LookPath("pkexec"); lookErr == nil {
			cmd = exec.Command(p, "sh", "-c", helper)
		} else {
			cmd = exec.Command("sudo", "-n", "sh", "-c", helper)
		}
		if out, runErr := cmd.CombinedOutput(); runErr != nil {
			return fmt.Errorf("could not replace %s: %v (%s)", exePath, runErr, strings.TrimSpace(string(out)))
		}
	}

	// Detached restart of systemd user service so the HTTP status response completes cleanly
	restartCmd := exec.Command("sh", "-c", "sleep 1; systemctl --user restart jyncd.service 2>/dev/null || true")
	_ = restartCmd.Start()
	return nil
}

func (m *Manager) detectAndroidABI(ctx context.Context, serial string) string {
	ok, adbBin := m.adb.IsInstalled()
	if !ok || adbBin == "" {
		return ""
	}
	out, err := exec.CommandContext(ctx, adbBin, "-s", serial, "shell", "getprop", "ro.product.cpu.abi").CombinedOutput()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}

func (m *Manager) installAndroidAPK(ctx context.Context, serial, apkPath string) error {
	ok, adbBin := m.adb.IsInstalled()
	if !ok || adbBin == "" {
		return fmt.Errorf("adb not installed")
	}
	out, err := exec.CommandContext(ctx, adbBin, "-s", serial, "install", "-r", apkPath).CombinedOutput()
	if err != nil {
		msg := strings.TrimSpace(string(out))
		if strings.Contains(msg, "INSTALL_FAILED_UPDATE_INCOMPATIBLE") {
			return fmt.Errorf("signature mismatch with currently installed debug APK — uninstall Jync on Android once and retry")
		}
		return fmt.Errorf("adb install failed: %v (%s)", err, msg)
	}
	_ = exec.CommandContext(ctx, adbBin, "-s", serial, "shell", "am", "start", "-n", "dev.jync.companion/.ui.MainActivity").Run()
	return nil
}

func (m *Manager) downloadFile(ctx context.Context, url, dstPath string) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", "Jync-Updater/"+m.currentVersion)
	resp, err := m.httpClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("download failed with HTTP %d", resp.StatusCode)
	}
	f, err := os.Create(dstPath)
	if err != nil {
		return err
	}
	defer f.Close()
	_, err = io.Copy(f, resp.Body)
	return err
}

func (m *Manager) setProgress(msg string) {
	m.mu.Lock()
	m.status.Message = msg
	m.mu.Unlock()
}

func (m *Manager) failCheck(err error) (Status, error) {
	m.mu.Lock()
	m.status.Stage = "error"
	m.status.Error = err.Error()
	m.status.Message = err.Error()
	st := m.status
	m.mu.Unlock()
	return st, err
}

func (m *Manager) finishError(err error) {
	m.mu.Lock()
	m.status.InProgress = false
	m.status.Stage = "error"
	m.status.Error = err.Error()
	m.status.Message = err.Error()
	m.mu.Unlock()
}

// fetchLatestReleaseRedirect resolves the latest release tag via github.com's 302 redirect
// (`github.com/<repo>/releases/latest` -> `.../releases/tag/vX.Y.Z`), avoiding api.github.com's
// 60 req/hr unauthenticated IP rate limit completely.
func (m *Manager) fetchLatestReleaseRedirect(ctx context.Context, latestURL string) (githubRelease, error) {
	noRedirectClient := &http.Client{
		Timeout: 15 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodHead, latestURL, nil)
	if err != nil {
		return githubRelease{}, err
	}
	req.Header.Set("User-Agent", "Jync-Updater/"+m.currentVersion)

	resp, err := noRedirectClient.Do(req)
	if err != nil {
		return githubRelease{}, fmt.Errorf("failed to reach GitHub: %w", err)
	}
	_ = resp.Body.Close()

	loc := resp.Header.Get("Location")
	tag := ExtractTagFromRedirectLocation(loc)
	if tag == "" {
		return githubRelease{}, fmt.Errorf("no published release found at %s (HTTP %d)", latestURL, resp.StatusCode)
	}

	return BuildDeterministicRelease(m.repo, tag), nil
}

func (m *Manager) fetchLatestReleaseAPI(ctx context.Context) (githubRelease, error) {
	url := fmt.Sprintf("https://api.github.com/repos/%s/releases/latest", m.repo)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return githubRelease{}, err
	}
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("User-Agent", "Jync-Updater/"+m.currentVersion)
	if tok := strings.TrimSpace(os.Getenv("GITHUB_TOKEN")); tok != "" {
		req.Header.Set("Authorization", "Bearer "+tok)
	}

	resp, err := m.httpClient.Do(req)
	if err != nil {
		return githubRelease{}, fmt.Errorf("failed to reach GitHub: %w", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		return githubRelease{}, fmt.Errorf("GitHub API returned %d: %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}

	var rel githubRelease
	if err := json.NewDecoder(resp.Body).Decode(&rel); err != nil {
		return githubRelease{}, fmt.Errorf("invalid release JSON: %w", err)
	}
	return rel, nil
}

// ExtractTagFromRedirectLocation parses `.../releases/tag/v0.1.4` -> `v0.1.4`.
func ExtractTagFromRedirectLocation(loc string) string {
	const marker = "/releases/tag/"
	idx := strings.Index(loc, marker)
	if idx < 0 {
		return ""
	}
	tag := strings.TrimSpace(loc[idx+len(marker):])
	if q := strings.IndexAny(tag, "?#"); q >= 0 {
		tag = tag[:q]
	}
	return strings.TrimSuffix(tag, "/")
}

// BuildDeterministicRelease synthesizes the exact asset URLs produced by .github/workflows/release.yml.
func BuildDeterministicRelease(repo, tag string) githubRelease {
	base := fmt.Sprintf("https://github.com/%s/releases/download/%s", repo, tag)
	names := []string{
		fmt.Sprintf("Jync-%s-macos-arm64.dmg", tag),
		fmt.Sprintf("Jync-%s-macos-x86_64.dmg", tag),
		fmt.Sprintf("jync-omarchy-%s-linux-amd64.tar.gz", tag),
		fmt.Sprintf("jync-omarchy-%s-linux-arm64.tar.gz", tag),
		fmt.Sprintf("jync-companion-%s-arm64-v8a.apk", tag),
		fmt.Sprintf("jync-companion-%s-armeabi-v7a.apk", tag),
		fmt.Sprintf("jync-companion-%s-x86_64.apk", tag),
		fmt.Sprintf("jync-companion-%s-universal.apk", tag),
	}
	assets := make([]ReleaseAsset, 0, len(names))
	for _, n := range names {
		assets = append(assets, ReleaseAsset{
			Name:               n,
			BrowserDownloadURL: base + "/" + n,
		})
	}
	return githubRelease{
		TagName: tag,
		Name:    "Jync " + tag,
		HTMLURL: fmt.Sprintf("https://github.com/%s/releases/tag/%s", repo, tag),
		Assets:  assets,
	}
}

// SelectDesktopAsset matches the right macOS .dmg or Omarchy Linux .tar.gz asset from a GitHub Release.
func SelectDesktopAsset(assets []ReleaseAsset, goos, goarch string) *ReleaseAsset {
	for i := range assets {
		name := strings.ToLower(assets[i].Name)
		if goos == "darwin" {
			if strings.HasSuffix(name, ".dmg") && (strings.Contains(name, goarch) || (goarch == "arm64" && strings.Contains(name, "arm64"))) {
				return &assets[i]
			}
		} else if goos == "linux" {
			if strings.HasSuffix(name, ".tar.gz") && strings.Contains(name, "omarchy") && strings.Contains(name, "linux-"+goarch) {
				return &assets[i]
			}
		}
	}
	// Fallback: any .dmg on macOS
	if goos == "darwin" {
		for i := range assets {
			if strings.HasSuffix(strings.ToLower(assets[i].Name), ".dmg") {
				return &assets[i]
			}
		}
	}
	return nil
}

// SelectAndroidAsset prefers the exact split ABI APK (e.g. arm64-v8a), falling back to universal.apk.
func SelectAndroidAsset(assets []ReleaseAsset, abi string) *ReleaseAsset {
	abiLower := strings.ToLower(strings.TrimSpace(abi))
	if abiLower != "" {
		for i := range assets {
			name := strings.ToLower(assets[i].Name)
			if strings.HasSuffix(name, ".apk") && strings.Contains(name, abiLower) {
				return &assets[i]
			}
		}
	}
	for i := range assets {
		name := strings.ToLower(assets[i].Name)
		if strings.HasSuffix(name, ".apk") && strings.Contains(name, "universal") {
			return &assets[i]
		}
	}
	for i := range assets {
		if strings.HasSuffix(strings.ToLower(assets[i].Name), ".apk") {
			return &assets[i]
		}
	}
	return nil
}

// IsNewerVersion returns true if latest semver tag (e.g. "v0.2.0") is newer than current ("v0.1.0" or "dev").
func IsNewerVersion(current, latest string) bool {
	if latest == "" {
		return false
	}
	c := parseSemver(current)
	l := parseSemver(latest)
	if !l.valid {
		return false
	}
	if !c.valid {
		// Dev builds always allow updating to the latest tagged release
		return true
	}
	if l.major != c.major {
		return l.major > c.major
	}
	if l.minor != c.minor {
		return l.minor > c.minor
	}
	return l.patch > c.patch
}

type semver struct {
	major, minor, patch int
	valid               bool
}

func parseSemver(s string) semver {
	s = strings.TrimSpace(strings.TrimPrefix(s, "v"))
	if idx := strings.IndexAny(s, "-+"); idx >= 0 {
		s = s[:idx]
	}
	parts := strings.Split(s, ".")
	if len(parts) < 2 || len(parts) > 3 {
		return semver{}
	}
	maj, err1 := strconv.Atoi(parts[0])
	min, err2 := strconv.Atoi(parts[1])
	pat := 0
	var err3 error
	if len(parts) == 3 {
		pat, err3 = strconv.Atoi(parts[2])
	}
	if err1 != nil || err2 != nil || err3 != nil {
		return semver{}
	}
	return semver{major: maj, minor: min, patch: pat, valid: true}
}

func detectMacAppBundlePath() string {
	exe, err := os.Executable()
	if err == nil {
		exe, _ = filepath.EvalSymlinks(exe)
		dir := exe
		for i := 0; i < 5; i++ {
			dir = filepath.Dir(dir)
			if strings.HasSuffix(dir, ".app") {
				return dir
			}
		}
	}
	if st, err := os.Stat("/Applications/Jync.app"); err == nil && st.IsDir() {
		return "/Applications/Jync.app"
	}
	return ""
}

func atomicCopyExecutable(src, dst string) error {
	dir := filepath.Dir(dst)
	tmp, err := os.CreateTemp(dir, ".jyncd-new-*")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	in, err := os.Open(src)
	if err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpPath)
		return err
	}
	_, copyErr := io.Copy(tmp, in)
	_ = in.Close()
	_ = tmp.Close()
	if copyErr != nil {
		_ = os.Remove(tmpPath)
		return copyErr
	}
	if err := os.Chmod(tmpPath, 0o755); err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	if err := os.Rename(tmpPath, dst); err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	return nil
}

func extractTarGz(src, dstDir string) error {
	f, err := os.Open(src)
	if err != nil {
		return err
	}
	defer f.Close()
	gz, err := gzip.NewReader(f)
	if err != nil {
		return err
	}
	defer gz.Close()

	tr := tar.NewReader(gz)
	cleanRoot := filepath.Clean(dstDir) + string(os.PathSeparator)
	for {
		hdr, err := tr.Next()
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		target := filepath.Join(dstDir, filepath.Clean(hdr.Name))
		if !strings.HasPrefix(target, cleanRoot) && filepath.Clean(target) != filepath.Clean(dstDir) {
			continue
		}
		switch hdr.Typeflag {
		case tar.TypeDir:
			_ = os.MkdirAll(target, 0o755)
		case tar.TypeReg:
			_ = os.MkdirAll(filepath.Dir(target), 0o755)
			out, err := os.OpenFile(target, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, os.FileMode(hdr.Mode)&0o777)
			if err != nil {
				return err
			}
			_, copyErr := io.Copy(out, tr)
			_ = out.Close()
			if copyErr != nil {
				return copyErr
			}
		}
	}
}
