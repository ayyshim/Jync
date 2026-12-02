import SwiftUI
import Multiplexer
import ADBManager
import StreamDecoder
import CameraExtension
import RemoteInputInjector

struct DashboardView: View {
    @ObservedObject var coordinator: JyncCoordinator
    @State private var pairHost: String = ""
    @State private var pairPort: String = ""
    @State private var pairCode: String = ""
    @State private var connectHost: String = ""
    @State private var connectPort: String = ""
    @State private var statusBanner: String = ""

    var body: some View {
        TabView {
            pairingTab
                .tabItem { Label("Wireless ADB", systemImage: "wifi") }

            cameraStudioTab
                .tabItem { Label("Continuity Camera", systemImage: "video.fill") }

            trackpadPermissionsTab
                .tabItem { Label("Trackpad & Setup", systemImage: "hand.point.up.left.fill") }
        }
        .frame(minWidth: 680, minHeight: 460)
        .padding(16)
    }

    // MARK: - Tab 1: Wireless ADB Discovery & Pairing

    private var pairingTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Wireless ADB & Multiplexed Tunnel")
                        .font(.title3.bold())
                    Text(coordinator.adb.lastLogMessage)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("Refresh") {
                    Task { await coordinator.adb.refreshDevices() }
                }
            }

            GroupBox("Connected ADB Devices (USB or Wireless)") {
                if coordinator.adb.devices.isEmpty {
                    Text("No devices reported by `adb devices` yet. Connect over USB or pair via Wireless Debugging below.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    VStack(spacing: 6) {
                        ForEach(coordinator.adb.devices) { device in
                            HStack {
                                Circle()
                                    .fill(device.isOnline ? Color.green : Color.orange)
                                    .frame(width: 8, height: 8)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(device.displayName).font(.subheadline.weight(.medium))
                                    Text("\(device.serial) · \(device.state)")
                                        .font(.caption.monospaced())
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                Button("Connect Tunnel") {
                                    Task {
                                        do {
                                            try await coordinator.adb.establishTunnel(for: device)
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
                            .padding(.vertical, 3)
                        }
                    }
                    .padding(6)
                }
            }

            GroupBox("Discovered via mDNS (Android 11+ Wireless Debugging)") {
                if coordinator.adb.discoveredServices.isEmpty {
                    Text("Enable Developer Options → Wireless debugging on Android to auto-discover devices on Wi-Fi.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    VStack(spacing: 6) {
                        ForEach(coordinator.adb.discoveredServices) { service in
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
                                } else {
                                    Button("Connect") {
                                        Task {
                                            do {
                                                try await coordinator.adb.connectAndEstablishTunnel(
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

            HStack(alignment: .top, spacing: 12) {
                GroupBox("Pair New Device (adb pair)") {
                    VStack(spacing: 8) {
                        TextField("IP Address (e.g. 192.168.1.42)", text: $pairHost)
                        HStack {
                            TextField("Pairing Port", text: $pairPort)
                            TextField("6-digit Code", text: $pairCode)
                        }
                        Button("Pair Device") {
                            guard let p = Int(pairPort) else { return }
                            Task {
                                do {
                                    statusBanner = try await coordinator.adb.pair(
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

                GroupBox("Connect & Establish Tunnel") {
                    VStack(spacing: 8) {
                        TextField("IP Address", text: $connectHost)
                        TextField("Connect Port", text: $connectPort)
                        Button("Connect & Start Mux") {
                            guard let p = Int(connectPort) else { return }
                            Task {
                                do {
                                    try await coordinator.adb.connectAndEstablishTunnel(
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

    // MARK: - Tab 2: Continuity Camera Studio (CMIOExtension)

    private var cameraStudioTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Android Continuity Camera (CoreMediaIO)")
                        .font(.title3.bold())
                    Text(coordinator.camera.installer.statusText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("Install Virtual Webcam Extension") {
                    coordinator.camera.installer.activateExtension()
                }
                .buttonStyle(.bordered)
            }

            MetalVideoSurface(videoView: coordinator.camera.previewView)
                .frame(maxWidth: .infinity, minHeight: 240, maxHeight: 280)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.primary.opacity(0.15), lineWidth: 1)
                )

            HStack(spacing: 10) {
                Button(coordinator.camera.isStreaming ? "Stop Stream" : "Start Camera Stream") {
                    if coordinator.camera.isStreaming {
                        coordinator.camera.stopCamera()
                    } else {
                        coordinator.camera.startCamera()
                    }
                }
                .buttonStyle(.borderedProminent)

                Picker("Lens", selection: Binding(
                    get: { coordinator.camera.lens },
                    set: { coordinator.camera.setLens($0) }
                )) {
                    Text("Rear").tag(CameraLens.rear)
                    Text("Front").tag(CameraLens.front)
                }
                .pickerStyle(.segmented)
                .frame(width: 160)

                Button(coordinator.camera.torchEnabled ? "Torch: On" : "Torch: Off") {
                    coordinator.camera.toggleTorch()
                }
                .disabled(coordinator.camera.lens == .front)

                Button(coordinator.camera.isPaused ? "Resume" : "Pause") {
                    coordinator.camera.togglePause()
                }

                Spacer()

                Menu("\(coordinator.camera.height)p · \(coordinator.camera.fps)fps") {
                    Button("1080p @ 30fps") { coordinator.camera.setProfile(width: 1920, height: 1080, fps: 30) }
                    Button("1080p @ 60fps") { coordinator.camera.setProfile(width: 1920, height: 1080, fps: 60) }
                    Button("720p @ 30fps") { coordinator.camera.setProfile(width: 1280, height: 720, fps: 30) }
                }
            }
            Spacer()
        }
    }

    // MARK: - Tab 3: Wireless Trackpad & Permissions

    private var trackpadPermissionsTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Wireless Mac Trackpad, Keyboard & Permissions")
                .font(.title3.bold())

            GroupBox("macOS Accessibility (Required for CGEvent Trackpad & Keyboard)") {
                HStack {
                    Label(
                        coordinator.remoteInput.accessibilityGranted
                            ? "Accessibility permission granted"
                            : "Accessibility permission required for cursor & keyboard control",
                        systemImage: coordinator.remoteInput.accessibilityGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .foregroundColor(coordinator.remoteInput.accessibilityGranted ? .green : .orange)
                    Spacer()
                    Button("Grant / Check Permission") {
                        coordinator.remoteInput.refreshPermission(prompt: true)
                    }
                }
                .padding(6)
            }

            GroupBox("Trackpad Tuning") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Enable Remote Mouse & Keyboard Input from Android", isOn: Binding(
                        get: { coordinator.remoteInput.isEnabled },
                        set: { coordinator.remoteInput.isEnabled = $0 }
                    ))
                    HStack {
                        Text("Pointer Sensitivity")
                        Slider(value: Binding(
                            get: { coordinator.remoteInput.pointerSensitivity },
                            set: { coordinator.remoteInput.pointerSensitivity = $0 }
                        ), in: 0.5...3.0, step: 0.1)
                        Text(String(format: "%.1fx", coordinator.remoteInput.pointerSensitivity))
                            .font(.caption.monospacedDigit())
                    }
                }
                .padding(6)
            }

            GroupBox("Notification Center Sync") {
                HStack {
                    Text("\(coordinator.notifications.activeNotifications.count) active synced notifications")
                    Spacer()
                    Button("Request Notification Permission") {
                        coordinator.notifications.requestAuthorization()
                    }
                }
                .padding(6)
            }

            Spacer()
        }
    }
}
