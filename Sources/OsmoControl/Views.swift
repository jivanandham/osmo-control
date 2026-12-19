#if os(macOS)
import AppKit
import OsmoKit
import SwiftUI

struct ContentView: View {
    @EnvironmentObject var store: GimbalStore
    @EnvironmentObject var gamepad: GamepadInput

    var body: some View {
        NavigationSplitView {
            DeviceSidebar()
                .navigationSplitViewColumnWidth(min: 230, ideal: 260)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    StatusHeader()
                    HStack(alignment: .top, spacing: 16) {
                        LiveControlPanel()
                        VStack(spacing: 16) {
                            MoveToPanel()
                            TimedPanPanel()
                        }
                    }
                    PhoneCameraPanel()
                    ConsolePanel()
                }
                .padding(20)
            }
        }
        .frame(minWidth: 940, minHeight: 680)
    }
}

// MARK: - Sidebar

struct DeviceSidebar: View {
    @EnvironmentObject var store: GimbalStore

    var body: some View {
        List {
            Section {
                if store.visibleDevices.isEmpty {
                    Text(store.isScanning
                         ? "Looking for gimbals… Power the Osmo on and make sure it isn't connected to your phone."
                         : "Press Scan to look for gimbals.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                ForEach(store.visibleDevices) { device in
                    DeviceRow(device: device)
                }
            } header: {
                HStack {
                    Text("Devices")
                    Spacer()
                    if store.isScanning { ProgressView().controlSize(.small) }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Show all Bluetooth devices", isOn: $store.showAllDevices)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                Button(store.isScanning ? "Stop Scanning" : "Scan") {
                    store.isScanning ? store.stopScan() : store.startScan()
                }
                .frame(maxWidth: .infinity)
            }
            .padding(12)
        }
    }
}

struct DeviceRow: View {
    @EnvironmentObject var store: GimbalStore
    let device: DiscoveredDevice

    var isCurrent: Bool { store.currentDeviceID == device.id }

    var body: some View {
        HStack {
            Image(systemName: device.looksLikeGimbal ? "camera.metering.center.weighted" : "dot.radiowaves.left.and.right")
                .foregroundStyle(device.looksLikeGimbal ? Color.accentColor : .secondary)
            VStack(alignment: .leading) {
                Text(device.name).lineLimit(1)
                Text(device.alreadyConnected ? "Paired with this Mac" : "\(device.rssi) dBm")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if isCurrent {
                Button(store.isReady ? "Disconnect" : "Cancel") { store.disconnect() }.controlSize(.small)
            } else {
                Button("Connect") { store.connect(device.id) }.controlSize(.small)
            }
        }
    }
}

// MARK: - Header

struct StatusHeader: View {
    @EnvironmentObject var store: GimbalStore
    @EnvironmentObject var gamepad: GamepadInput

