import SwiftUI
import AppKit
import MacDisplayHost

final class JyncAppDelegate: NSObject, NSApplicationDelegate {
    var onWillTerminate: (() -> Void)?

    @MainActor
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        if let icon = JyncButterflyLogo.renderAppIconImage(size: 256) {
            NSApp.applicationIconImage = icon
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        onWillTerminate?()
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
        Window("Jync", id: "dashboard") {
            DashboardView(coordinator: coordinator)
                .onAppear {
                    let coord = coordinator
                    appDelegate.onWillTerminate = { [weak coord] in
                        coord?.shutdown()
                    }
                    NSApp.activate(ignoringOtherApps: true)
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 900, height: 600)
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

        MenuBarExtra {
            JyncMenuBarView(coordinator: coordinator) {
                openWindow(id: "dashboard")
                NSApp.activate(ignoringOtherApps: true)
            }
        } label: {
            JyncMenuBarIcon(macDisplay: coordinator.macDisplay)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct JyncMenuBarIcon: View {
    @ObservedObject var macDisplay: MacDisplayStreamer
    private static let butterflyTemplate = JyncButterflyLogo.renderMenuBarTemplateImage(size: 18)

    var body: some View {
        if macDisplay.isStreaming {
            Image(systemName: "display.2")
        } else {
            Image(nsImage: Self.butterflyTemplate)
        }
    }
}
