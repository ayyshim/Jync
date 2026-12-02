import SwiftUI
import Combine
import Multiplexer
import ADBManager
import StreamDecoder
import WindowManager
import NotificationBridge
import CameraExtension
import RemoteInputInjector

struct DashboardView: View {
    @ObservedObject var coordinator: JyncCoordinator

    var body: some View {
        TabView {
            WirelessADBTab(
                coordinator: coordinator,
                adb: coordinator.adb,
                windows: coordinator.windows
            )
            .tabItem { Label("Wireless ADB", systemImage: "wifi") }

            CameraStudioTab(
                adb: coordinator.adb,
                camera: coordinator.camera,
                installer: coordinator.camera.installer
            )
            .tabItem { Label("Continuity Camera", systemImage: "video.fill") }

            TrackpadSetupTab(
                remoteInput: coordinator.remoteInput,
                notifications: coordinator.notifications
            )
            .tabItem { Label("Trackpad & Setup", systemImage: "hand.point.up.left.fill") }
        }
        .frame(minWidth: 700, minHeight: 500)
        .padding(16)
    }
}

// MARK: - Tab 1: Wireless ADB & Connected Devices

private struct WirelessADBTab: View {
    @ObservedObject var coordinator: JyncCoordinator
    @ObservedObject var adb: ADBConnectionManager
    @ObservedObject var windows: AndroidWindowManager

    @State private var pairHost: String = ""
    @State private var pairPort: String = ""
    @State private var pairCode: String = ""
    @State private var connectHost: String = ""
    @State private var connectPort: String = ""
    @State private var statusBanner: String = ""

