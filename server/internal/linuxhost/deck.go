package linuxhost

import (
	"bufio"
	"encoding/base64"
	"encoding/json"
	"hash/fnv"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"dev.jync/server/internal/protocol"
)

type DeckWindowItem struct {
	WindowID       uint32 `json:"windowId"`
	PID            int32  `json:"pid"`
	Title          string `json:"title"`
	IsFocused      bool   `json:"isFocused"`
	IsMinimized    bool   `json:"isMinimized"`
	IsFullscreen   bool   `json:"isFullscreen"`
	DisplayIndex   *int   `json:"displayIndex,omitempty"`
	IsOnOtherSpace bool   `json:"isOnOtherSpace"`
}

type DeckAppItem struct {
	BundleID       string           `json:"bundleId"`
	Name           string           `json:"name"`
	IsRunning      bool             `json:"isRunning"`
	IsMinimized    bool             `json:"isMinimized"`
	IsFullscreen   bool             `json:"isFullscreen"`
	IsFrontmost    bool             `json:"isFrontmost"`
	DisplayIndex   *int             `json:"displayIndex,omitempty"`
	DisplayCount   *int             `json:"displayCount,omitempty"`
	IsOnOtherSpace *bool            `json:"isOnOtherSpace,omitempty"`
	Windows        []DeckWindowItem `json:"windows,omitempty"`
	IconPngBase64  string           `json:"iconPngBase64,omitempty"`
}

type DeckStateMessage struct {
	Apps []DeckAppItem `json:"apps"`
}

type DeckActionRequest struct {
	BundleID    string  `json:"bundleId"`
	Action      string  `json:"action"`
	WindowID    *uint32 `json:"windowId,omitempty"`
	PID         *int32  `json:"pid,omitempty"`
	WindowTitle string  `json:"windowTitle,omitempty"`
}

type DesktopApp struct {
	ID       string `json:"id"` // desktop basename without .desktop (used as bundleId)
	Name     string `json:"name"`
	Exec     string `json:"exec"`
	IconName string `json:"iconName,omitempty"`
	WMClass  string `json:"wmClass,omitempty"`
}

// DeckManager bridges Hyprland windows & Linux .desktop applications to the Jync Deck wire protocol.
type DeckManager struct {
	mu           sync.RWMutex
	hypr         *HyprlandClient
	send         func(protocol.WireFrame)
	pinnedIDs    []string
	desktopApps  map[string]DesktopApp
	iconCache    map[string]string
	addrByWinID  map[uint32]string
	lastState    DeckStateMessage
	configPath   string
}

func NewDeckManager(hypr *HyprlandClient, send func(protocol.WireFrame)) *DeckManager {
	home, _ := os.UserHomeDir()
	cfgPath := filepath.Join(home, ".config", "jync", "deck.json")
	dm := &DeckManager{
		hypr:        hypr,
		send:        send,
		desktopApps: make(map[string]DesktopApp),
		iconCache:   make(map[string]string),
		addrByWinID: make(map[uint32]string),
		configPath:  cfgPath,
	}
	dm.scanDesktopApps()
	dm.loadPinned()
	return dm
}

func (d *DeckManager) InstalledApps() []DesktopApp {
	d.mu.RLock()
	defer d.mu.RUnlock()
	out := make([]DesktopApp, 0, len(d.desktopApps))
	for _, app := range d.desktopApps {
		out = append(out, app)
	}
	sort.Slice(out, func(i, j int) bool { return strings.ToLower(out[i].Name) < strings.ToLower(out[j].Name) })
	return out
}

func (d *DeckManager) PinnedIDs() []string {
	d.mu.RLock()
	defer d.mu.RUnlock()
	out := make([]string, len(d.pinnedIDs))
	copy(out, d.pinnedIDs)
	return out
}

func (d *DeckManager) SetPinnedIDs(ids []string) {
	seen := make(map[string]bool)
	cleaned := make([]string, 0, len(ids))
	for _, id := range ids {
		id = strings.TrimSpace(id)
		if id == "" || seen[id] {
			continue
		}
		seen[id] = true
		cleaned = append(cleaned, id)
	}
	d.mu.Lock()
	d.pinnedIDs = cleaned
	d.mu.Unlock()
	d.savePinned()
	d.SyncNow()
}

