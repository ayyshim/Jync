import SwiftUI
import Combine
import AppKit
import Multiplexer
import ADBManager
import StreamDecoder
import WindowManager
import NotificationBridge
import CameraExtension
import RemoteInputInjector
import MacDisplayHost

private enum ControlSection: String, CaseIterable, Identifiable {
    case devices = "Devices"
    case apps = "Apps & Mirror"
    case monitor = "Monitor"
    case deck = "Deck"
    case camera = "Continuity Cam"
    case trackpad = "Trackpad"
    case notifications = "Notifications"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .devices: return "iphone"
        case .apps: return "square.grid.2x2.fill"
        case .monitor: return "display.2"
        case .deck: return "rectangle.grid.3x2.fill"
        case .camera: return "video.fill"
        case .trackpad: return "rectangle.and.hand.point.up.left.filled"
        case .notifications: return "bell.badge.fill"
        }
    }

    var badgeGradient: [Color] {
        switch self {
        case .devices: return [Color(red: 0.91, green: 0.47, blue: 0.98), Color(red: 0.39, green: 0.40, blue: 0.95)]
        case .apps: return [Color(red: 0.22, green: 0.74, blue: 0.97), Color(red: 0.15, green: 0.39, blue: 0.92)]
        case .monitor: return [Color(red: 0.38, green: 0.65, blue: 0.98), Color(red: 0.54, green: 0.36, blue: 0.96)]
        case .deck: return [Color(red: 0.98, green: 0.75, blue: 0.14), Color(red: 0.58, green: 0.20, blue: 0.92)]
        case .camera: return [Color(red: 0.98, green: 0.44, blue: 0.52), Color(red: 0.86, green: 0.15, blue: 0.47)]
        case .trackpad: return [Color(red: 0.18, green: 0.83, blue: 0.75), Color(red: 0.06, green: 0.73, blue: 0.51)]
        case .notifications: return [Color(red: 0.51, green: 0.55, blue: 0.97), Color(red: 0.49, green: 0.23, blue: 0.93)]
        }
    }
}

private enum WingZoomPhase {
    case left   // Disconnected (Plum/Indigo left wing)
    case mid    // Transition midpoint (full butterfly)
    case right  // Connected (Cyan/Emerald right wing)
}

struct DashboardView: View {
    @ObservedObject var coordinator: JyncCoordinator
    @State private var selectedSection: ControlSection = .devices
    @State private var wingPhase: WingZoomPhase = .left

    private var isUnlocked: Bool {
        coordinator.adbInstaller.isInstalled && coordinator.adb.muxState == .connected
    }