    private var uniqueDevices: [ADBDevice] {
        // Hide duplicate mDNS transport rows when an explicit IP:port entry for the same model is online.
        let ipOnlineModels = Set(
            adb.devices
                .filter { $0.isOnline && !$0.serial.contains("._adb-tls-") }
                .compactMap(\.model)
        )
        return adb.devices.filter { device in
            if device.serial.contains("._adb-tls-"), let model = device.model, ipOnlineModels.contains(model) {
                return false
            }
            return true
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Live Connection Status Header
                HStack(spacing: 12) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 10, height: 10)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text(headerTitle)
                                .font(.title3.bold())
                            if let rtt = coordinator.rttMs, adb.muxState == .connected {
                                Text("\(rtt) ms")
                                    .font(.caption.monospacedDigit())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.green.opacity(0.18))
                                    .clipShape(Capsule())
                            }
                        }
                        Text(adb.lastLogMessage)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    if adb.muxState == .connected {
                        Button("App Launcher") {
                            windows.toggleLauncher()
                        }
                        .buttonStyle(.borderedProminent)
                        Button("Mirror Screen") {
                            windows.openFullPhoneMirror()
                        }
                        .buttonStyle(.bordered)
                    }
                    Button("Refresh") {
                        Task { await adb.refreshDevices(autoConnect: true) }
                    }
                }

                // Connected ADB Devices (USB or Wireless)
                GroupBox("ADB Devices") {
                    if uniqueDevices.isEmpty {
                        Text("No devices reported by `adb devices` yet. Connect over USB or pair via Wireless Debugging below.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        VStack(spacing: 8) {
                            ForEach(uniqueDevices) { device in
                                let isActive = (adb.activeDevice?.serial == device.serial)
                                let isConnected = isActive && adb.muxState == .connected
                                let isConnecting = isActive && adb.muxState == .connecting

                                HStack {
                                    Circle()
                                        .fill(isConnected ? Color.green : (device.isOnline ? Color.blue : Color.orange))
                                        .frame(width: 8, height: 8)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(device.displayName).font(.subheadline.weight(.medium))
                                        Text("\(device.serial) · \(device.state)")
                                            .font(.caption.monospaced())
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()

                                    if isConnected {
                                        Label("Connected", systemImage: "checkmark.circle.fill")
                                            .font(.caption.weight(.semibold))
                                            .foregroundColor(.green)
                                        Button("Disconnect") {
                                            adb.disconnect()
                                            statusBanner = "Disconnected from \(device.displayName)"
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    } else if isConnecting {
                                        ProgressView()
                                            .controlSize(.small)
                                        Text("Connecting…")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    } else {
                                        Button("Connect Tunnel") {
                                            Task {
                                                do {
                                                    try await adb.establishTunnel(for: device)
                                                    statusBanner = "Tunnel active for \(device.displayName)"
                                                } catch {
                                                    statusBanner = error.localizedDescription
                                                }
                                            }
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)
                                        .disabled(!device.isOnline)
                                    }
                                }
                                .padding(.vertical, 3)
                            }
                        }
                        .padding(6)
                    }
                }

                // mDNS Discovered Wireless Debugging Services
                GroupBox("Discovered via mDNS (Android 11+ Wireless Debugging)") {
                    if adb.discoveredServices.isEmpty {
                        Text("Enable Developer Options → Wireless debugging on Android to auto-discover devices on Wi-Fi.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        VStack(spacing: 6) {
                            ForEach(adb.discoveredServices) { service in
                                let isConnectedAddr = (adb.muxState == .connected && adb.activeDevice?.serial == service.address)
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(service.name).font(.subheadline.weight(.medium))
                                        Text("\(service.address) · \(service.kind == .pairing ? "Pairing" : "Connect")")
                                            .font(.caption.monospaced())
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    if service.kind == .pairing {
                                        Button("Fill Pair") {
                                            pairHost = service.host
                                            pairPort = String(service.port)
                                        }
                                        .controlSize(.small)
                                    } else if isConnectedAddr {
                                        Label("Connected", systemImage: "checkmark.circle.fill")
                                            .font(.caption.weight(.semibold))
                                            .foregroundColor(.green)
                                    } else {
                                        Button("Connect") {
                                            Task {
                                                do {
                                                    try await adb.connectAndEstablishTunnel(
                                                        host: service.host,
                                                        port: service.port
                                                    )
                                                } catch {
                                                    statusBanner = error.localizedDescription
                                                }
                                            }
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                        .padding(6)
                    }
                }

                // Manual Pair & Connect Forms
                HStack(alignment: .top, spacing: 12) {
                    GroupBox("Pair New Device (adb pair)") {
                        VStack(spacing: 8) {
                            TextField("IP Address (e.g. 192.168.1.73)", text: $pairHost)
                            HStack {
                                TextField("Pairing Port", text: $pairPort)
                                TextField("6-digit Code", text: $pairCode)
                            }
                            Button("Pair Device") {
                                guard let p = Int(pairPort) else { return }
                                Task {
                                    do {
                                        statusBanner = try await adb.pair(
                                            host: pairHost,
                                            port: p,
                                            code: pairCode
                                        )
                                    } catch {
                                        statusBanner = error.localizedDescription
                                    }
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        .padding(6)
                    }

                    GroupBox("Manual Connect (adb connect)") {
                        VStack(spacing: 8) {
                            TextField("IP Address", text: $connectHost)
                            TextField("Connect Port", text: $connectPort)
                            Button("Connect & Start Mux") {
                                guard let p = Int(connectPort) else { return }
                                Task {
                                    do {
                                        try await adb.connectAndEstablishTunnel(
                                            host: connectHost,
                                            port: p
                                        )
                                        statusBanner = "Connected & multiplexed tunnel established"
                                    } catch {
                                        statusBanner = error.localizedDescription
                                    }
                                }
                            }
                            .buttonStyle(.bordered)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        .padding(6)
                    }
                }

                if !statusBanner.isEmpty {
                    Text(statusBanner)
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                }
            }
            .padding(.trailing, 4)
        }
    }

    private var headerTitle: String {
        switch adb.muxState {
        case .connected:
            return "Connected to \(adb.activeDevice?.displayName ?? coordinator.peerDeviceName)"
        case .connecting:
            return "Connecting to Android…"
        case .disconnected:
            return "Wireless ADB & Tunnel Manager"
        case .failed:
            return "Reconnecting Tunnel…"
        }
    }

    private var statusColor: Color {
        switch adb.muxState {
        case .connected: return .green
        case .connecting: return .orange
        case .disconnected: return .gray
        case .failed: return .red
        }
    }
}

// MARK: - Tab 2: Continuity Camera Studio

private struct CameraStudioTab: View {
    @ObservedObject var adb: ADBConnectionManager
    @ObservedObject var camera: ContinuityCameraController
    @ObservedObject var installer: CameraExtensionInstaller

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Android Continuity Camera")
                        .font(.title3.bold())
                    Text(installer.statusText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if installer.canActivateExtension {
                    Button(installer.isActive ? "Extension Active ✓" : "Install Virtual Webcam Extension") {
                        installer.activateExtension()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(installer.isActive)
                } else {
                    Label("Local Preview Mode", systemImage: "info.circle")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.secondary.opacity(0.14))
                        .clipShape(Capsule())
                }
            }

            ZStack {
                MetalVideoSurface(videoView: camera.previewView)
                    .frame(maxWidth: .infinity, minHeight: 250, maxHeight: 300)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Color.primary.opacity(0.15), lineWidth: 1)
                    )

                if !camera.isStreaming {
                    VStack(spacing: 8) {
                        Image(systemName: "video.slash")
                            .font(.system(size: 28))
                            .foregroundColor(.secondary)
                        Text(adb.muxState == .connected ? "Click \"Start Camera Stream\" to preview Android's camera live" : "Connect your Android device first")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                } else if !camera.hasReceivedFrame {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text("Starting CameraX on Android… (make sure Camera permission is granted)")
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.85))
                    }
                }
            }

            HStack(spacing: 10) {
                Button(camera.isStreaming ? "Stop Stream" : "Start Camera Stream") {
                    if camera.isStreaming {
                        camera.stopCamera()
                    } else {
                        camera.startCamera()
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(camera.isStreaming ? .red : .accentColor)
                .disabled(adb.muxState != .connected && !camera.isStreaming)

                Picker("Lens", selection: Binding(
                    get: { camera.lens },
                    set: { camera.setLens($0) }
                )) {
                    Text("Rear").tag(CameraLens.rear)
                    Text("Front").tag(CameraLens.front)
                }
                .pickerStyle(.segmented)
                .frame(width: 150)

                Button {
                    camera.toggleTorch()
                } label: {
                    Label(camera.torchEnabled ? "Torch On" : "Torch Off", systemImage: camera.torchEnabled ? "flashlight.on.fill" : "flashlight.off.fill")
                }
                .buttonStyle(.bordered)
                .tint(camera.torchEnabled ? .yellow : .secondary)
                .disabled(camera.lens == .front)

                Button(camera.isPaused ? "Resume" : "Pause") {
                    camera.togglePause()
                }
                .buttonStyle(.bordered)
                .disabled(!camera.isStreaming)

                Spacer()

                Menu("\(camera.height)p · \(camera.fps)fps") {
                    Button("1080p @ 30fps") { camera.setProfile(width: 1920, height: 1080, fps: 30) }
                    Button("1080p @ 60fps") { camera.setProfile(width: 1920, height: 1080, fps: 60) }
                    Button("720p @ 30fps") { camera.setProfile(width: 1280, height: 720, fps: 30) }
                }
            }

            Spacer()
        }
        .onAppear {
            installer.evaluateBundleEnvironment()
        }
    }
}

// MARK: - Tab 3: Wireless Trackpad & Permissions

private struct TrackpadSetupTab: View {
    @ObservedObject var remoteInput: RemoteInputInjector
    @ObservedObject var notifications: NotificationBridge

    private let permissionTimer = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Wireless Mac Trackpad, Keyboard & Permissions")
                .font(.title3.bold())

            GroupBox("macOS Accessibility (Required for CGEvent Trackpad & Keyboard)") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label(
                            remoteInput.accessibilityGranted
                                ? "Accessibility permission granted"
                                : "Accessibility permission not active for this build",
                            systemImage: remoteInput.accessibilityGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                        )
                        .foregroundColor(remoteInput.accessibilityGranted ? .green : .orange)
                        Spacer()
                        if !remoteInput.accessibilityGranted {
                            Button("Open Accessibility Settings") {
                                remoteInput.openAccessibilitySettings()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                        Button("Re-check") {
                            remoteInput.refreshPermission(prompt: false)
                        }
                        .controlSize(.small)
                    }

                    if !remoteInput.accessibilityGranted {
                        Text("Tip: Local ad-hoc builds (`build-app.sh`) get a new code signature on each rebuild. If Jync is already checked in System Settings → Privacy & Security → Accessibility, select Jync, click “−” to remove the stale entry, then click “+” to add `app/dist/Jync.app` again.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(6)
            }

            GroupBox("Trackpad Tuning") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Enable Remote Mouse & Keyboard Input from Android", isOn: $remoteInput.isEnabled)
                    HStack {
                        Text("Pointer Sensitivity")
                        Slider(value: $remoteInput.pointerSensitivity, in: 0.5...3.0, step: 0.1)
                        Text(String(format: "%.1fx", remoteInput.pointerSensitivity))
                            .font(.caption.monospacedDigit())
                    }
                }
                .padding(6)
            }

            GroupBox("Notification Center Sync") {
                HStack {
                    Toggle("Sync Android Notifications", isOn: $notifications.isEnabled)
                    Spacer()
                    Text("\(notifications.activeNotifications.count) active")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Button("Request Permission") {
                        notifications.requestAuthorization()
                    }
                    .controlSize(.small)
                }
                .padding(6)
            }

            Spacer()
        }
        .onAppear {
            remoteInput.refreshPermission(prompt: false)
        }
        .onReceive(permissionTimer) { _ in
            remoteInput.refreshPermission(prompt: false)
        }
    }
}
