import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct PS4CheaterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup("PS4 Cheater") {
            ContentView()
                .environmentObject(appState)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Scan") {
                    appState.resetScan()
                }
                .keyboardShortcut("n", modifiers: [.command])
            }
            CommandGroup(after: .newItem) {
                Button("Open .cht...") {
                    appState.openCHTFile()
                }
                .keyboardShortcut("o", modifiers: [.command])

                Button("Save .cht...") {
                    appState.saveCHTFile()
                }
                .keyboardShortcut("s", modifiers: [.command])
                .disabled(appState.cheats.isEmpty)
            }
        }
    }
}