    var body: some View {
        ZStack {
            // Shifting CleanMyMac Luminous Ambient Backdrop
            LuminousAmbientBackdrop(
                section: selectedSection,
                adbInstalled: coordinator.adbInstaller.isInstalled,
                wingPhase: wingPhase
            )
            .ignoresSafeArea()

            HStack(spacing: 0) {
                LuminousSidebarRail(
                    coordinator: coordinator,
                    adbInstaller: coordinator.adbInstaller,
                    adb: coordinator.adb,
                    deck: coordinator.deck,
                    notifications: coordinator.notifications,
                    selected: $selectedSection,
                    isUnlocked: isUnlocked
                )
                .frame(width: 220)

                Rectangle()
                    .fill(Color.white.opacity(0.08))
                    .frame(width: 1)

                Group {
                    switch selectedSection {
                    case .devices:
                        DevicesStageView(
                            coordinator: coordinator,
                            adbInstaller: coordinator.adbInstaller,
                            adb: coordinator.adb,
                            wingPhase: wingPhase,
                            onJump: { target in
                                if isUnlocked { selectedSection = target }
                            }
                        )
                    case .apps:
                        AppsMirrorStageView(windows: coordinator.windows)
                    case .monitor:
                        MonitorStageView(macDisplay: coordinator.macDisplay)
                    case .deck:
                        DeckStageView(deck: coordinator.deck)
                    case .camera:
                        CameraStudioStageView(
                            adb: coordinator.adb,
                            camera: coordinator.camera,
                            installer: coordinator.camera.installer
                        )
                    case .trackpad:
                        TrackpadStageView(remoteInput: coordinator.remoteInput)
                    case .notifications:
                        NotificationsStageView(
                            notifications: coordinator.notifications,
                            windows: coordinator.windows
                        )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .preferredColorScheme(.dark)
        .frame(minWidth: 860, minHeight: 560)
        .onAppear {
            wingPhase = (coordinator.adb.muxState == .connected) ? .right : .left
        }
        .onChange(of: coordinator.adb.muxState) { newState in
            let connected = (newState == .connected)
            if !connected && selectedSection != .devices {
                withAnimation(.easeInOut(duration: 0.25)) {
                    selectedSection = .devices
                }
            }
            animateWingTransition(toConnected: connected)
        }
    }

    private func animateWingTransition(toConnected: Bool) {
        let target: WingZoomPhase = toConnected ? .right : .left
        guard wingPhase != target else { return }

        // Stage 1: Zoom OUT from current wing to reveal the full minimal butterfly
        withAnimation(.easeInOut(duration: 0.30)) {
            wingPhase = .mid
        }
        // Stage 2: Zoom INTO target wing (Right = Cyan/Emerald, Left = Plum/Indigo)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.31) {
            withAnimation(.spring(response: 0.72, dampingFraction: 0.86)) {
                wingPhase = target
            }
        }
    }
}

// MARK: - Shifting Ambient Gradient + Wing-Zoom Lens Backdrop

private struct LuminousAmbientBackdrop: View {
    let section: ControlSection
    let adbInstalled: Bool
    let wingPhase: WingZoomPhase

    var body: some View {
        ZStack {
            LinearGradient(colors: baseColors, startPoint: .topLeading, endPoint: .bottomTrailing)

            RadialGradient(
                colors: [glowPrimary.opacity(0.38), .clear],
                center: glowAnchor,
                startRadius: 20,
                endRadius: 420
            )

            RadialGradient(
                colors: [glowSecondary.opacity(0.28), .clear],
                center: UnitPoint(x: 0.28, y: 0.84),
                startRadius: 20,
                endRadius: 380
            )

            // Giant translucent Butterfly lens zooming into Left or Right Wing on Devices
            if section == .devices && adbInstalled {
                GeometryReader { geo in
                    JyncButterflyLogo(size: min(geo.size.width, geo.size.height) * 0.92, showTile: false)
                        .scaleEffect(wingScale)
                        .offset(x: wingOffsetX(width: geo.size.width), y: -12)
                        .rotationEffect(.degrees(wingRotation))
                        .blur(radius: wingPhase == .mid ? 4 : 20)
                        .opacity(0.30)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .drawingGroup()
                .allowsHitTesting(false)
            }
        }
        .animation(.easeInOut(duration: 0.55), value: section)
        .animation(.easeInOut(duration: 0.55), value: wingPhase)
        .animation(.easeInOut(duration: 0.45), value: adbInstalled)
    }

    private var wingScale: CGFloat {
        switch wingPhase {
        case .mid: return 1.05
        case .left, .right: return 2.45
        }
    }

    private func wingOffsetX(width: CGFloat) -> CGFloat {
        switch wingPhase {
        case .mid: return 0
        case .right: return -width * 0.16
        case .left: return width * 0.16
        }
    }

    private var wingRotation: Double {
        switch wingPhase {
        case .mid: return 0
        case .right: return -5
        case .left: return 5
        }
    }

    private var glowAnchor: UnitPoint {
        if section == .devices && adbInstalled {
            return wingPhase == .right ? UnitPoint(x: 0.68, y: 0.40) : UnitPoint(x: 0.36, y: 0.40)
        }
        return UnitPoint(x: 0.64, y: 0.34)
    }

    private var baseColors: [Color] {
        if section == .devices {
            if !adbInstalled {
                return [Color(red: 0.15, green: 0.09, blue: 0.16), Color(red: 0.08, green: 0.08, blue: 0.14), Color(red: 0.05, green: 0.06, blue: 0.11)]
            }
            if wingPhase == .right {
                return [Color(red: 0.04, green: 0.17, blue: 0.22), Color(red: 0.05, green: 0.12, blue: 0.18), Color(red: 0.04, green: 0.08, blue: 0.13)]
            }
            return [Color(red: 0.16, green: 0.07, blue: 0.24), Color(red: 0.09, green: 0.07, blue: 0.19), Color(red: 0.06, green: 0.07, blue: 0.13)]
        }
        switch section {
        case .apps:
            return [Color(red: 0.05, green: 0.13, blue: 0.27), Color(red: 0.06, green: 0.10, blue: 0.21), Color(red: 0.05, green: 0.07, blue: 0.14)]
        case .monitor:
            return [Color(red: 0.07, green: 0.10, blue: 0.26), Color(red: 0.10, green: 0.09, blue: 0.22), Color(red: 0.05, green: 0.06, blue: 0.13)]
        case .deck:
            return [Color(red: 0.16, green: 0.09, blue: 0.23), Color(red: 0.09, green: 0.08, blue: 0.18), Color(red: 0.05, green: 0.06, blue: 0.12)]
        case .camera:
            return [Color(red: 0.22, green: 0.08, blue: 0.19), Color(red: 0.13, green: 0.07, blue: 0.17), Color(red: 0.07, green: 0.07, blue: 0.13)]
        case .trackpad:
            return [Color(red: 0.04, green: 0.18, blue: 0.19), Color(red: 0.06, green: 0.13, blue: 0.16), Color(red: 0.05, green: 0.08, blue: 0.11)]
        case .notifications:
            return [Color(red: 0.11, green: 0.10, blue: 0.27), Color(red: 0.07, green: 0.09, blue: 0.19), Color(red: 0.05, green: 0.07, blue: 0.13)]
        case .devices:
            return [.black]
        }
    }

    private var glowPrimary: Color {
        if section == .devices {
            if !adbInstalled { return .orange }
            return wingPhase == .right ? Color(red: 0.13, green: 0.83, blue: 0.93) : Color(red: 0.75, green: 0.52, blue: 0.99)
        }
        switch section {
        case .apps: return Color(red: 0.22, green: 0.74, blue: 0.97)
        case .monitor: return Color(red: 0.45, green: 0.58, blue: 0.99)
        case .deck: return Color(red: 0.98, green: 0.75, blue: 0.14)
        case .camera: return Color(red: 0.98, green: 0.44, blue: 0.52)
        case .trackpad: return Color(red: 0.18, green: 0.83, blue: 0.75)
        case .notifications: return Color(red: 0.51, green: 0.55, blue: 0.97)
        case .devices: return .indigo
        }
    }

    private var glowSecondary: Color {
        if section == .devices {
            if !adbInstalled { return .purple }
            return wingPhase == .right ? Color(red: 0.06, green: 0.73, blue: 0.51) : Color(red: 0.39, green: 0.40, blue: 0.95)
        }
        return Color(red: 0.39, green: 0.40, blue: 0.95)
    }
}

// MARK: - Pixel-Aligned Frosted Sidebar

private struct LuminousSidebarRail: View {
    @ObservedObject var coordinator: JyncCoordinator
    @ObservedObject var adbInstaller: ADBInstaller
    @ObservedObject var adb: ADBConnectionManager
    @ObservedObject var deck: MacDeckManager
    @ObservedObject var notifications: NotificationBridge
    @Binding var selected: ControlSection
    let isUnlocked: Bool
    @State private var hoveredSection: ControlSection?
    @State private var showUpdatePopover: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 10) {
                JyncButterflyLogo(size: 32, showTile: true)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text("Jync")
                            .font(.system(size: 16, weight: .bold, design: .rounded))
                        Text(appVersionLabel)
                            .font(.system(size: 10, weight: .semibold).monospaced())
                            .foregroundColor(.cyan.opacity(0.95))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.cyan.opacity(0.14))
                            .clipShape(Capsule())
                    }
                    Text("Continuity")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.55))
                }
            }
            .padding(.top, 30)
            .padding(.horizontal, 16)

            VStack(spacing: 4) {
                ForEach(ControlSection.allCases) { section in
                    let locked = (section != .devices && !isUnlocked)
                    let isSelected = (selected == section)
                    let isHovered = (!locked && hoveredSection == section)

                    Button {
                        guard !locked else { return }
                        withAnimation(.easeInOut(duration: 0.22)) {
                            selected = section
                        }
                    } label: {
                        HStack(spacing: 12) {
                            ZStack {
                                Circle()
                                    .fill(LinearGradient(colors: section.badgeGradient, startPoint: .topLeading, endPoint: .bottomTrailing))
                                    .frame(width: 28, height: 28)
                                Image(systemName: section.symbol)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(.white)
                            }

                            Text(section.rawValue)
                                .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                                .foregroundColor(.white.opacity(locked ? 0.45 : (isSelected ? 1.0 : 0.80)))

                            Spacer(minLength: 4)

                            if locked {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 11))
                                    .foregroundColor(.white.opacity(0.40))
                            } else if section == .deck {
                                Text("\(deck.deckItems.count)")
                                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Color.white.opacity(0.14))
                                    .clipShape(Capsule())
                            } else if section == .notifications && !notifications.activeNotifications.isEmpty {
                                Text("\(notifications.activeNotifications.count)")
                                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Color.white.opacity(0.16))
                                    .clipShape(Capsule())
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(
                                    isSelected
                                        ? Color.white.opacity(0.16)
                                        : (isHovered ? Color.white.opacity(0.08) : Color.clear)
                                )
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        hoveredSection = hovering ? section : (hoveredSection == section ? nil : hoveredSection)
                    }
                    .disabled(locked)
                    .opacity(locked ? 0.55 : 1.0)
                }
            }
            .padding(.horizontal, 10)

            Spacer()

            // Minimal Frameless Footer Status
            VStack(alignment: .leading, spacing: 4) {
                Divider().background(Color.white.opacity(0.10)).padding(.bottom, 6)
                HStack(spacing: 8) {
                    Circle()
                        .fill(footerDotColor)
                        .frame(width: 8, height: 8)
                    Text(footerTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    Spacer()
                    if let rtt = coordinator.rttMs, adb.muxState == .connected {
                        Text("\(rtt) ms")
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundColor(.green)
                    }
                }
                Text(footerSubtitle)
                    .font(.system(size: 11).monospaced())
                    .foregroundColor(.white.opacity(0.50))
                    .lineLimit(1)

                Button {
                    showUpdatePopover = true
                    Task { await adb.checkForUpdates() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: adb.updateStatus?.updateAvailable == true ? "arrow.down.circle.fill" : "arrow.triangle.2.circlepath")
                            .font(.system(size: 11, weight: .semibold))
                        Text(updateButtonTitle)
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                        Spacer()
                    }
                    .foregroundColor(adb.updateStatus?.updateAvailable == true ? .black : .white.opacity(0.85))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(adb.updateStatus?.updateAvailable == true ? Color.cyan : Color.white.opacity(0.10))
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.top, 6)
                .popover(isPresented: $showUpdatePopover, arrowEdge: .trailing) {
                    UpdatePopoverView(adb: adb)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
            .onAppear {
                Task {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    await adb.checkForUpdates()
                }
            }
        }
        .background(Color.black.opacity(0.32))
    }

    private var appVersionLabel: String {
        if let raw = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String, !raw.isEmpty {
            return raw.hasPrefix("v") ? raw : "v\(raw)"
        }
        if let cur = adb.updateStatus?.currentVersion, !cur.isEmpty {
            return cur.hasPrefix("v") ? cur : "v\(cur)"
        }
        return "v0.1.0"
    }

    private var updateButtonTitle: String {
        if let st = adb.updateStatus {
            if st.inProgress { return "Updating…" }
            if st.updateAvailable, let latest = st.latestVersion {
                return "Update (\(latest))"
            }
        }
        return "Check Updates"
    }

    private var footerDotColor: Color {
        if !adbInstaller.isInstalled { return .orange }
        switch adb.muxState {
        case .connected: return .green
        case .connecting: return .yellow
        default: return Color(red: 0.91, green: 0.47, blue: 0.98)
        }
    }

    private var footerTitle: String {
        if !adbInstaller.isInstalled { return "ADB Missing" }
        if adb.muxState == .connected { return adb.activeDevice?.displayName ?? coordinator.peerDeviceName }
        return "Not Connected"
    }

    private var footerSubtitle: String {
        if !adbInstaller.isInstalled { return "Install required" }
        if adb.muxState == .connected {
            if adb.transportMode == "direct_lan" {
                return "Direct LAN UDP · jyncd"
            }
            return adb.isBackendRunning ? "ADB Tunnel · jyncd :27186" : (adb.activeDevice?.serial ?? "127.0.0.1:27183")
        }
        return adb.isBackendRunning ? "jyncd :27186 · Ready" : "Connect to unlock"
    }
}

