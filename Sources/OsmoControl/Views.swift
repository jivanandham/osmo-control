#if os(macOS)
import AppKit
import OsmoKit
import SwiftUI

// View-local state lives in small ObservableObjects instead of @State: from the macOS 27 SDK on,
// @State is a macro whose plugin ships only with Xcode, and this keeps the app buildable with
// just the Command Line Tools.

/// A slider that snaps to `step` without drawing tick marks.
struct SnapSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double

    var body: some View {
        Slider(value: Binding(get: { value },
                              set: { value = min(range.upperBound, max(range.lowerBound, ($0 / step).rounded() * step)) }),
               in: range)
    }
}

extension View {
    /// Left-aligned section footers read better than the default for longer notes.
    func footerText() -> some View { frame(maxWidth: .infinity, alignment: .leading) }
}

// MARK: - Navigation

enum Page: String, CaseIterable, Identifiable {
    case control, timelapse, camera, console
    var id: String { rawValue }

    var title: String {
        switch self {
        case .control: return "Control"
        case .timelapse: return "Time-lapse"
        case .camera: return "Phone Camera"
        case .console: return "Console"
        }
    }

    var icon: String {
        switch self {
        case .control: return "dpad"
        case .timelapse: return "timer"
        case .camera: return "camera"
        case .console: return "terminal"
        }
    }
}

final class NavigationModel: ObservableObject {
    @Published var page: Page? = Page(rawValue: DemoMode.page ?? "") ?? .control
}

struct ContentView: View {
    @StateObject private var nav = NavigationModel()
    @EnvironmentObject var store: GimbalStore

    var body: some View {
        NavigationSplitView {
            List(selection: $nav.page) {
                Section("Gimbal") {
                    NavigationLink(value: Page.control) { Label(Page.control.title, systemImage: Page.control.icon) }
                    NavigationLink(value: Page.timelapse) { Label(Page.timelapse.title, systemImage: Page.timelapse.icon) }
                }
                Section("Phone") {
                    NavigationLink(value: Page.camera) { Label(Page.camera.title, systemImage: Page.camera.icon) }
                }
                Section("Advanced") {
                    NavigationLink(value: Page.console) { Label(Page.console.title, systemImage: Page.console.icon) }
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 260)
            .safeAreaInset(edge: .bottom) { SidebarStatus() }
        } detail: {
            let page = nav.page ?? .control
            Group {
                switch page {
                case .control: if store.isReady || store.status.isConnecting { ControlPage() } else { ConnectPage() }
                case .timelapse: TimelapsePage()
                case .camera: CameraPage()
                case .console: ConsolePage()
                }
            }
            .navigationTitle(page.title)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    GimbalMenu()
                }
            }
        }
        .frame(minWidth: 860, minHeight: 600)
    }
}

extension OsmoBluetooth.Status {
    var isConnecting: Bool { if case .connecting = self { return true } else { return false } }
}

// MARK: - Sidebar status

struct SidebarStatus: View {
    @EnvironmentObject var store: GimbalStore
    @EnvironmentObject var phone: PhoneController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            StatusLine(icon: "camera.metering.center.weighted", title: gimbalTitle, detail: gimbalDetail, color: gimbalColor)
            StatusLine(icon: "iphone", title: phone.device?.displayName ?? "Phone", detail: phoneDetail, color: phoneColor)
        }
        .padding(12)
    }

    var gimbalTitle: String {
        if case let .ready(name) = store.status { return name }
        return "Osmo Mobile"
    }

    var gimbalDetail: String {
        switch store.status {
        case .ready: return store.batteryPercent.map { "Connected · \($0)%" } ?? "Connected"
        case .connecting: return "Connecting…"
        case .failed: return "Couldn't connect"
        case .unavailable: return "Bluetooth unavailable"
        case .disconnected: return "Not connected"
        }
    }

    var gimbalColor: Color {
        switch store.status {
        case .ready: return .green
        case .connecting: return .orange
        case .failed, .unavailable: return .red
        case .disconnected: return .secondary
        }
    }

    var phoneDetail: String {
        if phone.adbPath == nil { return "Setup needed" }
        switch phone.device?.state {
        case .ready: return "Connected by USB"
        case .unauthorized: return "Allow USB debugging"
        case nil: return "Not connected"
        default: return "Offline"
        }
    }

    var phoneColor: Color {
        switch phone.device?.state {
        case .ready: return .green
        case .unauthorized: return .orange
        default: return .secondary
        }
    }
}

