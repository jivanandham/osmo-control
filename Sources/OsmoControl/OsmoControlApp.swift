#if os(macOS)
import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched with `swift run` (no app bundle) so the window can take key focus.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        DemoMode.applyAppearance()
        DemoMode.scheduleSnapshot()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct OsmoControlApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store: GimbalStore
    @StateObject private var gamepad: GamepadInput
    @StateObject private var phone: PhoneController
    @StateObject private var phoneStream = PhoneStream()
    private let keyboard: KeyboardInput

    init() {
        let store = GimbalStore()
        let phone = PhoneController()
        _store = StateObject(wrappedValue: store)
        _phone = StateObject(wrappedValue: phone)
        _gamepad = StateObject(wrappedValue: GamepadInput(store: store, phone: phone))
        keyboard = KeyboardInput(store: store, phone: phone)
    }

    var body: some Scene {
        WindowGroup("Osmo Control") {
            ContentView()
                .environmentObject(store)
                .environmentObject(gamepad)
                .environmentObject(phone)
                .environmentObject(phoneStream)
        }
        .commands {
            CommandMenu("Gimbal") {
                Button("Recenter") { store.recenter() }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(!store.isReady)
                Button(store.orientation == .portrait ? "Switch to Landscape" : "Switch to Portrait") {
                    store.toggleOrientation()
                }
                .keyboardShortcut("o", modifiers: .command)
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
            CommandMenu("Phone") {
                Button("Shutter / Record (P)") { phone.shutter() }
                Button("Open Camera in Photo Mode") { phone.openCamera(video: false) }
                Button("Open Camera in Video Mode") { phone.openCamera(video: true) }
                Divider()
                Button("Mirror Phone Screen") { phone.startLiveView(.mirror) }
                Button("Show Camera Feed") { phone.startLiveView(.camera(back: true, record: false)) }
                Button("Stop Live View") { phone.stopLiveView() }
                Divider()
                Button("Copy Latest 5 Photos to Mac") { phone.fetchLatest(count: 5) }
            }
        }

        Settings {
            SettingsView()
                .environmentObject(store)
                .environmentObject(phone)
                .environmentObject(gamepad)
        }
    }
}
#else
@main
enum OsmoControlApp {
    static func main() { print("Osmo Control is a macOS app.") }
}
#endif