// MARK: - Self-Updater Popover (macOS Jync.app + Android Split APK)

private struct UpdatePopoverView: View {
    @ObservedObject var adb: ADBConnectionManager

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Jync Updates", systemImage: "arrow.down.circle.fill")
                    .font(.system(size: 14, weight: .bold))
                Spacer()
                Button("Check") {
                    Task { await adb.checkForUpdates() }
                }
                .controlSize(.small)
                .disabled(adb.updateStatus?.inProgress == true)
            }

            if let st = adb.updateStatus {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Current: \(st.currentVersion)  →  Latest: \(st.latestVersion ?? "—")")
                        .font(.system(size: 11).monospaced())
                        .foregroundColor(.secondary)
                    if let abi = st.androidAbi, !abi.isEmpty {
                        Text("Android ABI: \(abi) (\(st.androidAssetName ?? "APK"))")
                            .font(.system(size: 11).monospaced())
                            .foregroundColor(.secondary)
                    }
                    if let err = st.error, !err.isEmpty {
                        Text(err)
                            .font(.system(size: 11))
                            .foregroundColor(.red)
                    } else if let msg = st.message, !msg.isEmpty {
                        Text(msg)
                            .font(.system(size: 11))
                            .foregroundColor(st.stage == "done" ? .green : .cyan)
                    }
                }

                VStack(spacing: 7) {
                    Button {
                        Task { await adb.applyUpdate(target: "both") }
                    } label: {
                        Label("Update App + Companion", systemImage: "sparkles")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(st.inProgress)

                    HStack(spacing: 8) {
                        Button("Desktop Only") {
                            Task { await adb.applyUpdate(target: "desktop") }
                        }
                        .frame(maxWidth: .infinity)
                        .disabled(st.inProgress)

                        Button("Companion Only") {
                            Task { await adb.applyUpdate(target: "companion") }
                        }
                        .frame(maxWidth: .infinity)
                        .disabled(st.inProgress || !st.androidConnected)
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                Text("Checking GitHub Releases…")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            }
        }
        .padding(16)
        .frame(width: 310)
    }
}

// MARK: - Section 1: Devices (ADB Missing -> Pair & Connect -> Connected Wing-Zoom)

private struct DevicesStageView: View {
    @ObservedObject var coordinator: JyncCoordinator
    @ObservedObject var adbInstaller: ADBInstaller
    @ObservedObject var adb: ADBConnectionManager
    let wingPhase: WingZoomPhase
    let onJump: (ControlSection) -> Void

    @State private var showPairMode = true
    @State private var forcePairSheet = false
    @State private var pairHost = ""
    @State private var pairPort = ""
    @State private var pairCode = ""
    @State private var connectHost = ""
    @State private var connectPort = ""
    @State private var feedbackText = ""

    private var uniqueDevices: [ADBDevice] {
        let ipModels = Set(
            adb.devices
                .filter { $0.isOnline && !$0.serial.contains("._adb-tls-") }
                .compactMap(\.model)
        )
        return adb.devices.filter { dev in
            if dev.serial.contains("._adb-tls-"), let model = dev.model, ipModels.contains(model) {
                return false
            }
            return true
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !adbInstaller.isInstalled {
                adbMissingView
            } else if adb.muxState == .connected && !forcePairSheet {
                connectedHeroView
            } else {
                pairAndConnectView
            }
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 26)
    }

    // State 1: ADB Missing + Auto CLI Installer
    private var adbMissingView: some View {
        VStack(spacing: 20) {
            Spacer()
            ZStack {
                Circle()
                    .fill(Color.orange.opacity(0.16))
                    .frame(width: 82, height: 82)
                    .overlay(Circle().stroke(Color.orange.opacity(0.35), lineWidth: 1))
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 32))
                    .foregroundColor(.orange)
            }

            VStack(spacing: 6) {
                Text("SETUP REQUIRED")
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(1.6)
                    .foregroundColor(.orange.opacity(0.9))
                Text("Android Debug Bridge (ADB) Not Found")
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                Text("Jync requires official Google Platform-Tools (`adb`) to pair wirelessly and run encrypted loopback tunnels. Other modules remain locked until ADB is configured.")
                    .font(.system(size: 13))
                    .foregroundColor(.white.opacity(0.72))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
            }