struct StatusLine: View {
    let icon: String
    let title: String
    let detail: String
    let color: Color

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .frame(width: 18)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout).lineLimit(1)
                HStack(spacing: 4) {
                    Circle().fill(color).frame(width: 6, height: 6)
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

// MARK: - Toolbar gimbal menu

struct GimbalMenu: View {
    @EnvironmentObject var store: GimbalStore

    var body: some View {
        Menu {
            if store.currentDeviceID != nil {
                Button("Disconnect") { store.disconnect() }
                Divider()
            }
            Section("Nearby Gimbals") {
                if store.visibleDevices.isEmpty { Text("None found yet") }
                ForEach(store.visibleDevices) { device in
                    Button {
                        store.connect(device.id)
                    } label: {
                        if device.id == store.currentDeviceID { Label(device.name, systemImage: "checkmark") } else { Text(device.name) }
                    }
                }
            }
            Divider()
            Button(store.isScanning ? "Stop Searching" : "Search for Gimbals") {
                store.isScanning ? store.stopScan() : store.startScan()
            }
        } label: {
            Label(title, systemImage: store.isReady ? batteryIcon : "antenna.radiowaves.left.and.right")
                .labelStyle(.titleAndIcon)
        }
        .help("Gimbal connection")
    }

    var title: String {
        if case let .ready(name) = store.status { return store.batteryPercent.map { "\(name)  \($0)%" } ?? name }
        return "Connect"
    }

    var batteryIcon: String {
        guard let p = store.batteryPercent else { return "battery.100" }
        if store.isCharging { return "battery.100.bolt" }
        return p > 87 ? "battery.100" : p > 62 ? "battery.75" : p > 37 ? "battery.50" : p > 12 ? "battery.25" : "battery.0"
    }
}

// MARK: - Connect (shown until the gimbal is ready)

struct ConnectPage: View {
    @EnvironmentObject var store: GimbalStore

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "camera.metering.center.weighted")
                .font(.system(size: 52, weight: .light))
                .foregroundStyle(Color.accentColor)
            VStack(spacing: 6) {
                Text("Connect Your Osmo Mobile").font(.title2.weight(.semibold))
                Text(subtitle)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 380)
            }

            VStack(spacing: 0) {
                if store.visibleDevices.isEmpty {
                    HStack(spacing: 8) {
                        if store.isScanning { ProgressView().controlSize(.small) }
                        Text(store.isScanning ? "Searching…" : "No gimbals found").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(14)
                } else {
                    ForEach(Array(store.visibleDevices.enumerated()), id: \.element.id) { index, device in
                        if index > 0 { Divider().padding(.leading, 44) }
                        DeviceRow(device: device)
                    }
                }
            }
            .background(.background, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
            .frame(maxWidth: 420)

            HStack(spacing: 16) {
                Button(store.isScanning ? "Stop Searching" : "Search Again") {
                    store.isScanning ? store.stopScan() : store.startScan()
                }
                Toggle("Show all Bluetooth devices", isOn: $store.showAllDevices)
                    .toggleStyle(.checkbox)
            }
            .controlSize(.small)
            Spacer()
            Spacer()
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var subtitle: String {
        switch store.status {
        case let .unavailable(reason): return reason
        case let .failed(reason): return reason
        default: return "Unfold the gimbal and turn it on. Close the Mimo app on your phone first — the gimbal connects to one device at a time."
        }
    }
}

struct DeviceRow: View {
    @EnvironmentObject var store: GimbalStore
    let device: DiscoveredDevice

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: device.looksLikeGimbal ? "camera.metering.center.weighted" : "dot.radiowaves.left.and.right")
                .font(.title3)
                .foregroundStyle(device.looksLikeGimbal ? Color.accentColor : Color.secondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(device.name)
                Text(device.alreadyConnected ? "Paired with this Mac" : signal)
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if store.currentDeviceID == device.id {
                ProgressView().controlSize(.small)
                Button("Cancel") { store.disconnect() }
            } else {
                Button("Connect") { store.connect(device.id) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    var signal: String {
        device.rssi > -60 ? "Strong signal" : device.rssi > -80 ? "Good signal" : "Weak signal"
    }
}

// MARK: - Control page

final class MoveToModel: ObservableObject {
    @Published var yaw = 0.0
    @Published var pitch = 0.0
    @Published var roll = 0.0
    @Published var duration = 2.0
    @Published var mode: RotationMode = .absolute
}

struct ControlPage: View {
    @StateObject private var move = MoveToModel()
    @EnvironmentObject var store: GimbalStore
    @EnvironmentObject var phone: PhoneController

    var body: some View {
        Form {
            Section {
                VStack(spacing: 18) {
                    JoystickPad(vector: $store.padVector)
                        .frame(width: 220, height: 220)
                    HStack(spacing: 28) {
                        RoundAction(title: "Recenter", icon: "scope") { store.recenter() }
                            .help("Recenter (C)")
                        ShutterButton { phone.shutter() }
                            .disabled(phone.readyDevice == nil)
                            .help(phone.readyDevice == nil ? "Connect your phone by USB to use the shutter" : "Take photo / start or stop video (P)")
                        RoundAction(title: "Stop", icon: "stop.fill") { store.stopMotion() }
                            .help("Stop (Esc)")
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            } footer: {
                Text("Drag the stick, or use the arrow keys (Shift for fine moves) or a game controller.")
                    .frame(maxWidth: .infinity)
            }

            Section("Speed") {
                LabeledContent {
                    HStack {
                        Image(systemName: "tortoise").foregroundStyle(.secondary)
                        SnapSlider(value: $store.maxSpeed, range: 5...180, step: 5)
                        Image(systemName: "hare").foregroundStyle(.secondary)
                    }
                } label: {
                    Text("Top speed")
                    Text("\(Int(store.maxSpeed))° per second")
                }
            }

            Section("Move to Angle") {
                Picker("Position", selection: $move.mode) {
                    Text("Exact angle").tag(RotationMode.absolute)
                    Text("From current").tag(RotationMode.relative)
                }
                .pickerStyle(.segmented)
                AngleSlider(title: "Pan", value: $move.yaw, range: -180...180)
                AngleSlider(title: "Tilt", value: $move.pitch, range: -90...90)
                AngleSlider(title: "Roll", value: $move.roll, range: -45...45)
                LabeledContent("Duration") {
                    HStack {
                        SnapSlider(value: $move.duration, range: 0.5...GimbalProtocol.maxDuration, step: 0.5)
                        Text(String(format: "%.1f s", move.duration)).monospacedDigit().frame(width: 48, alignment: .trailing)
                    }
                }
                HStack {
                    Button("Reset") { move.yaw = 0; move.pitch = 0; move.roll = 0 }
                    Spacer()
                    Button("Move") {
                        store.rotate(yaw: move.yaw, pitch: move.pitch, roll: move.roll, duration: move.duration, mode: move.mode)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                }
            }
        }
        .formStyle(.grouped)
        .disabled(!store.isReady)
    }
}

struct AngleSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>

    var body: some View {
        LabeledContent(title) {
            HStack {
                SnapSlider(value: $value, range: range, step: 1)
                Text("\(Int(value))°").monospacedDigit().frame(width: 48, alignment: .trailing)
            }
        }
    }
}

/// Circular secondary action, like the controls around the Camera app's shutter.
struct RoundAction: View {
    let title: String
    let icon: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .medium))
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(.quaternary))
                Text(title).font(.caption).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }
}

/// Camera-style shutter: white ring around a red disc.
struct ShutterButton: View {
    var showsTitle = true
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    Circle().strokeBorder(Color.primary.opacity(0.25), lineWidth: 3)
                    Circle().fill(Color.red).padding(6)
                }
                .frame(width: 60, height: 60)
                .opacity(isEnabled ? 1 : 0.35)
                if showsTitle { Text("Shutter").font(.caption).foregroundStyle(.secondary) }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Shutter")
    }
}