    var body: some View {
        HStack(spacing: 14) {
            Circle().fill(color).frame(width: 10, height: 10)
            Text(text).font(.headline)
            Spacer()
            if let name = gamepad.controllerName {
                Label(name, systemImage: "gamecontroller").foregroundStyle(.secondary)
            }
            if let attitude = store.attitude {
                Text(String(format: "Yaw %.1f°  Pitch %.1f°  Roll %.1f°", attitude.yaw, attitude.pitch, attitude.roll))
                    .monospacedDigit().foregroundStyle(.secondary)
                    .help("Experimental: decoded from the gimbal's attitude push")
            }
            if let battery = store.batteryPercent {
                Label("\(battery)%", systemImage: store.isCharging ? "battery.100.bolt" : batteryIcon(battery))
                    .monospacedDigit()
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }

    var color: Color {
        switch store.status {
        case .ready: return .green
        case .connecting: return .orange
        case .failed, .unavailable: return .red
        case .disconnected: return .secondary
        }
    }

    var text: String {
        switch store.status {
        case let .ready(name): return "Connected to \(name)"
        case let .connecting(name): return "Connecting to \(name)…"
        case let .failed(reason): return reason
        case let .unavailable(reason): return reason
        case .disconnected: return "Not connected"
        }
    }

    func batteryIcon(_ p: Int) -> String {
        p > 87 ? "battery.100" : p > 62 ? "battery.75" : p > 37 ? "battery.50" : p > 12 ? "battery.25" : "battery.0"
    }
}

// MARK: - Live control

struct LiveControlPanel: View {
    @EnvironmentObject var store: GimbalStore

    var body: some View {
        Panel(title: "Live control", systemImage: "move.3d") {
            VStack(spacing: 14) {
                JoystickPad(vector: $store.padVector)
                    .frame(width: 220, height: 220)
                    .opacity(store.isReady ? 1 : 0.5)

                Text(String(format: "Yaw %+.0f°/s   Pitch %+.0f°/s   Roll %+.0f°/s",
                            store.output.yaw, store.output.pitch, store.output.roll))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                HStack {
                    Button { store.recenter() } label: { Label("Recenter", systemImage: "scope") }
                        .help("Recenter (C or ⌘R)")
                    Button(role: .destructive) { store.stopMotion() } label: { Label("Stop", systemImage: "stop.fill") }
                        .help("Stop (Esc or ⌘.)")
                }
                .disabled(!store.isReady)

                Grid(alignment: .leading, verticalSpacing: 6) {
                    GridRow {
                        Text("Max speed")
                        Slider(value: $store.maxSpeed, in: 5...180, step: 5)
                        Text("\(Int(store.maxSpeed))°/s").monospacedDigit().frame(width: 52, alignment: .trailing)
                    }
                    GridRow {
                        Text("Smoothing")
                        Slider(value: $store.expo, in: 1...3)
                        Text(String(format: "%.1f", store.expo)).monospacedDigit().frame(width: 52, alignment: .trailing)
                    }
                }
                .font(.callout)
                HStack {
                    Toggle("Keyboard control", isOn: $store.keyboardEnabled)
                    Toggle("Invert pitch", isOn: $store.invertPitch)
                }
                .toggleStyle(.checkbox)
                .font(.callout)

                Text("Arrows/WASD pan & tilt · Q/E roll · Shift precise · C recenter · Esc stop · P phone shutter")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(width: 300)
        }
    }
}

/// Spring-loaded virtual stick. Output is in -1…1 on both axes (up = +dy).
struct JoystickPad: View {
    @StateObject private var model = JoystickModel()
    private var knob: CGSize { get { model.knob } nonmutating set { model.knob = newValue } }
    @Binding var vector: CGVector

    var body: some View {
        GeometryReader { geo in
            let radius = min(geo.size.width, geo.size.height) / 2
            let knobRadius = radius * 0.28
            ZStack {
                Circle().fill(.quaternary)
                Circle().stroke(.separator)
                Path { p in
                    p.move(to: CGPoint(x: radius, y: radius * 0.25)); p.addLine(to: CGPoint(x: radius, y: radius * 1.75))
                    p.move(to: CGPoint(x: radius * 0.25, y: radius)); p.addLine(to: CGPoint(x: radius * 1.75, y: radius))
                }
                .stroke(.separator, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                Circle()
                    .fill(Color.accentColor.gradient)
                    .frame(width: knobRadius * 2, height: knobRadius * 2)
                    .shadow(radius: 3)
                    .offset(knob)
            }
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        var dx = value.location.x - radius
                        var dy = value.location.y - radius
                        let limit = radius - knobRadius
                        let length = sqrt(dx * dx + dy * dy)
                        if length > limit { dx *= limit / length; dy *= limit / length }
                        knob = CGSize(width: dx, height: dy)
                        vector = CGVector(dx: dx / limit, dy: -dy / limit)
                    }
                    .onEnded { _ in
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.6)) { knob = .zero }
                        vector = .zero
                    }
            )
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityLabel("Pan and tilt joystick")
    }
}

// MARK: - Move to

struct MoveToPanel: View {
    @StateObject private var model = MoveToModel()
    private var yaw: Double { get { model.yaw } nonmutating set { model.yaw = newValue } }
    private var pitch: Double { get { model.pitch } nonmutating set { model.pitch = newValue } }
    private var roll: Double { get { model.roll } nonmutating set { model.roll = newValue } }
    private var duration: Double { get { model.duration } nonmutating set { model.duration = newValue } }
    private var mode: RotationMode { get { model.mode } nonmutating set { model.mode = newValue } }
    @EnvironmentObject var store: GimbalStore