            Button {
                Task { await coordinator.installADBAndStart() }
            } label: {
                HStack(spacing: 8) {
                    if adbInstaller.isInstalling {
                        ProgressView().controlSize(.small).tint(.black)
                    } else {
                        Image(systemName: "arrow.down.circle.fill")
                    }
                    Text(adbInstaller.isInstalling ? "Installing Android Platform-Tools…" : "Install & Configure ADB Automatically")
                        .font(.system(size: 13, weight: .bold))
                }
                .foregroundColor(.black)
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
                .background(LinearGradient(colors: [.yellow, .orange], startPoint: .leading, endPoint: .trailing))
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(adbInstaller.isInstalling)

            if !adbInstaller.installLogs.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(adbInstaller.installLogs, id: \.self) { line in
                        Text(line)
                            .font(.system(size: 11).monospaced())
                            .foregroundColor(.white.opacity(0.80))
                    }
                }
                .padding(14)
                .frame(maxWidth: 480, alignment: .leading)
                .background(Color.black.opacity(0.42))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // State 2: Disconnected / Pair & Connect (Left Wing)
    private var pairAndConnectView: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("DEVICES · STANDBY")
                        .font(.system(size: 11, weight: .semibold))
                        .tracking(1.6)
                        .foregroundColor(Color(red: 0.94, green: 0.67, blue: 0.99))
                    Text("Pair & Connect Android")
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                }
                Spacer()
                if adb.muxState == .connected {
                    Button("Back to Connected") { forcePairSheet = false }
                        .buttonStyle(SoftPillButtonStyle())
                }
                Button {
                    Task { await adb.refreshDevices(autoConnect: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(SoftPillButtonStyle())
            }

            Spacer(minLength: 4)

            HStack(alignment: .center, spacing: 28) {
                // Left: Minimal Butterfly + Ready Devices
                VStack(spacing: 14) {
                    JyncButterflyLogo(size: 96, showTile: false)
                        .scaleEffect(wingPhase == .mid ? 0.88 : 1.04)
                        .rotationEffect(.degrees(wingPhase == .left ? 3 : 0))

                    Text("Discovered & Ready")
                        .font(.system(size: 13, weight: .semibold))

                    if !uniqueDevices.isEmpty {
                        VStack(spacing: 8) {
                            ForEach(uniqueDevices) { dev in
                                Button {
                                    Task {
                                        do {
                                            try await adb.establishTunnel(for: dev)
                                            forcePairSheet = false
                                        } catch {
                                            feedbackText = error.localizedDescription
                                        }
                                    }
                                } label: {
                                    HStack {
                                        Circle().fill(dev.isOnline ? Color.cyan : Color.orange).frame(width: 8, height: 8)
                                        Text(dev.displayName).font(.system(size: 12, weight: .semibold))
                                        Spacer()
                                        Text("Connect →")
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundColor(.cyan)
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                                    .background(Color.white.opacity(0.09))
                                    .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .disabled(!dev.isOnline)
                            }
                        }
                    } else if !adb.discoveredServices.isEmpty {
                        VStack(spacing: 8) {
                            ForEach(adb.discoveredServices) { svc in
                                Button {
                                    if svc.kind == .pairing {
                                        pairHost = svc.host
                                        pairPort = String(svc.port)
                                        showPairMode = true
                                    } else {
                                        Task {
                                            do {
                                                try await adb.connectAndEstablishTunnel(host: svc.host, port: svc.port)
                                                forcePairSheet = false
                                            } catch {
                                                feedbackText = error.localizedDescription
                                            }
                                        }
                                    }
                                } label: {
                                    HStack {
                                        Text(svc.address).font(.system(size: 11).monospaced())
                                        Spacer()
                                        Text(svc.kind == .pairing ? "Fill Pair" : "Connect →")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundColor(.cyan)
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 9)
                                    .background(Color.white.opacity(0.09))
                                    .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    } else {
                        Text("Turn on Developer Options → Wireless debugging on Android.")
                            .font(.system(size: 12))
                            .foregroundColor(.white.opacity(0.60))
                            .multilineTextAlignment(.center)
                    }

                    if !adb.knownDevices.isEmpty {
                        Divider().background(Color.white.opacity(0.10)).padding(.top, 4)
                        Text("Remembered Devices")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.white.opacity(0.55))
                        VStack(spacing: 6) {
                            ForEach(adb.knownDevices.prefix(4)) { known in
                                HStack(spacing: 6) {
                                    Button {
                                        Task {
                                            do {
                                                try await adb.connectKnownDevice(known)
                                                forcePairSheet = false
                                            } catch {
                                                feedbackText = error.localizedDescription
                                            }
                                        }
                                    } label: {
                                        HStack(spacing: 6) {
                                            Image(systemName: "clock.arrow.circlepath")
                                                .font(.system(size: 10))
                                                .foregroundColor(.cyan.opacity(0.85))
                                            VStack(alignment: .leading, spacing: 1) {
                                                Text(known.displayName)
                                                    .font(.system(size: 11.5, weight: .semibold))
                                                    .lineLimit(1)
                                                if let host = known.lastHost, !host.isEmpty {
                                                    Text(known.lastPort != nil && known.lastPort! > 0 ? "\(host):\(known.lastPort!)" : host)
                                                        .font(.system(size: 9.5).monospaced())
                                                        .foregroundColor(.white.opacity(0.50))
                                                        .lineLimit(1)
                                                }
                                            }
                                            Spacer()
                                            Text("Link")
                                                .font(.system(size: 10.5, weight: .semibold))
                                                .foregroundColor(.cyan)
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(Color.white.opacity(0.07))
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        Task { await adb.forgetKnownDevice(serial: known.serial) }
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9, weight: .bold))
                                            .foregroundColor(.white.opacity(0.55))
                                            .frame(width: 22, height: 22)
                                            .background(Color.white.opacity(0.06))
                                            .clipShape(Circle())
                                    }
                                    .buttonStyle(.plain)
                                    .help("Forget \(known.displayName)")
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: 230)

                Rectangle()
                    .fill(Color.white.opacity(0.10))
                    .frame(width: 1, height: 220)

                // Right: Airy Pill Pair / Connect Form
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 6) {
                        Button("Pair (6-Digit)") { showPairMode = true }
                            .buttonStyle(CapsuleToggleStyle(active: showPairMode))
                        Button("Direct Connect") { showPairMode = false }
                            .buttonStyle(CapsuleToggleStyle(active: !showPairMode))
                    }

                    if showPairMode {
                        HStack(spacing: 10) {
                            TextField("IP Address (e.g. 192.168.1.73)", text: $pairHost)
                                .textFieldStyle(PillFieldStyle())
                            TextField("Pair Port", text: $pairPort)
                                .textFieldStyle(PillFieldStyle())
                                .frame(width: 110)
                        }
                        HStack(spacing: 10) {
                            TextField("6-Digit Code", text: $pairCode)
                                .textFieldStyle(PillFieldStyle(centered: true))
                            Button("Pair & Link") {
                                guard let port = Int(pairPort.trimmingCharacters(in: .whitespaces)) else {
                                    feedbackText = "Enter a valid pairing port"
                                    return
                                }
                                Task {
                                    do {
                                        feedbackText = try await adb.pair(
                                            host: pairHost.trimmingCharacters(in: .whitespaces),
                                            port: port,
                                            code: pairCode.trimmingCharacters(in: .whitespaces)
                                        )
                                        forcePairSheet = false
                                    } catch {
                                        feedbackText = error.localizedDescription
                                    }
                                }
                            }
                            .buttonStyle(WhitePrimaryPillStyle())
                        }
                        Text("Keep Android's \"Pair device with pairing code\" dialog open while pairing.")
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.55))
                    } else {
                        HStack(spacing: 10) {
                            TextField("IP Address (e.g. 192.168.1.73)", text: $connectHost)
                                .textFieldStyle(PillFieldStyle())
                            TextField("Connect Port", text: $connectPort)
                                .textFieldStyle(PillFieldStyle())
                                .frame(width: 120)
                        }
                        Button("Connect Tunnel") {
                            guard let port = Int(connectPort.trimmingCharacters(in: .whitespaces)) else {
                                feedbackText = "Enter a valid connect port"
                                return
                            }
                            Task {
                                do {
                                    try await adb.connectAndEstablishTunnel(
                                        host: connectHost.trimmingCharacters(in: .whitespaces),
                                        port: port
                                    )
                                    forcePairSheet = false
                                } catch {
                                    feedbackText = error.localizedDescription
                                }
                            }
                        }
                        .buttonStyle(WhitePrimaryPillStyle())
                    }

                    if !feedbackText.isEmpty {
                        Text(feedbackText)
                            .font(.system(size: 11).monospaced())
                            .foregroundColor(.white.opacity(0.75))
                            .lineLimit(3)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Spacer(minLength: 4)

            HStack {
                Text("ADB ready at \(adbInstaller.resolvedPath ?? "adb") · Connect a device to unlock all modules")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.50))
                    .lineLimit(1)
                Spacer()
                Text("tcp:\(adb.localMuxPort)")
                    .font(.system(size: 11).monospaced())
                    .foregroundColor(.white.opacity(0.55))
            }
            .padding(.top, 10)
            .overlay(Rectangle().fill(Color.white.opacity(0.10)).frame(height: 1), alignment: .top)
        }
    }

    // State 3: Connected Hero (Right Wing Zoom!)
    private var connectedHeroView: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("DEVICES · CONNECTED")
                        .font(.system(size: 11, weight: .semibold))
                        .tracking(1.6)
                        .foregroundColor(.cyan.opacity(0.88))
                    Text(adb.activeDevice?.displayName ?? coordinator.peerDeviceName)
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                }
                Spacer()
                Button {
                    forcePairSheet = true
                } label: {
                    Label("Pair Another", systemImage: "plus")
                }
                .buttonStyle(SoftPillButtonStyle())
            }

            Spacer()

            // Open Floating Butterfly Centerpiece + Signature Circular Orb
            VStack(spacing: 18) {
                ZStack {
                    Circle()
                        .fill(Color.cyan.opacity(0.22))
                        .frame(width: 170, height: 170)
                        .blur(radius: 36)

                    JyncButterflyLogo(size: 112, showTile: false)
                        .scaleEffect(wingPhase == .mid ? 0.86 : 1.08)
                        .rotationEffect(.degrees(wingPhase == .right ? -3 : 0))
                }

                VStack(spacing: 4) {
                    HStack(spacing: 8) {
                        Text("Wireless ADB Tunnel Active")
                            .font(.system(size: 20, weight: .semibold, design: .rounded))
                        if let rtt = coordinator.rttMs {
                            Text("\(rtt) ms")
                                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                                .foregroundColor(.green)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(Color.green.opacity(0.18))
                                .clipShape(Capsule())
                        }
                    }
                    Text("Connected to \(adb.activeDevice?.serial ?? "") over 5 multiplexed loopback channels.")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.70))
                }

                HStack(spacing: 16) {
                    Button {
                        onJump(.deck)
                    } label: {
                        Label("Deck", systemImage: "rectangle.grid.3x2.fill")
                    }
                    .buttonStyle(SoftPillButtonStyle())

                    Button {
                        adb.disconnect()
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: "checkmark")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundColor(.green)
                            Text("Linked")
                                .font(.system(size: 13, weight: .semibold))
                            Text("Unlink")
                                .font(.system(size: 10))
                                .foregroundColor(.white.opacity(0.60))
                        }
                        .frame(width: 86, height: 86)
                        .background(
                            Circle()
                                .fill(LinearGradient(colors: [Color.white.opacity(0.24), Color.white.opacity(0.08)], startPoint: .top, endPoint: .bottom))
                                .overlay(Circle().stroke(Color.white.opacity(0.35), lineWidth: 1))
                        )
                    }
                    .buttonStyle(.plain)

                    Button {
                        coordinator.windows.toggleLauncher()
                    } label: {
                        Label("Apps (⌘⇧J)", systemImage: "square.grid.2x2.fill")
                    }
                    .buttonStyle(SoftPillButtonStyle())
                }
            }

            Spacer()

            HStack {
                Text("Loopback 127.0.0.1:\(adb.localMuxPort)")
                    .font(.system(size: 11).monospaced())
                    .foregroundColor(.white.opacity(0.55))
                Spacer()
                Text("Apps · Deck · Continuity Cam · Trackpad · Notifications")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.55))
            }
            .padding(.top, 12)
            .overlay(Rectangle().fill(Color.white.opacity(0.10)).frame(height: 1), alignment: .top)
        }
    }
}