final class JoystickModel: ObservableObject {
    @Published var knob: CGSize = .zero
}

/// Spring-loaded virtual stick. Output is in -1…1 on both axes (up = +dy).
struct JoystickPad: View {
    @Binding var vector: CGVector
    @StateObject private var model = JoystickModel()
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        GeometryReader { geo in
            let radius = min(geo.size.width, geo.size.height) / 2
            let knobRadius = radius * 0.26
            ZStack {
                Circle()
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .overlay(Circle().strokeBorder(.separator))
                    .shadow(color: .black.opacity(0.06), radius: 6, y: 2)
                ForEach(0..<4) { i in
                    Image(systemName: "chevron.up")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .offset(y: -radius + 18)
                        .rotationEffect(.degrees(Double(i) * 90))
                }
                Circle()
                    .fill(isEnabled ? Color.accentColor : Color.secondary)
                    .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 1))
                    .frame(width: knobRadius * 2, height: knobRadius * 2)
                    .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
                    .offset(model.knob)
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
                        model.knob = CGSize(width: dx, height: dy)
                        vector = CGVector(dx: dx / limit, dy: -dy / limit)
                    }
                    .onEnded { _ in
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.65)) { model.knob = .zero }
                        vector = .zero
                    }
            )
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityLabel("Pan and tilt joystick")
    }
}

