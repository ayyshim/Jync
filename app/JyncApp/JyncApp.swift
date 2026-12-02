import SwiftUI
import AppKit

final class JyncAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Ensure the app activates cleanly even when launched via `swift run` or debugger.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            NSApp.windows.first?.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        return true
    }
}

@main
struct JyncApp: App {
    @NSApplicationDelegateAdaptor(JyncAppDelegate.self) private var appDelegate
    @StateObject private var coordinator = JyncCoordinator()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("Jync Control Center", id: "dashboard") {
            DashboardView(coordinator: coordinator)
                .onAppear {
                    NSApp.activate(ignoringOtherApps: true)
                }
        }
        .defaultSize(width: 740, height: 540)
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

        MenuBarExtra("Jync", systemImage: "iphone.and.arrow.forward") {
            JyncMenuBarView(coordinator: coordinator) {
                openWindow(id: "dashboard")
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        .menuBarExtraStyle(.window)
    }
}