// MARK: - Section 2: Apps & Mirror

private struct AppsMirrorStageView: View {
    @ObservedObject var windows: AndroidWindowManager
    @State private var search = ""

    private var filteredApps: [AndroidAppInfo] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return windows.apps }
        return windows.apps.filter { $0.label.lowercased().contains(q) || $0.packageName.lowercased().contains(q) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("NATIVE WINDOWS")
                        .font(.system(size: 11, weight: .semibold))
                        .tracking(1.6)
                        .foregroundColor(.cyan.opacity(0.85))
                    Text("Apps & Screen Mirror")
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                }
                Spacer()
                Button {
                    windows.openFullPhoneMirror()
                } label: {
                    Label("Mirror Display", systemImage: "iphone")
                }
                .buttonStyle(SoftPillButtonStyle())

                Button {
                    windows.requestAppCatalog()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(SoftPillButtonStyle())
            }

            TextField("Search Android apps…", text: $search)
                .textFieldStyle(PillFieldStyle())
                .frame(maxWidth: 320)

            if filteredApps.isEmpty {
                Spacer()
                VStack(spacing: 8) {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 30))
                        .foregroundColor(.white.opacity(0.45))
                    Text(windows.apps.isEmpty ? "Loading app catalog from Android…" : "No matching apps")
                        .font(.system(size: 13))
                        .foregroundColor(.white.opacity(0.65))
                }
                .frame(maxWidth: .infinity)
                Spacer()
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 16)], spacing: 16) {
                        ForEach(filteredApps) { app in
                            Button {
                                windows.openApp(app)
                            } label: {
                                VStack(spacing: 8) {
                                    if let b64 = app.iconPngBase64,
                                       let data = Data(base64Encoded: b64),
                                       let img = NSImage(data: data) {
                                        Image(nsImage: img)
                                            .resizable()
                                            .scaledToFit()
                                            .frame(width: 52, height: 52)
                                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    } else {
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .fill(Color.white.opacity(0.12))
                                            .frame(width: 52, height: 52)
                                            .overlay(Text(String(app.label.prefix(2)).uppercased()).font(.headline))
                                    }
                                    Text(app.label)
                                        .font(.system(size: 12, weight: .medium))
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(Color.white.opacity(0.05))
                                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            Text("Closing an Android app's window also closes it on Android · Zero scrcpy")
                .font(.system(size: 11))
                .foregroundColor(.white.opacity(0.55))
                .padding(.top, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(Rectangle().fill(Color.white.opacity(0.10)).frame(height: 1), alignment: .top)
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 26)
    }
}

// MARK: - Section 3: Mac Deck Allowlist

private struct DeckStageView: View {
    @ObservedObject var deck: MacDeckManager
    @State private var query = ""

    private var filteredMacApps: [InstalledMacApp] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = deck.installedApps.sorted { a, b in
            let aOn = deck.isAllowed(a.bundleId)
            let bOn = deck.isAllowed(b.bundleId)
            if aOn != bOn { return aOn }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        if q.isEmpty { return base }
        return base.filter { $0.name.lowercased().contains(q) || $0.bundleId.lowercased().contains(q) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("MAC APP DECK")
                        .font(.system(size: 11, weight: .semibold))
                        .tracking(1.6)
                        .foregroundColor(.yellow.opacity(0.85))
                    Text("Allowed Deck Apps")
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                }
                Spacer()
                Button {
                    deck.scanInstalledApps()
                    deck.syncDeckStateToAndroid()
                } label: {
                    Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(SoftPillButtonStyle())
            }

            HStack {
                TextField("Search installed apps…", text: $query)
                    .textFieldStyle(PillFieldStyle())
                    .frame(maxWidth: 320)
                Spacer()
                Text("Cyan = Focused · Green = Open · Orange = Min · Grey = Closed")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.60))
            }

            if !deck.accessibilityGranted {
                HStack(spacing: 10) {
                    Image(systemName: "hand.raised.fill")
                        .foregroundColor(.orange)
                    Text("Accessibility permission is required to minimize, maximize, and toggle fullscreen on windows.")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.85))
                    Spacer()
                    Button("Grant Access") {
                        deck.openAccessibilitySettings()
                    }
                    .buttonStyle(SoftPillButtonStyle())
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.orange.opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.orange.opacity(0.35), lineWidth: 1)
                )
            }

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(filteredMacApps) { app in
                        let allowed = deck.isAllowed(app.bundleId)
                        let item = deck.deckItems.first(where: { $0.bundleId == app.bundleId })

                        HStack(spacing: 12) {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: app.appURL.path))
                                .resizable()
                                .frame(width: 34, height: 34)
                                .saturation(item?.isRunning == false ? 0 : 1)
                                .opacity(item?.isRunning == false ? 0.65 : 1)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(app.name)
                                        .font(.system(size: 13, weight: .semibold))
                                    if let item, item.isRunning {
                                        let badgeColor: Color = item.isMinimized ? .orange : (item.isFrontmost ? .cyan : .green)
                                        let stateText: String = item.isMinimized
                                            ? "Minimized"
                                            : (item.isFrontmost ? (item.isFullscreen ? "Focused · FS" : "Focused") : (item.isFullscreen ? "Fullscreen" : "Opened"))
                                        Text(stateText)
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundColor(badgeColor)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(badgeColor.opacity(0.18))
                                            .clipShape(Capsule())

                                        if let dIdx = item.displayIndex, (item.displayCount ?? 1) > 1 {
                                            Text("D\(dIdx)")
                                                .font(.system(size: 10, weight: .bold).monospaced())
                                                .foregroundColor(.white.opacity(0.8))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.white.opacity(0.12))
                                                .clipShape(Capsule())
                                        }

                                        if let wins = item.windows, wins.count > 1 {
                                            Text("\(wins.count) windows")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundColor(.white.opacity(0.75))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1)
                                                .background(Color.white.opacity(0.10))
                                                .clipShape(Capsule())
                                        }
                                    }
                                }
                                Text(app.bundleId)
                                    .font(.system(size: 11).monospaced())
                                    .foregroundColor(.white.opacity(0.45))
                            }

                            Spacer()

                            Button(allowed ? "In Deck ✓" : "+ Add") {
                                deck.toggleAllowed(app.bundleId)
                            }
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(allowed ? .black : .white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background(allowed ? Color.yellow : Color.white.opacity(0.12))
                            .clipShape(Capsule())
                            .buttonStyle(.plain)
                        }
                        .padding(.vertical, 9)

                        Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
                    }
                }
            }

            Text("Portrait Trackpad: press & hold pad for Deck · Landscape Trackpad: 70% Pad / 30% 3×N Deck Grid")
                .font(.system(size: 11))
                .foregroundColor(.white.opacity(0.55))
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 26)
    }
}

// MARK: - Section 4: Continuity Camera Studio

