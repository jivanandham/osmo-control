#if os(macOS)
import Combine
import Foundation
import OsmoKit
import CoreGraphics

struct LogLine: Identifiable {
    enum Kind { case info, tx, rx }
    let id = UUID()
    let time = Date()
    let kind: Kind
    let text: String
}

struct PacketStat: Identifiable {
    var id: String { key }
    let key: String
    var count: Int
    var lastPayload: String
}

/// Central state of the app: Bluetooth link, telemetry, and the live-control loop
/// that merges keyboard, on-screen joystick and game controller input.
@MainActor
final class GimbalStore: ObservableObject {
    // Connection
    @Published private(set) var status: OsmoBluetooth.Status = .disconnected
    @Published private(set) var devices: [DiscoveredDevice] = []
    @Published private(set) var isScanning = false
    @Published var showAllDevices = false

    // Telemetry
    @Published private(set) var batteryPercent: Int?
    @Published private(set) var isCharging = false
    @Published private(set) var attitude: (pitch: Double, roll: Double, yaw: Double)?

    // Live control
    /// Speed in °/s at full stick deflection.
    @Published var maxSpeed: Double = GimbalStore.stored("maxSpeed", 60) {
        didSet { UserDefaults.standard.set(maxSpeed, forKey: "maxSpeed"); inputChanged() }
    }
    @Published var invertPitch: Bool = UserDefaults.standard.bool(forKey: "invertPitch") {
        didSet { UserDefaults.standard.set(invertPitch, forKey: "invertPitch"); inputChanged() }
    }
    /// Response-curve exponent: 1 = linear, higher = finer control near the centre.
    @Published var expo: Double = GimbalStore.stored("expo", 1.6) {
        didSet { UserDefaults.standard.set(expo, forKey: "expo"); inputChanged() }
    }
    @Published var padVector: CGVector = .zero { didSet { inputChanged() } }
    @Published private(set) var keyboardVector: (yaw: Double, pitch: Double, roll: Double) = (0, 0, 0)
    @Published private(set) var gamepadVector: (yaw: Double, pitch: Double, roll: Double) = (0, 0, 0)
    @Published private(set) var output: (yaw: Double, pitch: Double, roll: Double) = (0, 0, 0)
    @Published var keyboardEnabled = true
    /// Landscape or portrait, turned with the roll motor. Remembered so Recenter keeps it.
    @Published private(set) var orientation: GimbalOrientation =
        GimbalOrientation(rawValue: UserDefaults.standard.string(forKey: "orientation") ?? "") ?? .landscape {
        didSet { UserDefaults.standard.set(orientation.rawValue, forKey: "orientation") }
    }
    /// Some firmware reads the second and third angle fields the other way round:
    /// tilting then rolls the phone and the portrait switch nods it up and down.
    @Published var swapTiltAndRoll: Bool = UserDefaults.standard.bool(forKey: "swapTiltAndRoll") {
        didSet { UserDefaults.standard.set(swapTiltAndRoll, forKey: "swapTiltAndRoll") }
    }
    /// Which way the phone turns for portrait (roll +90° or −90°).
    @Published var portraitCounterClockwise: Bool = UserDefaults.standard.bool(forKey: "portraitCCW") {
        didSet { UserDefaults.standard.set(portraitCounterClockwise, forKey: "portraitCCW") }
    }
    private var orientationRoll: Double {
        orientation == .portrait ? (portraitCounterClockwise ? -90 : 90) : 0
    }

    // Timed pan
    @Published private(set) var timedPanRemaining: TimeInterval?

    // Console
    @Published private(set) var log: [LogLine] = []
    @Published private(set) var stats: [String: PacketStat] = [:]
    @Published var logIncomingPackets = false

    let bluetooth = OsmoBluetooth()
    private var timer: Timer?
    private var wasMoving = false
    private var timedPanTask: Task<Void, Never>?
    private var lastDeviceID: UUID? {
        get { UserDefaults.standard.string(forKey: "lastDevice").flatMap(UUID.init) }
        set { UserDefaults.standard.set(newValue?.uuidString, forKey: "lastDevice") }
    }

    var isReady: Bool { status.isReady }

    var visibleDevices: [DiscoveredDevice] {
        showAllDevices ? devices : devices.filter { $0.looksLikeGimbal || $0.alreadyConnected }
    }