// MARK: - Time-lapse page

final class TimelapseModel: ObservableObject {
    @Published var degrees = 90.0
    @Published var tilt = 0.0
    @Published var minutes = 2.0
    @Published var takePhotos = true
    @Published var photoInterval = 5.0
}

struct TimelapsePage: View {
    @StateObject private var model = TimelapseModel()
    @EnvironmentObject var store: GimbalStore
    @EnvironmentObject var phone: PhoneController

    var seconds: Double { model.minutes * 60 }

    var body: some View {
        Form {
            Section {
                AngleSlider(title: "Pan", value: $model.degrees, range: -360...360)
                AngleSlider(title: "Tilt", value: $model.tilt, range: -90...90)
                LabeledContent("Duration") {
                    HStack {
                        SnapSlider(value: $model.minutes, range: 0.5...30, step: 0.5)
                        Text(durationText).monospacedDigit().frame(width: 60, alignment: .trailing)
                    }
                }
            } header: {
                Text("Motion")
            } footer: {
                Text(String(format: "The gimbal moves %.2f° per second.", abs(model.degrees) / seconds)).footerText()
            }

            Section {
                Toggle("Take a photo at each step", isOn: $model.takePhotos)
                Stepper(value: $model.photoInterval, in: 1...120) {
                    LabeledContent("Every", value: "\(Int(model.photoInterval)) seconds")
                }
                .disabled(!model.takePhotos)
            } header: {
                Text("Phone")
            } footer: {
                Text(phone.readyDevice == nil
                     ? "Connect your phone by USB to take photos automatically."
                     : "About \(Int(seconds / model.photoInterval)) photos with \(phone.device?.displayName ?? "your phone").")
                    .footerText()
            }

            Section {
                if let remaining = store.timedPanRemaining {
                    VStack(alignment: .leading, spacing: 8) {
                        ProgressView(value: max(0, seconds - remaining), total: seconds)
                        HStack {
                            Text("\(Int(remaining)) seconds left").monospacedDigit().foregroundStyle(.secondary)
                            if let shots = phone.intervalShotsTaken { Text("· \(shots) photos").foregroundStyle(.secondary) }
                            Spacer()
                            Button("Stop") {
                                store.stopMotion()
                                phone.stopIntervalCapture()
                            }
                        }
                    }
                } else {
                    HStack {
                        Spacer()
                        Button("Start Time-lapse") {
                            store.startTimedPan(yawSpeed: model.degrees / seconds, pitchSpeed: model.tilt / seconds, seconds: seconds)
                            if model.takePhotos && phone.readyDevice != nil {
                                phone.startIntervalCapture(every: model.photoInterval, for: seconds)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(!store.isReady)
                    }
                }
            } footer: {
                if !store.isReady { Text("Connect the gimbal to start.").footerText() }
            }
        }
        .formStyle(.grouped)
    }

    var durationText: String {
        model.minutes < 1 ? "\(Int(seconds)) s" : String(format: model.minutes.truncatingRemainder(dividingBy: 1) == 0 ? "%.0f min" : "%.1f min", model.minutes)
    }
}

// MARK: - Phone camera page

final class CameraPageModel: ObservableObject {
    @Published var videoMode = false
    @Published var frontCamera = false
    @Published var recordToMac = false
    @Published var fetchCount = 5
    @Published var keepAwake = false
}

struct CameraPage: View {
    @StateObject private var model = CameraPageModel()
    @EnvironmentObject var phone: PhoneController

    static let installCommand = "brew install android-platform-tools scrcpy"

    var body: some View {
        Form {
            if phone.adbPath == nil || phone.readyDevice == nil {
                setupSection
            }

            Section("Capture") {
                Picker("Mode", selection: Binding(get: { model.videoMode },
                                                  set: { model.videoMode = $0; phone.openCamera(video: $0) })) {
                    Label("Photo", systemImage: "camera").tag(false)
                    Label("Video", systemImage: "video").tag(true)
                }
                .pickerStyle(.segmented)
                HStack {
                    Text("Shutter")
                    Spacer()
                    ShutterButton(showsTitle: false) { phone.shutter() }
                        .help("Take photo / start or stop video (P)")
                }
                Toggle("Keep phone screen on", isOn: Binding(get: { model.keepAwake },
                                                            set: { model.keepAwake = $0; phone.keepAwake($0) }))
            }
            .disabled(phone.readyDevice == nil)

            Section {
                LabeledContent("Phone screen") {
                    Button("Show on Mac") { phone.startLiveView(.mirror) }
                }
                LabeledContent("Camera only") {
                    Button(model.recordToMac ? "Show and Record" : "Show on Mac") {
                        phone.startLiveView(.camera(back: !model.frontCamera, record: model.recordToMac))
                    }
                }
                Picker("Lens", selection: $model.frontCamera) {
                    Text("Back").tag(false)
                    Text("Front").tag(true)
                }
                Toggle("Record camera to Mac", isOn: $model.recordToMac)
                if phone.liveViewRunning {
                    HStack {
                        Label("Live view is open", systemImage: "dot.radiowaves.left.and.right").foregroundStyle(.secondary)
                        Spacer()
                        Button("Close") { phone.stopLiveView() }
                    }
                }
            } header: {
                Text("Live View")
            } footer: {
                Text("“Phone screen” lets you use the camera app with your mouse. “Camera only” can't run while the camera app is open. Recordings go to Movies › Osmo Control.").footerText()
            }
            .disabled(phone.readyDevice == nil || phone.scrcpyPath == nil)

            Section {
                Stepper(value: $model.fetchCount, in: 1...50) {
                    LabeledContent("Copy latest", value: "\(model.fetchCount) photos & videos")
                }
                HStack {
                    Button("Show Folder") {
                        try? FileManager.default.createDirectory(at: phone.mediaFolder, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(phone.mediaFolder)
                    }
                    Spacer()
                    if phone.isBusy { ProgressView().controlSize(.small) }
                    Button("Copy to Mac") { phone.fetchLatest(count: model.fetchCount) }
                        .disabled(phone.isBusy || phone.readyDevice == nil)
                }
            } header: {
                Text("Photos")
            } footer: {
                Text("Saved to Pictures › Osmo Control.").footerText()
            }

            if let message = phone.lastMessage {
                Section {
                    Label(message, systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private var setupSection: some View {
        Section {
            if phone.adbPath == nil {
                SetupStep(number: 1, text: "Install the free Android tools. In Terminal, run:")
                HStack {
                    Text(Self.installCommand).font(.callout.monospaced()).textSelection(.enabled)
                    Spacer()
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(Self.installCommand, forType: .string)
                    }
                    Button("Check Again") { phone.locateTools() }
                }
            }
            SetupStep(number: phone.adbPath == nil ? 2 : 1, text: "On the phone, open Settings › About phone and tap Build number 7 times.")
            SetupStep(number: phone.adbPath == nil ? 3 : 2, text: "Open Settings › System › Developer options and turn on USB debugging.")
            SetupStep(number: phone.adbPath == nil ? 4 : 3, text: "Connect the USB cable and tap Allow on the phone.")
        } header: {
            Text("Set Up Your Phone")
        } footer: {
            Text(statusFooter).footerText()
        }
    }

    private var statusFooter: String {
        if phone.adbPath == nil { return "Needs Homebrew (brew.sh)." }
        switch phone.device?.state {
        case .unauthorized: return "Waiting for you to tap Allow on the phone."
        case .offline: return "The phone is offline — unplug and reconnect the cable."
        default: return "Waiting for a phone…"
        }
    }
}

struct SetupStep: View {
    let number: Int
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 18, height: 18)
                .background(Circle().fill(Color.accentColor))
            Text(text)
        }
    }
}

// MARK: - Console page

final class ConsoleModel: ObservableObject {
    @Published var command = ""
}

struct ConsolePage: View {
    @StateObject private var model = ConsoleModel()
    @EnvironmentObject var store: GimbalStore

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Toggle("Show incoming packets", isOn: $store.logIncomingPackets).toggleStyle(.checkbox)
                Spacer()
                Button("Clear") { store.clearLog() }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Divider()

            HSplitView {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(store.log) { line in
                                Text("\(line.time.formatted(date: .omitted, time: .standard))  \(symbol(line.kind)) \(line.text)")
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(line.kind == .rx ? Color.secondary : Color.primary)
                                    .textSelection(.enabled)
                                    .id(line.id)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                    }
                    .onChange(of: store.log.last?.id) { id in
                        if let id { proxy.scrollTo(id, anchor: .bottom) }
                    }
                }
                .frame(minWidth: 320)

                Table(store.stats.values.sorted { $0.key < $1.key }) {
                    TableColumn("Command", value: \.key).width(70)
                    TableColumn("Count") { Text("\($0.count)").monospacedDigit() }.width(50)
                    TableColumn("Last payload") { Text($0.lastPayload).font(.caption.monospaced()) }
                }
                .frame(minWidth: 220, idealWidth: 280)
            }

            Divider()
            HStack {
                TextField("Command, e.g. 04 0c 00 00 00 00 00 00 80 05   or   raw 55 …", text: $model.command)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.callout, design: .monospaced))
                    .onSubmit { store.sendConsole(model.command) }
                Button("Send") { store.sendConsole(model.command) }
                    .disabled(model.command.isEmpty || !store.isReady)
            }
            .padding(12)
        }
    }

    private func symbol(_ kind: LogLine.Kind) -> String {
        switch kind {
        case .info: return "•"
        case .tx: return "→"
        case .rx: return "←"
        }
    }
}

// MARK: - Settings (⌘,)

struct SettingsView: View {
    @EnvironmentObject var store: GimbalStore
    @EnvironmentObject var phone: PhoneController

    var body: some View {
        Form {
            Section("Control") {
                LabeledContent {
                    Slider(value: $store.expo, in: 1...3)
                } label: {
                    Text("Smoothing")
                    Text("Higher values give finer control near the centre")
                }
                Toggle("Invert tilt", isOn: $store.invertPitch)
                Toggle("Control with the keyboard", isOn: $store.keyboardEnabled)
            }
            Section("Phone") {
                Picker("Shutter", selection: $phone.shutterKey) {
                    ForEach(PhoneController.ShutterKey.allCases) { Text($0.label).tag($0) }
                }
            }
            Section("Keyboard Shortcuts") {
                LabeledContent("Pan and tilt", value: "Arrow keys or W A S D")
                LabeledContent("Roll", value: "Q  E")
                LabeledContent("Fine movement", value: "Hold Shift")
                LabeledContent("Recenter", value: "C")
                LabeledContent("Stop", value: "Esc")
                LabeledContent("Phone shutter", value: "P")
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }
}
#endif