private struct CameraStudioStageView: View {
    @ObservedObject var adb: ADBConnectionManager
    @ObservedObject var camera: ContinuityCameraController
    @ObservedObject var installer: CameraExtensionInstaller

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("CONTINUITY CAMERA")
                        .font(.system(size: 11, weight: .semibold))
                        .tracking(1.6)
                        .foregroundColor(.pink.opacity(0.85))
                    Text("Android Camera Studio")
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                }
                Spacer()
                Button {
                    camera.openPopoutFeedWindow()
                } label: {
                    Label("Pop Out (OBS / Meet)", systemImage: "macwindow.on.rectangle")
                }
                .buttonStyle(SoftPillButtonStyle())
            }

            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color.black.opacity(0.65))

                MetalVideoSurface(videoView: camera.previewView)
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))

                if !camera.isStreaming {
                    VStack(spacing: 10) {
                        Image(systemName: "video.fill")
                            .font(.system(size: 32))
                            .foregroundColor(.pink.opacity(0.85))
                        Text("Camera Standby")
                            .font(.headline)
                        Text("Tap Start below to stream upright hardware H.264 video from your Android.")
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.65))
                    }
                } else if !camera.hasReceivedFrame {
                    VStack(spacing: 8) {
                        ProgressView().tint(.white)
                        Text("Starting Camera2 on Android…")
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.80))
                    }
                }

                // Floating top live pill & bottom controls
                VStack {
                    if camera.isStreaming {
                        HStack {
                            HStack(spacing: 6) {
                                Circle().fill(camera.isPaused ? Color.orange : Color.red).frame(width: 7, height: 7)
                                Text("\(camera.isPaused ? "PAUSED" : "LIVE") · \(camera.lens.rawValue.uppercased()) · \(camera.height)p \(camera.fps)fps · \(camera.rotationDegrees)°")
                                    .font(.system(size: 11, weight: .medium).monospaced())
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial)
                            .clipShape(Capsule())
                            Spacer()
                        }
                        .padding(14)
                    }

                    Spacer()

                    HStack(spacing: 8) {
                        Button {
                            if camera.isStreaming { camera.stopCamera() }
                            else { camera.startCamera() }
                        } label: {
                            Label(camera.isStreaming ? "Stop" : "Start", systemImage: camera.isStreaming ? "stop.fill" : "play.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(camera.isStreaming ? Color.red : Color.pink)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)

                        Button {
                            camera.setLens(camera.lens == .rear ? .front : .rear)
                        } label: {
                            Label(camera.lens == .rear ? "Rear" : "Front", systemImage: "arrow.triangle.2.circlepath.camera")
                        }
                        .buttonStyle(SoftPillButtonStyle())

                        Button {
                            camera.rotateClockwise()
                        } label: {
                            Label("90°", systemImage: "rotate.right")
                        }
                        .buttonStyle(SoftPillButtonStyle())

                        Button {
                            camera.toggleTorch()
                        } label: {
                            Label("Torch", systemImage: camera.torchEnabled ? "bolt.fill" : "bolt.slash")
                        }
                        .buttonStyle(SoftPillButtonStyle())
                        .disabled(camera.lens == .front)

                        Menu("\(camera.height)p \(camera.fps)fps") {
                            Button("1080p @ 30fps") { camera.setProfile(width: 1920, height: 1080, fps: 30) }
                            Button("1080p @ 60fps") { camera.setProfile(width: 1920, height: 1080, fps: 60) }
                            Button("720p @ 30fps") { camera.setProfile(width: 1280, height: 720, fps: 30) }
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.14))
                        .clipShape(Capsule())
                    }
                    .padding(8)
                    .background(.ultraThinMaterial)
                    .clipShape(Capsule())
                    .padding(.bottom, 14)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack {
                Text(installer.canActivateExtension
                     ? installer.statusText
                     : "Google Meet / Zoom: Use Pop Out + OBS Virtual Camera immediately, or sign `app/project.yml` in Xcode for native CMIOExtension.")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.60))
                Spacer()
                if installer.canActivateExtension && !installer.isActive {
                    Button("Install Extension") { installer.activateExtension() }
                        .buttonStyle(WhitePrimaryPillStyle())
                }
            }
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 26)
        .onAppear { installer.evaluateBundleEnvironment() }
    }
}

// MARK: - Section 5: Mac Trackpad & Accessibility

private struct TrackpadStageView: View {
    @ObservedObject var remoteInput: RemoteInputInjector
    private let timer = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()

    private let rows: [(String, String, String)] = [
        ("1-Finger Move, Tap & Haptic Drag", "Accelerated pointer, click, double-click, and tactile press-and-drag", "1F"),
        ("2-Finger Scroll, Right-Click & Pinch", "Natural scrolling with haptic ticks, context menu, and ⌘+/⌘− zoom", "2F"),
        ("Top Gesture Bar (Screenshot-Safe)", "1-finger swipe ◀/▶ Spaces, ▲/Tap Mission Control, ▼ App Exposé", "BAR"),
        ("4-Finger Swipes, Pinch & Spread", "Spaces, Mission Control, Spotlight (⌘Space), and Show Desktop (F11)", "4F"),
        ("Long-Press Pad / Landscape Split", "Portrait long-press opens Deck · Landscape splits 70% Pad / 30% Deck", "DECK")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("WIRELESS INPUT")
                        .font(.system(size: 11, weight: .semibold))
                        .tracking(1.6)
                        .foregroundColor(.mint.opacity(0.85))
                    Text("Trackpad & Gestures")
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                }
                Spacer()
                if remoteInput.accessibilityGranted {
                    Label("Accessibility Active", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.green)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.green.opacity(0.18))
                        .clipShape(Capsule())
                } else {
                    Button("Open Accessibility Settings") {
                        remoteInput.openAccessibilitySettings()
                    }
                    .buttonStyle(WhitePrimaryPillStyle())
                }
            }

            if !remoteInput.accessibilityGranted {
                Text("Required for cursor movement, gestures, and Deck Minimize/Fullscreen. If Jync is already checked after an ad-hoc rebuild, remove (−) the old entry and re-add `app/dist/Jync.app`.")
                    .font(.system(size: 12))
                    .foregroundColor(.orange.opacity(0.90))
            }

            HStack(spacing: 24) {
                Toggle("Enable Trackpad", isOn: $remoteInput.isEnabled)
                Toggle("Natural Scrolling", isOn: $remoteInput.naturalScrolling)
                HStack(spacing: 8) {
                    Text("Speed").font(.system(size: 12)).foregroundColor(.white.opacity(0.70))
                    Slider(value: $remoteInput.pointerSensitivity, in: 0.5...3.0, step: 0.1)
                        .frame(width: 110)
                    Text(String(format: "%.1fx", remoteInput.pointerSensitivity))
                        .font(.system(size: 12).monospacedDigit())
                }
            }
            .font(.system(size: 13))

            VStack(spacing: 0) {
                ForEach(rows, id: \.0) { row in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.0).font(.system(size: 13, weight: .semibold))
                            Text(row.1).font(.system(size: 12)).foregroundColor(.white.opacity(0.62))
                        }
                        Spacer()
                        Text(row.2)
                            .font(.system(size: 11, weight: .semibold).monospaced())
                            .foregroundColor(.mint)
                    }
                    .padding(.vertical, 12)
                    Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
                }
            }

            Spacer()
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 26)
        .onAppear { remoteInput.refreshPermission(prompt: false) }
        .onReceive(timer) { _ in remoteInput.refreshPermission(prompt: false) }
    }
}

// MARK: - Section 6: Sleek macOS Notifications

