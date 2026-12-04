import SwiftUI
import AppKit
import Multiplexer
import ADBManager
import WindowManager
import NotificationBridge
import CameraExtension
import RemoteInputInjector
import MacDisplayHost

struct JyncMenuBarView: View {
    @ObservedObject var coordinator: JyncCoordinator
    let openDashboard: () -> Void

    var body: some View {
        MenuBarContentView(
            coordinator: coordinator,
            adbInstaller: coordinator.adbInstaller,
            adb: coordinator.adb,
            windows: coordinator.windows,
            deck: coordinator.deck,
            notifications: coordinator.notifications,
            camera: coordinator.camera,
            remoteInput: coordinator.remoteInput,
            macDisplay: coordinator.macDisplay,
            openDashboard: openDashboard
        )
    }
}

private struct MenuBarContentView: View {
    @ObservedObject var coordinator: JyncCoordinator
    @ObservedObject var adbInstaller: ADBInstaller
    @ObservedObject var adb: ADBConnectionManager
    @ObservedObject var windows: AndroidWindowManager
    @ObservedObject var deck: MacDeckManager
    @ObservedObject var notifications: NotificationBridge
    @ObservedObject var camera: ContinuityCameraController
    @ObservedObject var remoteInput: RemoteInputInjector
    @ObservedObject var macDisplay: MacDisplayStreamer
    let openDashboard: () -> Void

    private let accentCyan = Color(red: 0.22, green: 0.74, blue: 0.97)

    private var isUnlocked: Bool {
        adbInstaller.isInstalled && adb.muxState == .connected
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                JyncButterflyLogo(size: 32, showTile: true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(adbInstaller.isInstalled ? (adb.activeDevice?.displayName ?? coordinator.peerDeviceName) : "ADB Not Installed")
                        .font(.system(size: 13, weight: .semibold))
                    HStack(spacing: 5) {
                        Circle().fill(statusColor).frame(width: 7, height: 7)
                        Text(statusSubtitle)
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                }
                Spacer()
                if let rtt = coordinator.rttMs, isUnlocked {
                    Text("\(rtt) ms")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundColor(.green)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.15))
                        .clipShape(Capsule())
                }
            }

            Divider()

            VStack(spacing: 7) {
                Button {
                    windows.toggleLauncher()
                } label: {
                    HStack {
                        Label("Android App Launcher", systemImage: "square.grid.2x2")
                        Spacer()
                        Text("⌘⇧J").font(.caption.monospaced()).opacity(0.7)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(accentCyan)
                .disabled(!isUnlocked)

                HStack(spacing: 8) {
                    Button {
                        windows.openFullPhoneMirror()
                    } label: {
                        Label("Mirror", systemImage: "iphone")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!isUnlocked)

                    Button {
                        openDashboard()
                        NSApp.activate(ignoringOtherApps: true)
                    } label: {
                        Label("Control Center", systemImage: "slider.horizontal.3")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }

            Divider()

            VStack(spacing: 8) {
                HStack {
                    Label("Mac Deck Apps", systemImage: "rectangle.grid.3x2.fill")
                    Spacer()
                    Text("\(deck.allowedBundleIDs.count) pinned")
                        .foregroundColor(.secondary)
                }

                Toggle("Two-Way Notifications", isOn: $notifications.isEnabled)
                    .disabled(!isUnlocked)
                Toggle("Wireless Mac Trackpad", isOn: $remoteInput.isEnabled)
                    .disabled(!isUnlocked)

                HStack {
                    Label(macDisplay.isStreaming ? "Mac Monitor (Live)" : "Mac Monitor", systemImage: "display.2")
                    Spacer()
                    Button(macDisplay.isStreaming ? "Stop" : "Extend") {
                        Task {
                            if macDisplay.isStreaming {
                                await macDisplay.stop()
                            } else {
                                await macDisplay.start(mode: .extend)
                            }
                        }
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .tint(macDisplay.isStreaming ? .red : accentCyan)
                    .disabled(!isUnlocked && !macDisplay.isStreaming)
                }

                HStack {
                    Label("Continuity Camera", systemImage: "video.fill")
                    Spacer()
                    Button(camera.isStreaming ? "Stop" : "Start") {
                        if camera.isStreaming { camera.stopCamera() }
                        else { camera.startCamera() }
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .tint(camera.isStreaming ? .red : accentCyan)
                    .disabled(!isUnlocked && !camera.isStreaming)
                }
            }
            .font(.system(size: 12))

            Divider()

            HStack {
                Button("Refresh") {
                    Task { await adb.refreshDevices(autoConnect: true) }
                }
                .buttonStyle(.link)
                .font(.caption)
                .disabled(!adbInstaller.isInstalled)

                Spacer()

                Button("Quit Jync") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.link)
                .font(.caption)
            }
        }
        .padding(14)
        .frame(width: 310)
    }

    private var statusColor: Color {
        if !adbInstaller.isInstalled { return .orange }
        switch adb.muxState {
        case .connected: return .green
        case .connecting: return .orange
        case .disconnected: return .secondary
        case .failed: return .red
        }
    }

    private var statusSubtitle: String {
        if !adbInstaller.isInstalled { return "Open Control Center to install ADB" }
        switch adb.muxState {
        case .connected: return "Connected"
        case .connecting: return "Connecting…"
        case .disconnected: return "Disconnected · Features locked"
        case .failed: return "Reconnecting…"
        }
    }
}