    var body: some View {
        Panel(title: "Move to angle", systemImage: "angle") {
            VStack(alignment: .leading, spacing: 10) {
                Picker("Mode", selection: $model.mode) {
                    Text("Absolute").tag(RotationMode.absolute)
                    Text("Relative").tag(RotationMode.relative)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Grid(alignment: .leading, verticalSpacing: 6) {
                    angleRow("Yaw (pan)", $model.yaw, -180...180)
                    angleRow("Pitch (tilt)", $model.pitch, -90...90)
                    angleRow("Roll", $model.roll, -45...45)
                    GridRow {
                        Text("Duration")
                        Slider(value: $model.duration, in: 0.1...GimbalProtocol.maxDuration)
                        Text(String(format: "%.1f s", duration)).monospacedDigit().frame(width: 60, alignment: .trailing)
                    }
                }
                .font(.callout)

                HStack {
                    Button("Go") { store.rotate(yaw: yaw, pitch: pitch, roll: roll, duration: duration, mode: mode) }
                        .keyboardShortcut(.return, modifiers: .command)
                        .buttonStyle(.borderedProminent)
                    Button("Reset fields") { yaw = 0; pitch = 0; roll = 0 }
                }
                Divider()
                Text("Quick moves").font(.caption).foregroundStyle(.secondary)
                HStack {
                    quick("← 90°", yaw: -90)
                    quick("→ 90°", yaw: 90)
                    quick("↻ 180°", yaw: 180)
                    quick("↑ 30°", pitch: 30)
                    quick("↓ 30°", pitch: -30)
                }
            }
            .disabled(!store.isReady)
        }
    }

    private func angleRow(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        GridRow {
            Text(title)
            Slider(value: value, in: range, step: 1)
            TextField("", value: value, format: .number.precision(.fractionLength(0...1)))
                .multilineTextAlignment(.trailing)
                .frame(width: 60)
        }
    }

    private func quick(_ title: String, yaw: Double = 0, pitch: Double = 0) -> some View {
        Button(title) { store.rotate(yaw: yaw, pitch: pitch, roll: 0, duration: 1.5, mode: .relative) }
            .controlSize(.small)
    }
}

// MARK: - Timed pan

struct TimedPanPanel: View {
    @StateObject private var model = TimedPanModel()
    private var degrees: Double { get { model.degrees } nonmutating set { model.degrees = newValue } }
    private var minutes: Double { get { model.minutes } nonmutating set { model.minutes = newValue } }
    private var tilt: Double { get { model.tilt } nonmutating set { model.tilt = newValue } }
    @EnvironmentObject var store: GimbalStore
    @EnvironmentObject var phone: PhoneController

    var seconds: Double { minutes * 60 }