private struct NotificationsStageView: View {
    @ObservedObject var notifications: NotificationBridge
    @ObservedObject var windows: AndroidWindowManager
    @State private var expandedReplyKey: String?
    @State private var draftReply: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("TWO-WAY SYNC")
                        .font(.system(size: 11, weight: .semibold))
                        .tracking(1.6)
                        .foregroundColor(.indigo.opacity(0.9))
                    Text("Notifications")
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                }
                Spacer()
                Toggle("Sync", isOn: $notifications.isEnabled)
                    .toggleStyle(.switch)
            }

            if notifications.activeNotifications.isEmpty {
                Spacer()
                VStack(spacing: 10) {
                    Image(systemName: "bell.slash")
                        .font(.system(size: 32))
                        .foregroundColor(.white.opacity(0.40))
                    Text("All caught up")
                        .font(.headline)
                    Text("Incoming Android notifications will appear here and in macOS Notification Center.")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.60))
                }
                .frame(maxWidth: .infinity)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(notifications.activeNotifications) { item in
                            let isReplying = (expandedReplyKey == item.key)
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(alignment: .top, spacing: 12) {
                                    notifIcon(for: item)
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack {
                                            Text(item.title.isEmpty ? item.appName : item.title)
                                                .font(.system(size: 13, weight: .semibold))
                                            Text("· \(item.appName)")
                                                .font(.system(size: 12))
                                                .foregroundColor(.white.opacity(0.48))
                                            Spacer()
                                            Text(relativeTime(item.timestampMs))
                                                .font(.system(size: 11).monospacedDigit())
                                                .foregroundColor(.white.opacity(0.45))
                                        }
                                        Text(item.text)
                                            .font(.system(size: 12))
                                            .foregroundColor(.white.opacity(0.80))
                                            .lineLimit(3)

                                        HStack(spacing: 14) {
                                            if item.replyActionKey != nil {
                                                Button(isReplying ? "Cancel" : "Reply") {
                                                    if isReplying {
                                                        expandedReplyKey = nil
                                                    } else {
                                                        expandedReplyKey = item.key
                                                        draftReply = ""
                                                    }
                                                }
                                                .buttonStyle(.plain)
                                                .font(.system(size: 12, weight: .semibold))
                                                .foregroundColor(.cyan)
                                            }
                                            Button("Open App") {
                                                windows.openApp(packageName: item.packageName)
                                            }
                                            .buttonStyle(.plain)
                                            .font(.system(size: 12))
                                            .foregroundColor(.white.opacity(0.65))

                                            Spacer()

                                            Button("Dismiss") {
                                                notifications.dismissFromMac(key: item.key)
                                            }
                                            .buttonStyle(.plain)
                                            .font(.system(size: 12))
                                            .foregroundColor(.white.opacity(0.45))
                                        }
                                        .padding(.top, 4)
                                    }
                                }

                                if isReplying {
                                    HStack(spacing: 8) {
                                        TextField(item.replyLabel ?? "Reply…", text: $draftReply)
                                            .textFieldStyle(PillFieldStyle())
                                        Button("Send") {
                                            notifications.sendReply(key: item.key, text: draftReply)
                                            expandedReplyKey = nil
                                            draftReply = ""
                                        }
                                        .buttonStyle(WhitePrimaryPillStyle())
                                    }
                                    .padding(.leading, 50)
                                }
                            }
                            .padding(14)
                            .background(
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .fill(Color.white.opacity(0.08))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                                            .stroke(Color.white.opacity(0.11), lineWidth: 1)
                                    )
                            )
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 26)
    }

    @ViewBuilder
    private func notifIcon(for item: NotificationPostedEvent) -> some View {
        if let b64 = item.iconPngBase64,
           let data = Data(base64Encoded: b64),
           let img = NSImage(data: data) {
            Image(nsImage: img)
                .resizable()
                .scaledToFit()
                .frame(width: 38, height: 38)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        } else {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(LinearGradient(colors: [.indigo, .cyan], startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 38, height: 38)
                .overlay(Text(String(item.appName.prefix(2)).uppercased()).font(.caption.bold()))
        }
    }

    private func relativeTime(_ tsMs: Int64) -> String {
        let delta = max(0, Int(Date().timeIntervalSince1970 - Double(tsMs) / 1000.0))
        if delta < 60 { return "now" }
        if delta < 3600 { return "\(delta / 60)m" }
        return "\(delta / 3600)h"
    }
}

// MARK: - Mac -> Android External Monitor Stage

private struct MonitorStageView: View {
    @ObservedObject var macDisplay: MacDisplayStreamer

    private var isExtendActive: Bool {
        macDisplay.isStreaming && macDisplay.activeMode == .extend
    }

    private func isMirrorActive(_ index: Int) -> Bool {
        macDisplay.isStreaming && macDisplay.activeMode == .mirror && macDisplay.activeDisplayIndex == index
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Monitor")
                        .font(.system(size: 28, weight: .bold, design: .rounded))
                    Text("Use your Android phone as an extended display or interactive mirror (D1 / D2).")
                        .font(.system(size: 13))
                        .foregroundColor(.white.opacity(0.65))
                }
                Spacer()
                if macDisplay.isStreaming {
                    Button {
                        Task { await macDisplay.stop() }
                    } label: {
                        Label("Stop Display", systemImage: "stop.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Color.red.opacity(0.85))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            if !macDisplay.screenRecordingGranted {
                HStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title2)
                        .foregroundColor(.orange)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Screen Recording Permission Required")
                            .font(.system(size: 14, weight: .semibold))
                        Text("Enable Jync in System Settings → Privacy & Security → Screen Recording, then restart Jync.")
                            .font(.system(size: 12))
                            .foregroundColor(.white.opacity(0.72))
                    }
                    Spacer()
                    Button("Grant Access") {
                        macDisplay.openScreenRecordingSettings()
                    }
                    .buttonStyle(WhitePrimaryPillStyle())
                }
                .padding(16)
                .background(Color.orange.opacity(0.14))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.orange.opacity(0.38), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 16))
            }

            // Mode Switcher Bar (properly highlights ONLY the active mode!)
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Circle()
                        .fill(macDisplay.isStreaming ? Color.green : Color.white.opacity(0.35))
                        .frame(width: 9, height: 9)
                    Text(macDisplay.statusMessage)
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                    if macDisplay.isStreaming {
                        Text("\(macDisplay.activeWidth)×\(macDisplay.activeHeight) · \(macDisplay.activeFPS)fps")
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundColor(.cyan)
                    }
                }

                if let err = macDisplay.lastError, !err.isEmpty {
                    Text(err)
                        .font(.system(size: 12))
                        .foregroundColor(.pink)
                }

                HStack(spacing: 10) {
                    Button {
                        Task { await macDisplay.start(mode: .extend) }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isExtendActive ? "checkmark.circle.fill" : "rectangle.badge.plus")
                            Text("Extend (Jync Display)")
                        }
                    }
                    .buttonStyle(MonitorModePillStyle(isActive: isExtendActive))

                    ForEach(macDisplay.availableDisplays) { disp in
                        let active = isMirrorActive(disp.index)
                        Button {
                            Task { await macDisplay.start(mode: .mirror, displayIndex: disp.index) }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: active ? "checkmark.circle.fill" : "display")
                                Text("Mirror D\(disp.index) · \(disp.name)")
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(MonitorModePillStyle(isActive: active))
                    }
                }
            }
            .padding(16)
            .background(Color.white.opacity(0.07))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.white.opacity(0.12), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 18))

            // Interactive Multi-Monitor Arrangement + Live Preview Canvas
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label(
                        macDisplay.isStreaming ? "Live Arrangement & Preview" : "Display Arrangement",
                        systemImage: macDisplay.isStreaming ? "dot.radiowaves.left.and.right" : "rectangle.3.group"
                    )
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(macDisplay.isStreaming ? .cyan : .white.opacity(0.75))

                    Spacer()

                    Text("Drag any monitor to rearrange · Click to mirror")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.48))

                    if macDisplay.isStreaming {
                        Text(macDisplay.activeMode == .extend ? "EXTEND · Jync" : "MIRROR · D\(macDisplay.activeDisplayIndex ?? 1)")
                            .font(.system(size: 10, weight: .bold).monospaced())
                            .foregroundColor(.white.opacity(0.90))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.cyan.opacity(0.20))
                            .clipShape(Capsule())
                    }
                }

                MonitorArrangementCanvasView(macDisplay: macDisplay)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.white.opacity(0.05))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.white.opacity(0.10), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 18))
        }
        .padding(28)
        .onAppear { macDisplay.setPreviewEnabled(true) }
        .onDisappear { macDisplay.setPreviewEnabled(false) }
    }
}

private struct MonitorArrangementCanvasView: View {
    @ObservedObject var macDisplay: MacDisplayStreamer
    @State private var draggingID: CGDirectDisplayID?
    @State private var dragTranslation: CGSize = .zero