func (d *DeckManager) State() DeckStateMessage {
	d.mu.RLock()
	defer d.mu.RUnlock()
	return d.lastState
}

func (d *DeckManager) SyncNow() {
	monitors, _ := d.hypr.Monitors()
	clients, _ := d.hypr.Clients()
	activeWin, _ := d.hypr.ActiveWindow()

	monIndexByID := make(map[int]int)
	activeWSByMon := make(map[int]int)
	for i, m := range monitors {
		monIndexByID[m.ID] = i + 1
		activeWSByMon[m.ID] = m.ActiveWS.ID
	}
	dispCount := len(monitors)

	d.mu.Lock()
	pinned := append([]string(nil), d.pinnedIDs...)
	appsMap := d.desktopApps
	addrMap := make(map[uint32]string)
	d.mu.Unlock()

	// Group running Hyprland clients by normalized app key (matching .desktop ID or WM class)
	type grouped struct {
		key     string
		name    string
		clients []HyprClient
	}
	groups := make(map[string]*grouped)
	order := make([]string, 0, len(pinned)+8)
	orderSeen := make(map[string]bool)

	addOrder := func(k string) {
		if !orderSeen[k] {
			orderSeen[k] = true
			order = append(order, k)
		}
	}

	for _, id := range pinned {
		addOrder(id)
	}

	for _, c := range clients {
		if !c.Mapped && c.Workspace.Name != "special:minimized" {
			continue
		}
		className := c.Class
		if className == "" {
			className = c.InitialClass
		}
		if className == "" {
			continue
		}
		key := d.matchDesktopID(className, appsMap)
		g, ok := groups[key]
		if !ok {
			name := className
			if app, ok := appsMap[key]; ok && app.Name != "" {
				name = app.Name
			}
			g = &grouped{key: key, name: name}
			groups[key] = g
		}
		g.clients = append(g.clients, c)
		// If user hasn't pinned anything yet, show running apps automatically (zero-config!)
		if len(pinned) == 0 {
			addOrder(key)
		}
	}

	items := make([]DeckAppItem, 0, len(order))
	activeAddr := ""
	if activeWin != nil {
		activeAddr = activeWin.Address
	}

	for _, key := range order {
		g := groups[key]
		appMeta, hasMeta := appsMap[key]
		name := key
		if hasMeta && appMeta.Name != "" {
			name = appMeta.Name
		} else if g != nil && g.name != "" {
			name = g.name
		}

		item := DeckAppItem{
			BundleID:      key,
			Name:          name,
			IsRunning:     g != nil && len(g.clients) > 0,
			IconPngBase64: d.resolveIconBase64(key, appMeta.IconName),
		}
		if dispCount > 0 {
			dc := dispCount
			item.DisplayCount = &dc
		}

		if g != nil && len(g.clients) > 0 {
			sort.Slice(g.clients, func(i, j int) bool {
				return g.clients[i].FocusHistoryID < g.clients[j].FocusHistoryID
			})
			wins := make([]DeckWindowItem, 0, len(g.clients))
			allMin := true
			anyFull := false
			for _, c := range g.clients {
				wid := hashWindowAddress(c.Address)
				addrMap[wid] = c.Address
				focused := (activeAddr != "" && c.Address == activeAddr)
				isMin := c.Hidden || strings.HasPrefix(c.Workspace.Name, "special:")
				if !isMin {
					allMin = false
				}
				isFull := c.Fullscreen > 0 || c.FullscreenClient > 0
				if isFull {
					anyFull = true
				}
				var dIdx *int
				if idx, ok := monIndexByID[c.Monitor]; ok {
					v := idx
					dIdx = &v
				}
				otherSpace := activeWSByMon[c.Monitor] != 0 && c.Workspace.ID != activeWSByMon[c.Monitor]
				if focused {
					item.IsFrontmost = true
					item.DisplayIndex = dIdx
					osVal := otherSpace
					item.IsOnOtherSpace = &osVal
				}
				if item.DisplayIndex == nil && dIdx != nil {
					item.DisplayIndex = dIdx
				}
				wins = append(wins, DeckWindowItem{
					WindowID:       wid,
					PID:            c.PID,
					Title:          c.Title,
					IsFocused:      focused,
					IsMinimized:    isMin,
					IsFullscreen:   isFull,
					DisplayIndex:   dIdx,
					IsOnOtherSpace: otherSpace,
				})
			}
			item.Windows = wins
			item.IsMinimized = allMin
			item.IsFullscreen = anyFull
		}
		items = append(items, item)
	}

	state := DeckStateMessage{Apps: items}
	d.mu.Lock()
	d.addrByWinID = addrMap
	d.lastState = state
	d.mu.Unlock()

	if f, err := protocol.NewJSONFrame(protocol.ChanControl, protocol.CtrlDeckState, 0, state); err == nil && d.send != nil {
		d.send(f)
	}
}

