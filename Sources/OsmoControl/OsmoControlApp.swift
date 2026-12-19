#if os(macOS)
import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched with `swift run` (no app bundle) so the window can take key focus.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct OsmoControlApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store: GimbalStore
    @StateObject private var gamepad: GamepadInput
    private let keyboard: KeyboardInput

    init() {
        let store = GimbalStore()
        _store = StateObject(wrappedValue: store)
        _gamepad = StateObject(wrappedValue: GamepadInput(store: store))
        keyboard = KeyboardInput(store: store)
    }

    var body: some Scene {
        WindowGroup("Osmo Control") {
            ContentView()
                .environmentObject(store)
                .environmentObject(gamepad)
        }
        .commands {
            CommandMenu("Gimbal") {
                Button("Recenter") { store.recenter() }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(!store.isReady)
                Button("Stop Motion") { store.stopMotion() }
                    .keyboardShortcut(".", modifiers: .command)
                    .disabled(!store.isReady)
                Divider()
                Button(store.isScanning ? "Stop Scanning" : "Scan for Gimbals") {
                    store.isScanning ? store.stopScan() : store.startScan()
                }
                Button("Disconnect") { store.disconnect() }
                    .disabled(store.currentDeviceID == nil)
            }
        }
    }
}
#else
@main
enum OsmoControlApp {
    static func main() { print("Osmo Control is a macOS app.") }
}
#endif
