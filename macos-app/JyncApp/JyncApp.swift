import SwiftUI
import AppKit

@main
struct JyncApp: App {
    @StateObject private var coordinator = JyncCoordinator()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        MenuBarExtra("Jync", systemImage: "iphone.and.arrow.forward") {
            JyncMenuBarView(coordinator: coordinator) {
                openWindow(id: "dashboard")
            }
        }
        .menuBarExtraStyle(.window)

        Window("Jync Control Center", id: "dashboard") {
            DashboardView(coordinator: coordinator)
        }
        .defaultSize(width: 720, height: 500)
        .commands {
            CommandMenu("Jync") {
                Button("Open Android App Launcher") {
                    coordinator.windows.toggleLauncher()
                }
                .keyboardShortcut("j", modifiers: [.command, .shift])

                Button("Mirror Full Android Screen") {
                    coordinator.windows.openFullPhoneMirror()
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])
            }
        }
    }
}