func (d *DeckManager) HandleAction(frame protocol.WireFrame) {
	var req DeckActionRequest
	if err := json.Unmarshal(frame.Payload, &req); err != nil {
		return
	}
	d.ExecuteAction(req)
}

func (d *DeckManager) ExecuteAction(req DeckActionRequest) {
	addr := ""
	if req.WindowID != nil {
		d.mu.RLock()
		addr = d.addrByWinID[*req.WindowID]
		d.mu.RUnlock()
	}

	if addr == "" {
		// Look up the most recently focused window belonging to req.BundleID
		d.mu.RLock()
		for _, app := range d.lastState.Apps {
			if app.BundleID == req.BundleID && len(app.Windows) > 0 {
				if a, ok := d.addrByWinID[app.Windows[0].WindowID]; ok {
					addr = a
				}
				break
			}
		}
		d.mu.RUnlock()
	}

	switch req.Action {
	case "launch":
		d.launchDesktopApp(req.BundleID)
	case "smartTap", "focus":
		if addr == "" {
			d.launchDesktopApp(req.BundleID)
		} else {
			d.restoreAndFocusWindow(addr)
		}
	case "minimize":
		if addr != "" {
			if c := d.findClientByAddress(addr); c != nil && (c.Hidden || strings.HasPrefix(c.Workspace.Name, "special:")) {
				d.restoreAndFocusWindow(addr)
			} else {
				_ = d.hypr.Dispatch("movetoworkspacesilent", "special:minimized,address:"+addr)
			}
		}
	case "maximize", "toggleFullscreen":
		if addr != "" {
			d.restoreAndFocusWindow(addr)
			time.Sleep(35 * time.Millisecond)
			_ = d.hypr.Dispatch("fullscreen", "0")
		}
	case "moveToLeftDisplay":
		if addr != "" {
			d.moveWindowDirection(addr, -1)
		}
	case "moveToRightDisplay", "moveToNextDisplay":
		if addr != "" {
			d.moveWindowDirection(addr, +1)
		}
	case "closeWindow":
		if addr != "" {
			_ = d.hypr.Dispatch("closewindow", "address:"+addr)
		}
	case "quit":
		if req.PID != nil && *req.PID > 0 {
			if p, err := os.FindProcess(int(*req.PID)); err == nil {
				_ = p.Kill()
			}
		} else if addr != "" {
			_ = d.hypr.Dispatch("closewindow", "address:"+addr)
		}
	}

	go func() {
		time.Sleep(80 * time.Millisecond)
		d.SyncNow()
	}()
}

func (d *DeckManager) findClientByAddress(addr string) *HyprClient {
	clients, err := d.hypr.Clients()
	if err != nil {
		return nil
	}
	for i := range clients {
		if clients[i].Address == addr {
			return &clients[i]
		}
	}
	return nil
}

func (d *DeckManager) focusedActiveWorkspaceID() int {
	monitors, err := d.hypr.Monitors()
	if err != nil || len(monitors) == 0 {
		return 1
	}
	for _, m := range monitors {
		if m.Focused && m.ActiveWS.ID > 0 {
			return m.ActiveWS.ID
		}
	}
	if monitors[0].ActiveWS.ID > 0 {
		return monitors[0].ActiveWS.ID
	}
	return 1
}