    private func isActivelyStreamed(_ item: ArrangedDisplayItem) -> Bool {
        guard macDisplay.isStreaming else { return false }
        if macDisplay.activeMode == .extend {
            return item.isVirtual
        }
        return !item.isVirtual && item.physicalIndex == macDisplay.activeDisplayIndex
    }

    var body: some View {
        GeometryReader { geo in
            let displays = macDisplay.arrangedDisplays
            let layout = computeLayout(displays: displays, canvasSize: geo.size)

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.black.opacity(0.50))

                // Subtle alignment dot grid
                Canvas { ctx, size in
                    let step: CGFloat = 22
                    var x = step
                    while x < size.width {
                        var y = step
                        while y < size.height {
                            ctx.fill(
                                Path(ellipseIn: CGRect(x: x - 0.8, y: y - 0.8, width: 1.6, height: 1.6)),
                                with: .color(Color.white.opacity(0.07))
                            )
                            y += step
                        }
                        x += step
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .allowsHitTesting(false)

                ForEach(displays) { item in
                    let isDragging = (draggingID == item.displayID)
                    let isLive = isActivelyStreamed(item)
                    let rect = layout.rect(for: item.bounds)
                    let offsetX = isDragging ? dragTranslation.width : 0
                    let offsetY = isDragging ? dragTranslation.height : 0

                    MonitorArrangementTile(
                        item: item,
                        isLive: isLive,
                        isDragging: isDragging,
                        previewImage: isLive ? macDisplay.previewImage : nil
                    )
                    .frame(width: max(60, rect.width), height: max(42, rect.height))
                    .position(x: rect.midX + offsetX, y: rect.midY + offsetY)
                    .zIndex(isDragging ? 20 : (isLive ? 10 : 1))
                    .gesture(
                        DragGesture(minimumDistance: 6)
                            .onChanged { value in
                                draggingID = item.displayID
                                dragTranslation = value.translation
                            }
                            .onEnded { value in
                                let dxCG = value.translation.width / max(layout.scale, 0.001)
                                let dyCG = value.translation.height / max(layout.scale, 0.001)
                                let proposed = CGPoint(
                                    x: item.bounds.origin.x + dxCG,
                                    y: item.bounds.origin.y + dyCG
                                )
                                draggingID = nil
                                dragTranslation = .zero
                                macDisplay.rearrangeDisplay(displayID: item.displayID, toProposedOrigin: proposed)
                            }
                    )
                    .onTapGesture {
                        if item.isVirtual {
                            Task { await macDisplay.start(mode: .extend) }
                        } else if let idx = item.physicalIndex {
                            Task { await macDisplay.start(mode: .mirror, displayIndex: idx) }
                        }
                    }
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.12), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private struct CanvasLayout {
        let scale: CGFloat
        let unionOrigin: CGPoint
        let offset: CGPoint

        func rect(for cgBounds: CGRect) -> CGRect {
            CGRect(
                x: offset.x + (cgBounds.origin.x - unionOrigin.x) * scale,
                y: offset.y + (cgBounds.origin.y - unionOrigin.y) * scale,
                width: cgBounds.width * scale,
                height: cgBounds.height * scale
            )
        }
    }

    private func computeLayout(displays: [ArrangedDisplayItem], canvasSize: CGSize) -> CanvasLayout {
        guard let first = displays.first else {
            return CanvasLayout(scale: 0.1, unionOrigin: .zero, offset: .zero)
        }
        var union = first.bounds
        for d in displays.dropFirst() {
            union = union.union(d.bounds)
        }
        // Leave generous room around displays so users can freely drag a monitor above/below/left/right
        let padX: CGFloat = 56
        let padY: CGFloat = 44
        let availW = max(80, canvasSize.width - padX * 2)
        let availH = max(60, canvasSize.height - padY * 2)
        let rawScale = min(availW / max(1, union.width), availH / max(1, union.height))
        let scale = min(rawScale, 0.18)
        let renderedW = union.width * scale
        let renderedH = union.height * scale
        let offset = CGPoint(
            x: (canvasSize.width - renderedW) * 0.5,
            y: (canvasSize.height - renderedH) * 0.5
        )
        return CanvasLayout(scale: scale, unionOrigin: union.origin, offset: offset)
    }
}

private struct MonitorArrangementTile: View {
    let item: ArrangedDisplayItem
    let isLive: Bool
    let isDragging: Bool
    let previewImage: CGImage?

    private var accent: Color {
        if isLive { return .cyan }
        if item.isVirtual { return Color(red: 0.65, green: 0.55, blue: 0.98) }
        return Color.white.opacity(0.28)
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(red: 0.05, green: 0.06, blue: 0.09))

            if let img = previewImage, isLive {
                Image(decorative: img, scale: 1.0)
                    .resizable()
                    .scaledToFill()
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .padding(2)
            }

            // macOS top menu-bar strip indicator on the primary display
            if item.isMain && previewImage == nil {
                VStack {
                    Rectangle()
                        .fill(Color.white.opacity(0.22))
                        .frame(height: 5)
                    Spacer()
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            // Clean center / corner badge
            if isLive && previewImage != nil {
                VStack {
                    HStack {
                        HStack(spacing: 4) {
                            Circle().fill(Color.green).frame(width: 6, height: 6)
                            Text(item.label)
                                .font(.system(size: 10, weight: .bold).monospaced())
                                .foregroundColor(.white)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.68))
                        .clipShape(Capsule())
                        Spacer()
                    }
                    .padding(6)
                    Spacer()
                }
            } else {
                VStack(spacing: 3) {
                    Text(item.label)
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundColor(isLive ? .cyan : .white.opacity(0.90))
                    Text("\(Int(item.bounds.width))×\(Int(item.bounds.height))")
                        .font(.system(size: 9.5).monospaced())
                        .foregroundColor(.white.opacity(0.50))
                    if item.isVirtual {
                        Text("VIRTUAL")
                            .font(.system(size: 8.5, weight: .bold).monospaced())
                            .foregroundColor(Color(red: 0.72, green: 0.65, blue: 1.0))
                    }
                }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(
                    isDragging ? Color.white : accent,
                    lineWidth: isDragging ? 2.5 : (isLive ? 2.0 : 1.2)
                )
        )
        .shadow(color: isLive ? Color.cyan.opacity(0.32) : .black.opacity(0.5), radius: isDragging ? 14 : (isLive ? 10 : 4))
        .scaleEffect(isDragging ? 1.03 : 1.0)
        .animation(.easeOut(duration: 0.12), value: isDragging)
    }
}

private struct MonitorModePillStyle: ButtonStyle {
    let isActive: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: isActive ? .bold : .medium))
            .foregroundColor(isActive ? .black : .white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(
                isActive
                    ? Color.cyan.opacity(configuration.isPressed ? 0.80 : 0.96)
                    : Color.white.opacity(configuration.isPressed ? 0.22 : 0.10)
            )
            .overlay(
                Capsule().stroke(
                    isActive ? Color.cyan : Color.white.opacity(0.16),
                    lineWidth: 1
                )
            )
            .clipShape(Capsule())
    }
}

// MARK: - Airy Pill Control Styles

private struct SoftPillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Color.white.opacity(configuration.isPressed ? 0.22 : 0.11))
            .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 1))
            .clipShape(Capsule())
    }
}

private struct WhitePrimaryPillStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .bold))
            .foregroundColor(.black)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color.white.opacity(configuration.isPressed ? 0.80 : 0.96))
            .clipShape(Capsule())
    }
}

private struct CapsuleToggleStyle: ButtonStyle {
    let active: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: active ? .semibold : .medium))
            .foregroundColor(active ? .white : .white.opacity(0.60))
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(active ? Color.white.opacity(0.20) : Color.clear)
            .clipShape(Capsule())
    }
}

private struct PillFieldStyle: TextFieldStyle {
    var centered: Bool = false
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .textFieldStyle(.plain)
            .font(.system(size: 12).monospaced())
            .multilineTextAlignment(centered ? .center : .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.10))
            .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 1))
            .clipShape(Capsule())
    }
}