    var body: some View {
        Panel(title: "Timed pan (time-lapse)", systemImage: "timer") {
            VStack(alignment: .leading, spacing: 10) {
                Grid(alignment: .leading, verticalSpacing: 6) {
                    GridRow {
                        Text("Pan")
                        Slider(value: $model.degrees, in: -360...360, step: 5)
                        Text("\(Int(degrees))°").monospacedDigit().frame(width: 60, alignment: .trailing)
                    }
                    GridRow {
                        Text("Tilt")
                        Slider(value: $model.tilt, in: -90...90, step: 5)
                        Text("\(Int(tilt))°").monospacedDigit().frame(width: 60, alignment: .trailing)
                    }
                    GridRow {
                        Text("Over")
                        Slider(value: $model.minutes, in: 0.25...30, step: 0.25)
                        Text(minutes < 1 ? "\(Int(seconds)) s" : String(format: "%.2g min", minutes))
                            .monospacedDigit().frame(width: 60, alignment: .trailing)
                    }
                }
                .font(.callout)
                Text(String(format: "%.2f°/s pan, %.2f°/s tilt", degrees / seconds, tilt / seconds))
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Toggle("Phone photo every", isOn: $model.takePhotos).toggleStyle(.checkbox)
                    Stepper("\(Int(model.photoInterval)) s", value: $model.photoInterval, in: 1...120).fixedSize()
                    if model.takePhotos {
                        Text("≈ \(Int(seconds / model.photoInterval)) photos").foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
                .disabled(phone.readyDevice == nil)
                HStack {
                    if let remaining = store.timedPanRemaining {
                        Button("Cancel") {
                            store.stopMotion()
                            phone.stopIntervalCapture()
                        }
                        Text("\(Int(remaining)) s left").monospacedDigit().foregroundStyle(.secondary)
                    } else {
                        Button("Start") {
                            store.startTimedPan(yawSpeed: degrees / seconds, pitchSpeed: tilt / seconds, seconds: seconds)
                            if model.takePhotos && phone.readyDevice != nil {
                                phone.startIntervalCapture(every: model.photoInterval, for: seconds)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                Text("Very slow speeds are limited by the protocol's 0.1°/s resolution.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .disabled(!store.isReady)
        }
    }
}

// MARK: - Phone camera

final class PhonePanelModel: ObservableObject {
    @Published var fetchCount = 5
    @Published var frontCamera = false
    @Published var keepAwake = false
    @Published var showSetup = false
}

struct PhoneCameraPanel: View {
    @StateObject private var model = PhonePanelModel()
    @EnvironmentObject var phone: PhoneController

    static let installCommand = "brew install android-platform-tools scrcpy"

    var body: some View {
        Panel(title: "Phone camera (USB)", systemImage: "camera.on.rectangle") {
            VStack(alignment: .leading, spacing: 12) {
                statusRow

                if phone.adbPath == nil {
                    installHelp
                } else {
                    HStack {
                        Button { phone.openCamera(video: false) } label: { Label("Photo mode", systemImage: "camera") }
                        Button { phone.openCamera(video: true) } label: { Label("Video mode", systemImage: "video") }
                        Button { phone.shutter() } label: { Label("Shutter / Record", systemImage: "circle.inset.filled") }
                            .buttonStyle(.borderedProminent)
                            .help("Takes a photo, or starts/stops recording in video mode (P key, game controller X)")
                        Button { phone.wake() } label: { Label("Wake", systemImage: "sun.max") }
                        Toggle("Keep screen on", isOn: Binding(get: { model.keepAwake },
                                                               set: { model.keepAwake = $0; phone.keepAwake($0) }))
                            .toggleStyle(.checkbox)
                    }

                    HStack {
                        Text("Live view on Mac:")
                        Button("Mirror phone screen") { phone.startLiveView(.mirror) }
                            .help("Shows the camera app on your Mac; click and type on it to control the phone")
                        Button("Camera feed") { phone.startLiveView(.camera(back: !model.frontCamera, record: false)) }
                        Button("Record feed to Mac") { phone.startLiveView(.camera(back: !model.frontCamera, record: true)) }
                            .help("Saves an MP4 in Movies/Osmo Control; close the window to stop")
                        Toggle("Front camera", isOn: $model.frontCamera).toggleStyle(.checkbox)
                        if phone.liveViewRunning { Button("Stop") { phone.stopLiveView() } }
                    }
                    .disabled(phone.scrcpyPath == nil)

                    HStack {
                        Stepper("Copy latest \(model.fetchCount) to Mac", value: $model.fetchCount, in: 1...50)
                            .fixedSize()
                        Button("Copy") { phone.fetchLatest(count: model.fetchCount) }.disabled(phone.isBusy)
                        if phone.isBusy { ProgressView().controlSize(.small) }
                        Button("Open folder") {
                            try? FileManager.default.createDirectory(at: phone.mediaFolder, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(phone.mediaFolder)
                        }
                        Spacer()
                        Picker("Shutter", selection: $phone.shutterKey) {
                            ForEach(PhoneController.ShutterKey.allCases) { Text($0.label).tag($0) }
                        }
                        .fixedSize()
                    }
                    .font(.callout)
                }

                if let message = phone.lastMessage {
                    Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }

                DisclosureGroup("First-time setup", isExpanded: $model.showSetup) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("1. On the phone: Settings › About phone › tap **Build number** 7 times.")
                        Text("2. Settings › System › Developer options › turn on **USB debugging**.")
                        Text("3. Connect the USB cable and tap **Allow** on the phone (tick “Always allow from this computer”).")
                        Text("4. On the Mac, install the tools once in Terminal: `\(Self.installCommand)`")
                        Text("Unlock the phone before using the camera buttons. Shutter uses the volume key, which Google Camera treats as the shutter by default.")
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                    .textSelection(.enabled)
                    .padding(.top, 4)
                }
            }
        }
    }

    private var statusRow: some View {
        HStack {
            Circle().fill(statusColor).frame(width: 8, height: 8)
            Text(statusText).font(.callout)
            Spacer()
            if phone.devices.count > 1 {
                Picker("Phone", selection: $phone.selectedSerial) {
                    ForEach(phone.devices) { Text($0.displayName).tag(Optional($0.serial)) }
                }
                .fixedSize()
            }
            if let shots = phone.intervalShotsTaken {
                Text("Interval: \(shots) photos").monospacedDigit().foregroundStyle(.secondary)
                Button("Stop") { phone.stopIntervalCapture() }.controlSize(.small)
            }
        }
    }

    private var installHelp: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Install Google's adb and scrcpy (free) to control the phone. In Terminal, run:")
                .font(.callout)
            HStack {
                Text(Self.installCommand).font(.callout.monospaced()).textSelection(.enabled)
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(Self.installCommand, forType: .string)
                }
                Button("Check again") { phone.locateTools() }
            }
            Text("Needs Homebrew (brew.sh).").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var statusColor: Color {
        if phone.adbPath == nil { return .red }
        switch phone.device?.state {
        case .ready: return .green
        case .unauthorized: return .orange
        default: return .secondary
        }
    }

    private var statusText: String {
        if phone.adbPath == nil { return "adb not installed" }
        guard let device = phone.device else { return "No phone connected by USB" }
        switch device.state {
        case .ready: return "\(device.displayName) connected" + (phone.scrcpyPath == nil ? " (install scrcpy for live view)" : "")
        case .unauthorized: return "\(device.displayName): tap “Allow USB debugging” on the phone"
        case .offline: return "\(device.displayName) is offline — reconnect the cable"
        case let .other(state): return "\(device.displayName): \(state)"
        }
    }
}

// MARK: - Console

struct ConsolePanel: View {
    @StateObject private var model = ConsoleModel()
    private var command: String { get { model.command } nonmutating set { model.command = newValue } }
    private var showStats: Bool { get { model.showStats } nonmutating set { model.showStats = newValue } }
    @EnvironmentObject var store: GimbalStore

    var body: some View {
        Panel(title: "Console", systemImage: "terminal") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Toggle("Log incoming packets", isOn: $store.logIncomingPackets).toggleStyle(.checkbox)
                    Toggle("Packet stats", isOn: $model.showStats).toggleStyle(.checkbox)
                    Spacer()
                    Button("Clear") { store.clearLog() }
                }
                .font(.callout)

                if showStats {
                    Table(store.stats.values.sorted { $0.key < $1.key }) {
                        TableColumn("Set:ID", value: \.key).width(60)
                        TableColumn("Count") { Text("\($0.count)").monospacedDigit() }.width(60)
                        TableColumn("Last payload") { Text($0.lastPayload).font(.caption.monospaced()) }
                    }
                    .frame(height: 140)
                }

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(store.log) { line in
                                Text("\(line.time.formatted(date: .omitted, time: .standard))  \(prefix(line.kind)) \(line.text)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(line.kind == .rx ? Color.secondary : Color.primary)
                                    .textSelection(.enabled)
                                    .id(line.id)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                    }
                    .frame(height: 160)
                    .background(.background, in: RoundedRectangle(cornerRadius: 6))
                    .onChange(of: store.log.last?.id) { id in
                        if let id { proxy.scrollTo(id, anchor: .bottom) }
                    }
                }

                HStack {
                    TextField("04 0c 00 00 00 00 00 00 80 05   (cmdSet cmdId payload…)  or  raw 55 …", text: $model.command)
                        .font(.callout.monospaced())
                        .onSubmit(send)
                    Button("Send", action: send).disabled(command.isEmpty || !store.isReady)
                }
            }
        }
    }

    private func send() {
        store.sendConsole(command)
    }

    private func prefix(_ kind: LogLine.Kind) -> String {
        switch kind {
        case .info: return "•"
        case .tx: return "→"
        case .rx: return "←"
        }
    }
}

// View-local state lives in small ObservableObjects instead of @State: from the macOS 27 SDK on,
// @State is a macro whose plugin ships only with Xcode, and this keeps the app buildable with
// just the Command Line Tools.
final class JoystickModel: ObservableObject {
    @Published var knob: CGSize = .zero
}

final class MoveToModel: ObservableObject {
    @Published var yaw: Double = 0.0
    @Published var pitch: Double = 0.0
    @Published var roll: Double = 0.0
    @Published var duration: Double = 2.0
    @Published var mode: RotationMode = .absolute
}

final class TimedPanModel: ObservableObject {
    @Published var takePhotos = false
    @Published var photoInterval = 5.0
    @Published var degrees: Double = 90.0
    @Published var minutes: Double = 1.0
    @Published var tilt: Double = 0.0
}

final class ConsoleModel: ObservableObject {
    @Published var command: String = ""
    @Published var showStats: Bool = false
}

struct Panel<Content: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder var content: Content

    var body: some View {
        GroupBox {
            content.padding(6).frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label(title, systemImage: systemImage).font(.headline)
        }
    }
}
#endif
