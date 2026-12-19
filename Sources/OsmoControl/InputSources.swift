#if os(macOS)
import AppKit
import GameController

/// Arrow keys pan and tilt (A/D also pan), Q/E roll, Shift = precision (¼ speed),
/// S = portrait, W = landscape, O = toggle, C = recenter, Esc = stop, P = phone shutter. Ignored while a text field has focus.
@MainActor
final class KeyboardInput {
    private weak var store: GimbalStore?
    private weak var phone: PhoneController?
    private var monitor: Any?
    private var pressed = Set<UInt16>()
    private var precision = false

    private enum Key {
        static let left: Set<UInt16> = [123, 0]    // ←, A
        static let right: Set<UInt16> = [124, 2]   // →, D
        static let down: Set<UInt16> = [125]       // ↓
        static let up: Set<UInt16> = [126]         // ↑
        static let portrait: UInt16 = 1            // S
        static let landscape: UInt16 = 13          // W
        static let rollLeft: UInt16 = 12           // Q
        static let rollRight: UInt16 = 14          // E
        static let recenter: UInt16 = 8            // C
        static let shutter: UInt16 = 35            // P
        static let orientation: UInt16 = 31        // O
        static let escape: UInt16 = 53
        static let movement = left.union(right).union(down).union(up).union([rollLeft, rollRight])
    }

    init(store: GimbalStore, phone: PhoneController) {
        self.store = store
        self.phone = phone
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            return self.handle(event) ? nil : event
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.releaseAll() }
        }
    }

    /// Returns true when the event was consumed.
    private func handle(_ event: NSEvent) -> Bool {
        guard let store, store.keyboardEnabled else { return false }
        if event.type == .flagsChanged {
            precision = event.modifierFlags.contains(.shift)
            update()
            return false
        }
        if NSApp.keyWindow?.firstResponder is NSText { return false } // typing in a text field
        if event.modifierFlags.contains(.command) { return false }    // menu shortcuts
        let code = event.keyCode
        switch event.type {
        case .keyDown:
            if code == Key.recenter && !event.isARepeat { store.recenter(); return true }
            if code == Key.shutter && !event.isARepeat { phone?.shutter(); return true }
            if code == Key.orientation && !event.isARepeat { store.toggleOrientation(); return true }
            if code == Key.portrait && !event.isARepeat { store.setOrientation(.portrait); return true }
            if code == Key.landscape && !event.isARepeat { store.setOrientation(.landscape); return true }
            if code == Key.escape { releaseAll(); store.stopMotion(); return true }
            guard Key.movement.contains(code) else { return false }
            pressed.insert(code)
        case .keyUp:
            guard Key.movement.contains(code) || code == Key.recenter || code == Key.shutter
                    || code == Key.orientation || code == Key.portrait || code == Key.landscape else { return false }
            pressed.remove(code)
        default:
            return false
        }
        update()
        return true
    }

    private func releaseAll() {
        pressed.removeAll()
        update()
    }

    private func update() {
        func axis(_ negative: Set<UInt16>, _ positive: Set<UInt16>) -> Double {
            (pressed.isDisjoint(with: positive) ? 0 : 1) - (pressed.isDisjoint(with: negative) ? 0 : 1)
        }
        let scale = precision ? 0.25 : 1
        store?.setKeyboard(yaw: axis(Key.left, Key.right) * scale,
                           pitch: axis(Key.down, Key.up) * scale,
                           roll: axis([Key.rollLeft], [Key.rollRight]) * scale)
    }
}

/// Any MFi / Xbox / PlayStation controller: left stick pans and tilts, right stick X rolls,
/// A / Cross recenters, B / Circle stops, X / Square fires the phone shutter,
/// Y / Triangle switches landscape and portrait,
/// shoulder buttons change max speed.
@MainActor
final class GamepadInput: ObservableObject {
    @Published private(set) var controllerName: String?
    private weak var store: GimbalStore?
    private weak var phone: PhoneController?

    init(store: GimbalStore, phone: PhoneController) {
        self.store = store
        self.phone = phone
        GCController.shouldMonitorBackgroundEvents = true
        let center = NotificationCenter.default
        center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] note in
            let controller = note.object as? GCController
            Task { @MainActor in self?.attach(controller) }
        }
        center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.controllerName = nil
                self?.store?.setGamepad(yaw: 0, pitch: 0, roll: 0)
                self?.attach(GCController.controllers().first)
            }
        }
        GCController.startWirelessControllerDiscovery {}
        attach(GCController.controllers().first)
    }

    private func attach(_ controller: GCController?) {
        guard let controller, let pad = controller.extendedGamepad else { return }
        controllerName = controller.vendorName ?? "Game controller"
        let push: () -> Void = { [weak self] in
            Task { @MainActor in
                self?.store?.setGamepad(yaw: Double(pad.leftThumbstick.xAxis.value),
                                        pitch: Double(pad.leftThumbstick.yAxis.value),
                                        roll: Double(pad.rightThumbstick.xAxis.value))
            }
        }
        pad.leftThumbstick.valueChangedHandler = { _, _, _ in push() }
        pad.rightThumbstick.valueChangedHandler = { _, _, _ in push() }
        pad.buttonA.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { Task { @MainActor in self?.store?.recenter() } }
        }
        pad.buttonB.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { Task { @MainActor in self?.store?.stopMotion() } }
        }
        pad.buttonX.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { Task { @MainActor in self?.phone?.shutter() } }
        }
        pad.buttonY.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { Task { @MainActor in self?.store?.toggleOrientation() } }
        }
        pad.rightShoulder.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { Task { @MainActor in if let s = self?.store { s.maxSpeed = min(180, s.maxSpeed + 10) } } }
        }
        pad.leftShoulder.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { Task { @MainActor in if let s = self?.store { s.maxSpeed = max(5, s.maxSpeed - 10) } } }
        }
    }
}
#endif