    init() {
        bluetooth.onStatus = { [weak self] status in
            guard let self else { return }
            self.status = status
            switch status {
            case .disconnected, .failed, .unavailable: self.currentDeviceID = nil
            default: break
            }
        }
        bluetooth.onDevicesChanged = { [weak self] in self?.devices = $0 }
        bluetooth.onLog = { [weak self] in self?.append(.info, $0) }
        bluetooth.onFrame = { [weak self] in self?.handle($0) }
        bluetooth.onBatteryLevel = { [weak self] in self?.batteryPercent = $0 }

        // 10 Hz control loop.
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common) // keep running while sliders are dragged
        self.timer = timer
        if DemoMode.isOn { loadDemo() } else { startScan() }
    }

    /// Sample state for screenshots (OSMO_DEMO=1); Bluetooth stays off.
    private func loadDemo() {
        let id = UUID()
        devices = [DiscoveredDevice(id: id, name: "OM 4", rssi: -48, looksLikeGimbal: true, alreadyConnected: false),
                   DiscoveredDevice(id: UUID(), name: "OM 6", rssi: -74, looksLikeGimbal: true, alreadyConnected: false)]
        if DemoMode.page == "connect" {
            isScanning = true
            return
        }
        currentDeviceID = id
        status = .ready("OM 4")
        batteryPercent = 82
        append(.info, "Connected, discovering services…")
        append(.info, "Ready: OM 4")
        append(.tx, "02→04 seq=    1 req 04:14 | 00 00 00 00 00 00 05 0a")
    }

    nonisolated private static func stored(_ key: String, _ fallback: Double) -> Double {
        UserDefaults.standard.object(forKey: key) as? Double ?? fallback
    }

    // MARK: Connection

    /// The device being connected to or in use.
    @Published private(set) var currentDeviceID: UUID?

    func startScan() {
        bluetooth.startScan()
        isScanning = true
        // Auto-connect to the last used gimbal once it shows up.
        if let last = lastDeviceID, !status.isReady {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, !self.status.isReady, self.currentDeviceID == nil,
                      self.devices.contains(where: { $0.id == last }) else { return }
                self.connect(last)
            }
        }
    }

    func stopScan() {
        bluetooth.stopScan()
        isScanning = false
    }

    func connect(_ id: UUID) {
        currentDeviceID = id
        lastDeviceID = id
        isScanning = false
        bluetooth.connect(id)
    }

    func disconnect() {
        stopMotion()
        currentDeviceID = nil
        bluetooth.disconnect()
    }

    // MARK: Commands

    @discardableResult
    func send(_ frame: DUMLFrame, logIt: Bool = true) -> Bool {
        let ok = bluetooth.send(frame)
        if logIt { append(.tx, ok ? frame.description : "not connected — \(frame.key) dropped") }
        return ok
    }

    func rotate(yaw: Double, pitch: Double, roll: Double, duration: TimeInterval, mode: RotationMode) {
        cancelTimedPan()
        send(frame(yaw: yaw, pitch: pitch, roll: roll, duration: duration, mode: mode))
    }

    /// Every move goes through here so the axis settings apply everywhere.
    private func frame(yaw: Double, pitch: Double, roll: Double, duration: TimeInterval,
                       mode: RotationMode) -> DUMLFrame {
        GimbalProtocol.rotate(yaw: yaw, pitch: swapTiltAndRoll ? roll : pitch, roll: swapTiltAndRoll ? pitch : roll,
                              duration: duration, mode: mode, sequence: bluetooth.nextSequence())
    }

    func recenter() {
        cancelTimedPan()
        send(frame(yaw: 0, pitch: 0, roll: orientationRoll, duration: 1.0, mode: .absolute))
    }

    /// Turns the phone between landscape and portrait (roll 0° / 90°) and recenters pan and tilt.
    func setOrientation(_ new: GimbalOrientation) {
        cancelTimedPan()
        guard isReady || DemoMode.isOn else {
            append(.info, "Connect the gimbal to switch to \(new.title.lowercased())")
            return
        }
        orientation = new
        append(.info, "Switching to \(new.title.lowercased())")
        send(frame(yaw: 0, pitch: 0, roll: orientationRoll, duration: 1.2, mode: .absolute))
    }

    enum TestAxis { case tilt, roll }

    /// Nudges one axis 20° and back, so the user can see which motor answers.
    func testAxis(_ axis: TestAxis) {
        cancelTimedPan()
        guard isReady else { return append(.info, "Connect the gimbal to test the motors") }
        let angle = 20.0
        append(.info, axis == .tilt ? "Testing tilt: the phone should nod up and down"
                                    : "Testing roll: the phone should turn sideways")
        send(frame(yaw: 0, pitch: axis == .tilt ? angle : 0, roll: axis == .roll ? angle : 0,
                   duration: 0.6, mode: .relative))
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self else { return }
            self.send(self.frame(yaw: 0, pitch: axis == .tilt ? -angle : 0, roll: axis == .roll ? -angle : 0,
                                 duration: 0.6, mode: .relative))
        }
    }

    func toggleOrientation() { setOrientation(orientation.toggled) }

    func stopMotion() {
        cancelTimedPan()
        if isReady { send(GimbalProtocol.stop(sequence: bluetooth.nextSequence())) }
    }

    /// Constant-speed move for `seconds` (longer than one command can carry), e.g. for time-lapses.
    func startTimedPan(yawSpeed: Double, pitchSpeed: Double, seconds: TimeInterval) {
        cancelTimedPan()
        guard isReady, seconds > 0 else { return }
        let end = Date().addingTimeInterval(seconds)
        append(.info, String(format: "Timed pan: yaw %.1f°/s, pitch %.1f°/s for %.0f s", yawSpeed, pitchSpeed, seconds))
        timedPanTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                let remaining = end.timeIntervalSinceNow
                if remaining <= 0 { break }
                self.timedPanRemaining = remaining
                self.send(self.frame(yaw: yawSpeed, pitch: pitchSpeed, roll: 0,
                                     duration: min(0.5, remaining), mode: .speed), logIt: false)
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard let self else { return }
            self.timedPanRemaining = nil
            if !Task.isCancelled { self.send(GimbalProtocol.stop(sequence: self.bluetooth.nextSequence())) }
        }
    }

    func cancelTimedPan() {
        timedPanTask?.cancel()
        timedPanTask = nil
        timedPanRemaining = nil
    }

    /// Console syntax: `04 0c <payload hex>` sends a DUML frame with that command set / id;
    /// `raw <hex>` sends bytes untouched.
    func sendConsole(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.lowercased().hasPrefix("raw") {
            guard let bytes = Hex.parse(String(trimmed.dropFirst(3))), !bytes.isEmpty else {
                return append(.info, "Could not parse hex")
            }
            let ok = bluetooth.sendRaw(bytes)
            append(.tx, ok ? "raw " + bytes.hexString : "not connected")
            return
        }
        guard let bytes = Hex.parse(trimmed), bytes.count >= 2 else {
            return append(.info, "Usage: `<cmdSet> <cmdId> [payload…]` in hex, or `raw <bytes>`")
        }
        send(DUMLFrame(sequence: bluetooth.nextSequence(), commandSet: bytes[0], commandID: bytes[1],
                       payload: Array(bytes.dropFirst(2))))
    }

    func clearLog() {
        log.removeAll()
        stats.removeAll()
    }

    // MARK: Input sources

    func setKeyboard(yaw: Double, pitch: Double, roll: Double) {
        keyboardVector = (yaw, pitch, roll)
        inputChanged()
    }

    func setGamepad(yaw: Double, pitch: Double, roll: Double) {
        gamepadVector = (yaw, pitch, roll)
        inputChanged()
    }

    private func inputChanged() {
        func shape(_ v: Double) -> Double {
            let c = min(1, max(-1, v))
            return abs(c) < 0.04 ? 0 : (c < 0 ? -1 : 1) * pow(abs(c), expo)
        }
        let yaw = shape(keyboardVector.yaw + gamepadVector.yaw + Double(padVector.dx))
        let pitch = shape(keyboardVector.pitch + gamepadVector.pitch + Double(padVector.dy))
        let roll = shape(keyboardVector.roll + gamepadVector.roll)
        output = (yaw * maxSpeed, pitch * maxSpeed * (invertPitch ? -1 : 1), roll * maxSpeed)
    }

    // MARK: Subject tracking

    private var trackingSpeed: (yaw: Double, pitch: Double) = (0, 0)
    private var trackingUpdated = Date.distantPast

    /// True while a hand is on the joystick, keys or controller; tracking yields to it.
    var hasManualInput: Bool { output.yaw != 0 || output.pitch != 0 || output.roll != 0 }

    /// Speeds in °/s from the subject tracker. They lapse after half a second without an update.
    func setTracking(yaw: Double, pitch: Double) {
        trackingSpeed = (yaw, pitch)
        trackingUpdated = Date()
    }

    func clearTracking() {
        trackingSpeed = (0, 0)
        trackingUpdated = .distantPast
    }

    private func tick() {
        guard isReady else { wasMoving = false; return }
        var command = output
        if !hasManualInput, Date().timeIntervalSince(trackingUpdated) < 0.5 {
            command = (abs(trackingSpeed.yaw) < 0.3 ? 0 : trackingSpeed.yaw,
                       abs(trackingSpeed.pitch) < 0.3 ? 0 : trackingSpeed.pitch, 0)
        }
        let moving = command.yaw != 0 || command.pitch != 0 || command.roll != 0
        if moving {
            if timedPanTask != nil { cancelTimedPan() }
            // Short duration acts as a dead-man switch if the app stops sending.
            send(frame(yaw: command.yaw, pitch: command.pitch, roll: command.roll, duration: 0.3, mode: .speed),
                 logIt: false)
        } else if wasMoving {
            send(GimbalProtocol.stop(sequence: bluetooth.nextSequence()), logIt: false)
        }
        wasMoving = moving
    }

    // MARK: Incoming

    private func handle(_ frame: DUMLFrame) {
        var stat = stats[frame.key] ?? PacketStat(key: frame.key, count: 0, lastPayload: "")
        stat.count += 1
        stat.lastPayload = frame.payload.hexString
        stats[frame.key] = stat
        if logIncomingPackets { append(.rx, frame.description) }

        switch GimbalTelemetry(frame: frame) {
        case let .battery(percent, charging):
            batteryPercent = percent
            isCharging = charging
        case let .attitude(pitch, roll, yaw):
            attitude = (pitch, roll, yaw)
        case nil:
            break
        }
    }

    private func append(_ kind: LogLine.Kind, _ text: String) {
        log.append(LogLine(kind: kind, text: text))
        if log.count > 500 { log.removeFirst(log.count - 500) }
    }
}
#endif
