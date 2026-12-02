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
        VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack(spacing: 10) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 9, height: 9)
                VStack(alignment: .leading, spacing: 2) {
                    Text(coordinator.adb.activeDevice?.displayName ?? coordinator.peerDeviceName)
                        .font(.headline)
                    Text(statusSubtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                if let rtt = coordinator.rttMs, coordinator.adb.muxState == .connected {
                    Text("\(rtt) ms")
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.16))
                        .clipShape(Capsule())
                }
            }

            Divider()

            // Quick Actions
            VStack(spacing: 6) {
                Button {
                    coordinator.windows.toggleLauncher()
                } label: {
                    Label("Android App Launcher", systemImage: "square.grid.2x2")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderedProminent)

                HStack(spacing: 8) {
                    Button {
                        coordinator.windows.openFullPhoneMirror()
                    } label: {
                        Label("Mirror Phone", systemImage: "iphone")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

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

            // Feature Toggles
            VStack(spacing: 8) {
                Toggle("Two-Way Notifications", isOn: Binding(
                    get: { coordinator.notifications.isEnabled },
                    set: { coordinator.notifications.isEnabled = $0 }
                ))
                Toggle("Wireless Trackpad & Keys", isOn: Binding(
                    get: { coordinator.remoteInput.isEnabled },
                    set: { coordinator.remoteInput.isEnabled = $0 }
                ))

                HStack {
                    Label("Continuity Camera", systemImage: "video")
                    Spacer()
                    Button(coordinator.camera.isStreaming ? "Stop" : "Start") {
                        if coordinator.camera.isStreaming {
                            coordinator.camera.stopCamera()
                        } else {
                            coordinator.camera.startCamera()
                        }
                    }
                    .controlSize(.small)
                }
            }
            .font(.subheadline)

            Divider()

            HStack {
                Button("Refresh Devices") {
                    Task { await coordinator.adb.refreshDevices() }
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
        .frame(width: 300)
    }

    private var statusColor: Color {
        switch coordinator.adb.muxState {
        case .connected: return .green
        case .connecting: return .orange
        case .disconnected: return .gray
        case .failed: return .red
        }
    }

    private var statusSubtitle: String {
        switch coordinator.adb.muxState {
        case .connected: return "Multiplexed ADB tunnel active"
        case .connecting: return "Connecting to 127.0.0.1:\(coordinator.adb.localMuxPort)…"
        case .disconnected: return "Ready to pair or connect"
        case .failed(let msg): return msg
        }
    }
}
