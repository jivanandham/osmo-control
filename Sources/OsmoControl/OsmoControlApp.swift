#if os(macOS)
import AppKit
import OsmoKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched with `swift run` (no app bundle) so the window can take key focus.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        DemoMode.applyAppearance()
        DemoMode.scheduleSnapshot()
    }

    /// Keeps running when the window closes, so the menu bar controls stay available.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct OsmoControlApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store: GimbalStore
    @StateObject private var gamepad: GamepadInput
    @StateObject private var phone: PhoneController
    @StateObject private var phoneStream: PhoneStream
    @StateObject private var tracker: SubjectTracker
    private let keyboard: KeyboardInput

    init() {
        let store = GimbalStore()
        let phone = PhoneController()
        _store = StateObject(wrappedValue: store)
        _phone = StateObject(wrappedValue: phone)
        _gamepad = StateObject(wrappedValue: GamepadInput(store: store, phone: phone))
        let phoneStream = PhoneStream()
        phoneStream.attach(phone)
        _phoneStream = StateObject(wrappedValue: phoneStream)
        let tracker = SubjectTracker(store: store, stream: phoneStream)
        _tracker = StateObject(wrappedValue: tracker)
        keyboard = KeyboardInput(store: store, phone: phone)
        keyboard.tracker = tracker
    }

    var body: some Scene {
        WindowGroup("Osmo Control", id: "main") {
            ContentView()
                .environmentObject(store)
                .environmentObject(gamepad)
                .environmentObject(phone)
                .environmentObject(phoneStream)
                .environmentObject(tracker)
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
                if tracker.isOn {
                    Button("Stop Tracking") { tracker.stop() }
                } else {
                    ForEach(SubjectTracker.Mode.allCases) { mode in
                        Button("Track \(mode.title)") { tracker.start(mode) }
                            .disabled(!store.isReady || !phoneStream.isActive)
                    }
                }
                Divider()
                Button(store.isScanning ? "Stop Scanning" : "Scan for Gimbals") {
                    store.isScanning ? store.stopScan() : store.startScan()
                }
                Button("Disconnect") { store.disconnect() }
                    .disabled(store.currentDeviceID == nil)
            }
            CommandMenu("Phone") {
                Button("Shutter / Record") { phone.shutter() }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                    .disabled(phone.readyDevice == nil)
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

        MenuBarExtra("Osmo Control", systemImage: "camera.aperture") {
            MenuBarControls()
                .environmentObject(store)
                .environmentObject(phone)
        }

        Settings {
            SettingsView()
                .environmentObject(tracker)
                .environmentObject(store)
                .environmentObject(phone)
                .environmentObject(gamepad)
        }
    }
}

/// The icon at the top right of the screen: the main gimbal and phone actions,
/// available while the window is closed or another app is in front.
struct MenuBarControls: View {
    @EnvironmentObject var store: GimbalStore
    @EnvironmentObject var phone: PhoneController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(gimbalStatus)
        Text(phone.readyDevice.map { "Phone: \($0.displayName)" } ?? "Phone: not connected")
        Divider()
        Picker("Orientation", selection: Binding(get: { store.orientation },
                                                 set: { store.setOrientation($0) })) {
            ForEach(GimbalOrientation.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.inline)
        .disabled(!store.isReady)
        Button("Recenter") { store.recenter() }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(!store.isReady)
        Button("Stop Motion") { store.stopMotion() }
            .keyboardShortcut(".", modifiers: .command)
            .disabled(!store.isReady)
        Divider()
        Button(phone.videoMode ? "Start / Stop Recording" : "Take Photo") { phone.shutter() }
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(phone.readyDevice == nil)
        Picker("Camera Mode", selection: Binding(get: { phone.videoMode },
                                                 set: { phone.openCamera(video: $0) })) {
            Text("Photo").tag(false)
            Text("Video").tag(true)
        }
        .pickerStyle(.inline)
        .disabled(phone.readyDevice == nil)
        Divider()
        Button("Show Osmo Control") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        .keyboardShortcut("0", modifiers: .command)
        Button("Quit Osmo Control") { NSApp.terminate(nil) }
            .keyboardShortcut("q", modifiers: .command)
    }

    private var gimbalStatus: String {
        if store.isReady {
            let name = store.devices.first { $0.id == store.currentDeviceID }?.name ?? "Connected"
            let battery = store.batteryPercent.map { " · \($0)%" } ?? ""
            return "Gimbal: \(name)\(battery)"
        }
        return store.status.isConnecting ? "Gimbal: connecting…" : "Gimbal: not connected"
    }
}
#else
@main
enum OsmoControlApp {
    static func main() { print("Osmo Control is a macOS app.") }
}
#endif