// restoreAndFocusWindow pulls a window out of special:minimized onto the active workspace and focuses it.
func (d *DeckManager) restoreAndFocusWindow(addr string) {
	if c := d.findClientByAddress(addr); c != nil && (c.Hidden || strings.HasPrefix(c.Workspace.Name, "special:")) {
		wsID := d.focusedActiveWorkspaceID()
		_ = d.hypr.Dispatch("movetoworkspace", strconv.Itoa(wsID)+",address:"+addr)
		time.Sleep(25 * time.Millisecond)
	}
	_ = d.hypr.Dispatch("focuswindow", "address:"+addr)
}

// moveWindowDirection translates Left (-1) / Right (+1) Deck swipes cleanly on Hyprland:
// - Multi-monitor: moves window directly to the adjacent left/right monitor's active workspace.
// - Single-monitor: moves window directly to the previous/next Hyprland workspace (min workspace 1).
func (d *DeckManager) moveWindowDirection(addr string, delta int) {
	monitors, _ := d.hypr.Monitors()
	client := d.findClientByAddress(addr)

	if len(monitors) > 1 && client != nil {
		curIdx := 0
		for i, m := range monitors {
			if m.ID == client.Monitor {
				curIdx = i
				break
			}
		}
		targetIdx := curIdx + delta
		if targetIdx < 0 {
			targetIdx = 0
		} else if targetIdx >= len(monitors) {
			targetIdx = len(monitors) - 1
		}
		if targetIdx != curIdx {
			targetWS := monitors[targetIdx].ActiveWS.ID
			if targetWS > 0 {
				_ = d.hypr.Dispatch("movetoworkspace", strconv.Itoa(targetWS)+",address:"+addr)
				time.Sleep(25 * time.Millisecond)
				_ = d.hypr.Dispatch("focuswindow", "address:"+addr)
				return
			}
		}
	}

	// Single-monitor (or already at edge monitor): shift across Hyprland workspaces cleanly!
	curWS := d.focusedActiveWorkspaceID()
	if client != nil && client.Workspace.ID > 0 {
		curWS = client.Workspace.ID
	}
	targetWS := curWS + delta
	if targetWS < 1 {
		targetWS = 1
	}
	_ = d.hypr.Dispatch("movetoworkspace", strconv.Itoa(targetWS)+",address:"+addr)
	time.Sleep(25 * time.Millisecond)
	_ = d.hypr.Dispatch("focuswindow", "address:"+addr)
}

func (d *DeckManager) launchDesktopApp(id string) {
	d.mu.RLock()
	app, ok := d.desktopApps[id]
	d.mu.RUnlock()

	env := d.hypr.CommandEnv()
	if p, err := exec.LookPath("gtk-launch"); err == nil {
		cmd := exec.Command(p, id+".desktop")
		cmd.Env = env
		if cmd.Start() == nil {
			return
		}
	}
	if ok && app.Exec != "" {
		// Strip standard freedesktop Exec field codes (%u, %U, %f, %F, etc.)
		parts := strings.Fields(app.Exec)
		args := make([]string, 0, len(parts))
		for _, part := range parts {
			if strings.HasPrefix(part, "%") {
				continue
			}
			args = append(args, part)
		}
		if len(args) > 0 {
			cmd := exec.Command(args[0], args[1:]...)
			cmd.Env = env
			_ = cmd.Start()
			return
		}
	}
	cmd := exec.Command(id)
	cmd.Env = env
	_ = cmd.Start()
}

func (d *DeckManager) matchDesktopID(className string, apps map[string]DesktopApp) string {
	lower := strings.ToLower(className)
	if _, ok := apps[lower]; ok {
		return lower
	}
	for id, app := range apps {
		if strings.EqualFold(app.WMClass, className) || strings.EqualFold(id, className) ||
			strings.Contains(strings.ToLower(id), lower) {
			return id
		}
	}
	return lower
}

