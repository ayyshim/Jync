import SwiftUI
import AppKit
import Multiplexer
import ADBManager
import WindowManager
import NotificationBridge
import CameraExtension
import RemoteInputInjector

struct JyncMenuBarView: View {
    @ObservedObject var coordinator: JyncCoordinator
    let openDashboard: () -> Void

    var body: some View {
        MenuBarContentView(
            coordinator: coordinator,
            adb: coordinator.adb,
            windows: coordinator.windows,
            notifications: coordinator.notifications,
            camera: coordinator.camera,
            remoteInput: coordinator.remoteInput,
            openDashboard: openDashboard
        )
    }
}

private struct MenuBarContentView: View {
    @ObservedObject var coordinator: JyncCoordinator
    @ObservedObject var adb: ADBConnectionManager
    @ObservedObject var windows: AndroidWindowManager
    @ObservedObject var notifications: NotificationBridge
    @ObservedObject var camera: ContinuityCameraController
    @ObservedObject var remoteInput: RemoteInputInjector
    let openDashboard: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 9, height: 9)
                VStack(alignment: .leading, spacing: 2) {
                    Text(adb.activeDevice?.displayName ?? coordinator.peerDeviceName)
                        .font(.headline)
                    Text(statusSubtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                if let rtt = coordinator.rttMs, adb.muxState == .connected {
                    Text("\(rtt) ms")
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.16))
                        .clipShape(Capsule())
                }
            }

            Divider()

            VStack(spacing: 6) {
                Button {
                    windows.toggleLauncher()
                } label: {
                    Label("Android App Launcher", systemImage: "square.grid.2x2")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderedProminent)
                .disabled(adb.muxState != .connected)

                HStack(spacing: 8) {
                    Button {
                        windows.openFullPhoneMirror()
                    } label: {
                        Label("Mirror Phone", systemImage: "iphone")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(adb.muxState != .connected)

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
                Toggle("Two-Way Notifications", isOn: $notifications.isEnabled)
                Toggle("Wireless Trackpad & Keys", isOn: $remoteInput.isEnabled)

                HStack {
                    Label("Continuity Camera", systemImage: "video")
                    Spacer()
                    Button(camera.isStreaming ? "Stop" : "Start") {
                        if camera.isStreaming {
                            camera.stopCamera()
                        } else {
                            camera.startCamera()
                        }
                    }
                    .controlSize(.small)
                    .disabled(adb.muxState != .connected && !camera.isStreaming)
                }
            }
            .font(.subheadline)

            Divider()

            HStack {
                Button("Refresh Devices") {
                    Task { await adb.refreshDevices(autoConnect: true) }
                }
                .buttonStyle(.link)
                .font(.caption)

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
        switch adb.muxState {
        case .connected: return .green
        case .connecting: return .orange
        case .disconnected: return .gray
        case .failed: return .red
        }
    }

    private var statusSubtitle: String {
        switch adb.muxState {
        case .connected: return "Multiplexed ADB tunnel active"
        case .connecting: return "Connecting to 127.0.0.1:\(adb.localMuxPort)…"
        case .disconnected: return "Ready to pair or connect"
        case .failed(let msg): return msg
        }
    }
}