func (d *DeckManager) scanDesktopApps() {
	home, _ := os.UserHomeDir()
	dirs := []string{
		"/usr/share/applications",
		"/usr/local/share/applications",
		"/var/lib/flatpak/exports/share/applications",
		filepath.Join(home, ".local", "share", "flatpak", "exports", "share", "applications"),
		filepath.Join(home, ".local", "share", "applications"),
	}
	found := make(map[string]DesktopApp)
	for _, dir := range dirs {
		entries, err := os.ReadDir(dir)
		if err != nil {
			continue
		}
		for _, e := range entries {
			if e.IsDir() || !strings.HasSuffix(e.Name(), ".desktop") {
				continue
			}
			app, ok := parseDesktopFile(filepath.Join(dir, e.Name()))
			if ok {
				found[app.ID] = app
			}
		}
	}
	d.mu.Lock()
	d.desktopApps = found
	d.mu.Unlock()
}

func parseDesktopFile(path string) (DesktopApp, bool) {
	f, err := os.Open(path)
	if err != nil {
		return DesktopApp{}, false
	}
	defer f.Close()

	base := strings.TrimSuffix(filepath.Base(path), ".desktop")
	app := DesktopApp{ID: strings.ToLower(base)}
	inMain := false
	noDisplay := false

	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if strings.HasPrefix(line, "[") {
			inMain = (line == "[Desktop Entry]")
			continue
		}
		if !inMain {
			continue
		}
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		switch k {
		case "Name":
			if app.Name == "" {
				app.Name = v
			}
		case "Exec":
			app.Exec = v
		case "Icon":
			app.IconName = v
		case "StartupWMClass":
			app.WMClass = v
		case "NoDisplay", "Hidden":
			if strings.EqualFold(v, "true") {
				noDisplay = true
			}
		}
	}
	if noDisplay || app.Name == "" || app.Exec == "" {
		return DesktopApp{}, false
	}
	return app, true
}

func (d *DeckManager) resolveIconBase64(key, iconName string) string {
	d.mu.RLock()
	if cached, ok := d.iconCache[key]; ok {
		d.mu.RUnlock()
		return cached
	}
	d.mu.RUnlock()

	if iconName == "" {
		iconName = key
	}
	var iconPath string
	if filepath.IsAbs(iconName) && strings.HasSuffix(strings.ToLower(iconName), ".png") {
		iconPath = iconName
	} else {
		iconPath = findPNGIcon(iconName)
	}
	var encoded string
	if iconPath != "" {
		if b, err := os.ReadFile(iconPath); err == nil && len(b) > 0 && len(b) < 256*1024 {
			encoded = base64.StdEncoding.EncodeToString(b)
		}
	}

	d.mu.Lock()
	d.iconCache[key] = encoded
	d.mu.Unlock()
	return encoded
}

func findPNGIcon(name string) string {
	home, _ := os.UserHomeDir()
	roots := []string{
		filepath.Join(home, ".local/share/icons"),
		"/usr/share/icons/hicolor",
		"/usr/share/icons/Papirus",
		"/usr/share/icons/Adwaita",
		"/usr/share/pixmaps",
	}
	sizes := []string{"64x64/apps", "128x128/apps", "48x48/apps", "256x256/apps", ""}
	fileName := name
	if !strings.HasSuffix(fileName, ".png") {
		fileName += ".png"
	}
	for _, root := range roots {
		for _, sz := range sizes {
			candidate := filepath.Join(root, sz, fileName)
			if st, err := os.Stat(candidate); err == nil && !st.IsDir() {
				return candidate
			}
		}
	}
	return ""
}

func (d *DeckManager) loadPinned() {
	b, err := os.ReadFile(d.configPath)
	if err != nil {
		return
	}
	var ids []string
	if json.Unmarshal(b, &ids) == nil {
		d.pinnedIDs = ids
	}
}

func (d *DeckManager) savePinned() {
	d.mu.RLock()
	ids := append([]string(nil), d.pinnedIDs...)
	d.mu.RUnlock()
	_ = os.MkdirAll(filepath.Dir(d.configPath), 0o755)
	if b, err := json.MarshalIndent(ids, "", "  "); err == nil {
		_ = os.WriteFile(d.configPath, b, 0o644)
	}
}

func hashWindowAddress(addr string) uint32 {
	h := fnv.New32a()
	_, _ = h.Write([]byte(addr))
	v := h.Sum32()
	if v == 0 {
		return 1
	}
	return v
}
