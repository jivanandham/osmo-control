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
    func footerText() -> some View { multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading) }
}

// MARK: - Main window: every control on one screen

struct ContentView: View {
    @EnvironmentObject var store: GimbalStore
    @EnvironmentObject var phone: PhoneController

    var body: some View {
        HStack(spacing: 0) {
            ControlColumn()
                .frame(width: 360)
            Divider()
            VStack(spacing: 0) {
                PhonePreview()
                    .frame(maxHeight: .infinity)
                Divider()
                PhoneFooter()
            }
        }
        .frame(minWidth: 1000, minHeight: 720)
        .navigationTitle("Osmo Control")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                PhoneBadge()
                GimbalMenu()
                OpenSettingsButton(tab: nil) { Label("Settings", systemImage: "gearshape") }
                    .help("Settings (⌘,)")
            }
        }
        .background(DemoSettingsOpener())
    }
}

extension OsmoBluetooth.Status {
    var isConnecting: Bool { if case .connecting = self { return true } else { return false } }
}

/// Left side: the gimbal stick with the main actions underneath.
struct ControlColumn: View {
    @EnvironmentObject var store: GimbalStore
    @EnvironmentObject var phone: PhoneController

    var body: some View {
        Group {
            if store.isReady || store.status.isConnecting {
                VStack(spacing: 22) {
                    Spacer(minLength: 0)
                    JoystickPad(vector: $store.padVector)
                        .frame(width: 240, height: 240)
                    HStack(spacing: 30) {
                        RoundAction(title: "Recenter", icon: "scope") { store.recenter() }
                            .help("Recenter (C)")
                        ShutterButton(title: phone.videoMode ? "Record" : "Shutter") { phone.shutter() }
                            .disabled(phone.readyDevice == nil)
                            .help(phone.readyDevice == nil ? "Connect your phone by USB to use the shutter"
                                                           : "Take photo / start or stop video (P)")
                        RoundAction(title: "Stop", icon: "stop.fill") { store.stopMotion() }
                            .help("Stop (Esc)")
                    }
                    Picker("Orientation", selection: Binding(get: { store.orientation },
                                                             set: { store.setOrientation($0) })) {
                        Label("Landscape", systemImage: "rectangle").tag(GimbalOrientation.landscape)
                        Label("Portrait", systemImage: "rectangle.portrait").tag(GimbalOrientation.portrait)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 240)
                    .disabled(!store.isReady)
                    .help("Turn the phone with the roll motor (O)")
                    if store.orientation == .portrait {
                        OpenSettingsButton(tab: .general) {
                            Text("Moving the wrong way? Adjust in Settings…").font(.caption)
                        }
                        .buttonStyle(.link)
                        .padding(.top, -14)
                    }
                    Picker("Camera mode", selection: Binding(get: { phone.videoMode },
                                                             set: { phone.openCamera(video: $0) })) {
                        Text("Photo").tag(false)
                        Text("Video").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 180)
                    .disabled(phone.readyDevice == nil)

                    VStack(spacing: 4) {
                        HStack {
                            Image(systemName: "tortoise").foregroundStyle(.secondary)
                            SnapSlider(value: $store.maxSpeed, range: 5...180, step: 5)
                            Image(systemName: "hare").foregroundStyle(.secondary)
                        }
                        Text("Top speed \(Int(store.maxSpeed))° per second")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(width: 260)
                    Spacer(minLength: 0)
                    Text("Arrow keys pan and tilt · Shift for fine moves · P shutter")
                        .font(.caption).foregroundStyle(.tertiary)
                }
                .disabled(!store.isReady)
            } else {
                ConnectPanel()
            }
        }
        .padding(24)
        .frame(maxHeight: .infinity)
    }
}

/// Shown in place of the stick until the gimbal is connected.
struct ConnectPanel: View {
    @EnvironmentObject var store: GimbalStore

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "camera.metering.center.weighted")
                .font(.system(size: 46, weight: .light))
                .foregroundStyle(Color.accentColor)
            VStack(spacing: 6) {
                Text("Connect Your Osmo Mobile").font(.title3.weight(.semibold))
                Text(subtitle)
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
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
            Button(store.isScanning ? "Stop Searching" : "Search Again") {
                store.isScanning ? store.stopScan() : store.startScan()
            }
            .controlSize(.small)
            Spacer()
            Spacer()
        }
    }

    var subtitle: String {
        switch store.status {
        case let .unavailable(reason): return reason
        case let .failed(reason): return reason
        default: return "Unfold the gimbal and turn it on. Close the Mimo app on your phone first."
        }
    }
}

/// Time-lapse and Move to Angle values, kept while the Settings window is closed.
final class MotionModel: ObservableObject {
    static let shared = MotionModel()
    @Published var panDegrees = 90.0
    @Published var panTilt = 0.0
    @Published var panMinutes = 2.0
    @Published var takePhotos = true
    @Published var photoInterval = 5.0
}

/// One quiet line under the preview: phone status, a running time-lapse, and photo actions.
struct PhoneFooter: View {
    @EnvironmentObject var store: GimbalStore
    @EnvironmentObject var phone: PhoneController

    var body: some View {
        HStack(spacing: 12) {
            if let remaining = store.timedPanRemaining {
                Image(systemName: "timelapse").foregroundStyle(.secondary)
                Text("Time-lapse · \(Int(remaining)) s left").monospacedDigit()
                Button("Stop") {
                    store.stopMotion()
                    phone.stopIntervalCapture()
                }
                Divider().frame(height: 16)
            }
            if phone.readyDevice == nil {
                Image(systemName: "iphone.slash").foregroundStyle(.secondary)
                Text(phoneHint).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                OpenSettingsButton(tab: .phone) { Text("Set Up…") }
            } else {
                Text(phone.lastMessage ?? " ")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(phone.lastMessage ?? "")
                Spacer()
                if phone.isBusy { ProgressView().controlSize(.small) }
                Button {
                    try? FileManager.default.createDirectory(at: phone.mediaFolder, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(phone.mediaFolder)
                } label: { Image(systemName: "folder") }
                .help("Show copied photos in Finder")
                Menu("Copy to Mac") {
                    ForEach([1, 5, 10, 20], id: \.self) { count in
                        Button("Latest \(count)") { phone.fetchLatest(count: count) }
                    }
                } primaryAction: {
                    phone.fetchLatest(count: 5)
                }
                .fixedSize()
                .disabled(phone.isBusy)
                .help("Copy the latest 5 photos and videos to Pictures › Osmo Control")
            }
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, 16)
        .frame(height: 44)
    }

    var phoneHint: String {
        if phone.adbPath == nil { return "Phone not connected · install the Android tools to control the camera" }
        switch phone.device?.state {
        case .unauthorized: return "Tap Allow on the phone's USB debugging prompt"
        case .offline: return "Unplug and reconnect the phone's USB cable"
        default: return "Phone not connected · plug it in by USB with USB debugging on"
        }
    }
}

/// Settings › Motion: time-lapse and precise moves.
struct MotionSettings: View {
    @ObservedObject private var model = MotionModel.shared
    @EnvironmentObject var tracker: SubjectTracker
    @StateObject private var move = MoveToModel()
    @EnvironmentObject var store: GimbalStore
    @EnvironmentObject var phone: PhoneController

    var panSeconds: Double { model.panMinutes * 60 }

    var body: some View {
        Form {
            Section {
                AngleSlider(title: "Pan", value: $model.panDegrees, range: -360...360)
                AngleSlider(title: "Tilt", value: $model.panTilt, range: -90...90)
                LabeledContent("Duration") {
                    HStack {
                        SnapSlider(value: $model.panMinutes, range: 0.5...30, step: 0.5)
                        Text(durationText).monospacedDigit().frame(width: 52, alignment: .trailing)
                    }
                }
                HStack {
                    Toggle("Phone photo every", isOn: $model.takePhotos)
                        .disabled(phone.readyDevice == nil)
                    Stepper("\(Int(model.photoInterval)) s", value: $model.photoInterval, in: 1...120)
                        .disabled(!model.takePhotos || phone.readyDevice == nil)
                    Spacer()
                    if let remaining = store.timedPanRemaining {
                        Text("\(Int(remaining)) s left").monospacedDigit().foregroundStyle(.secondary)
                        Button("Stop") {
                            store.stopMotion()
                            phone.stopIntervalCapture()
                        }
                    } else {
                        Button("Start") {
                            store.startTimedPan(yawSpeed: model.panDegrees / panSeconds,
                                                pitchSpeed: model.panTilt / panSeconds, seconds: panSeconds)
                            if model.takePhotos && phone.readyDevice != nil {
                                phone.startIntervalCapture(every: model.photoInterval, for: panSeconds)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!store.isReady)
                    }
                }
                if let remaining = store.timedPanRemaining {
                    ProgressView(value: max(0, panSeconds - remaining), total: panSeconds)
                }
            } header: {
                Text("Time-lapse")
            } footer: {
                Text(timelapseFooter).footerText()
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
                        Text(String(format: "%.1f s", move.duration)).monospacedDigit().frame(width: 52, alignment: .trailing)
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
            .disabled(!store.isReady)

            Section {
                LabeledContent {
                    HStack {
                        Text("Gentle").font(.caption).foregroundStyle(.secondary)
                        Slider(value: $tracker.responsiveness, in: 0.3...2.5)
                        Text("Fast").font(.caption).foregroundStyle(.secondary)
                    }
                } label: {
                    Text("Follow speed")
                }
                Toggle("Reverse pan", isOn: $tracker.reversePan)
                Toggle("Reverse tilt", isOn: $tracker.reverseTilt)
                Toggle("Swap pan and tilt", isOn: $tracker.swapAxes)
            } header: {
                Text("Subject Tracking")
            } footer: {
                Text("Start tracking with Track under the preview, or press T. If the gimbal turns away from the subject, reverse that direction. If it pans when it should tilt, swap them.")
                    .footerText()
            }
        }
        .formStyle(.grouped)
    }

    var durationText: String {
        model.panMinutes < 1 ? "\(Int(panSeconds)) s"
            : String(format: model.panMinutes.truncatingRemainder(dividingBy: 1) == 0 ? "%.0f min" : "%.1f min", model.panMinutes)
    }

    var timelapseFooter: String {
        var text = String(format: "Moves %.2f° per second", abs(model.panDegrees) / panSeconds)
        if model.takePhotos && phone.readyDevice != nil {
            text += ", about \(Int(panSeconds / model.photoInterval)) photos"
        }
        return text + "."
    }
}

/// Right side: the phone's camera.
struct PhonePreview: View {
    @EnvironmentObject var phone: PhoneController
    @EnvironmentObject var stream: PhoneStream

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                Color.black
                if DemoMode.isOn && stream.state == .streaming {
                    DemoPicture()
                } else {
                    PhoneVideoView(stream: stream)
                        .opacity(stream.state == .streaming ? 1 : 0)
                }
                if stream.state == .streaming { TrackingOverlay() }
                if stream.state != .streaming { placeholder }
                if let since = stream.recordingSince {
                    VStack {
                        HStack {
                            RecordingBadge(since: since)
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(10)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            HStack(spacing: 10) {
                Picker("View", selection: Binding(get: { stream.source }, set: { newValue in
                    stream.source = newValue
                    if stream.isActive { stream.start(phone: phone) }
                })) {
                    ForEach(PhoneStream.Source.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("Camera App shows the phone's camera app and lets you tap it. Camera Only shows a clean picture; Photo, Video and the shutter switch back to Camera App, because only one app can use the camera.")

                if stream.source == .cameraOnly {
                    Picker("Lens", selection: Binding(get: { stream.backCamera }, set: { newValue in
                        stream.backCamera = newValue
                        if stream.isActive { stream.start(phone: phone) }
                    })) {
                        Text("Back").tag(true)
                        Text("Front").tag(false)
                    }
                    .labelsHidden()
                    .fixedSize()
                } else if stream.state == .streaming {
                    Button { phone.press(.back) } label: { Image(systemName: "chevron.backward") }
                        .help("Back")
                    Button { phone.press(.home) } label: { Image(systemName: "circle") }
                        .help("Home")
                }

                Spacer()

                if stream.state == .streaming {
                    TrackButton()
                    if stream.recordingSince == nil {
                        Button { stream.startRecording() } label: { Label("Record", systemImage: "record.circle") }
                            .help("Record this view to Movies › Osmo Control")
                    } else {
                        Button { stream.stopRecording() } label: { Label("Stop Recording", systemImage: "stop.circle") }
                            .tint(.red)
                    }
                }
                Button {
                    stream.stop()
                    phone.startLiveView(stream.source == .cameraApp ? .mirror : .camera(back: stream.backCamera, record: false))
                } label: { Image(systemName: "macwindow.on.rectangle") }
                    .help("Open in a separate window")
                    .disabled(phone.readyDevice == nil || phone.scrcpyPath == nil)
                if stream.isActive {
                    Button("Stop") { stream.stop() }
                } else {
                    Button("Start") { stream.start(phone: phone) }
                        .buttonStyle(.borderedProminent)
                        .disabled(phone.readyDevice == nil || phone.scrcpyPath == nil)
                }
            }
        }
        .padding(16)
    }

    @ViewBuilder
    private var placeholder: some View {
        VStack(spacing: 10) {
            switch stream.state {
            case .starting:
                ProgressView().controlSize(.large).tint(.white)
                Text("Connecting to \(phone.device?.displayName ?? "the phone")…").foregroundStyle(.white.opacity(0.8))
            case let .failed(message):
                Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.yellow)
                Text(message).multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.85)).frame(maxWidth: 420)
                Button("Try Again") { stream.start(phone: phone) }
            default:
                Image(systemName: phone.readyDevice == nil ? "iphone.slash" : "camera.viewfinder")
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(.white.opacity(0.6))
                Text(idleText).multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.75)).frame(maxWidth: 420)
                if phone.readyDevice != nil && phone.scrcpyPath != nil {
                    Button("Show Camera") { stream.start(phone: phone) }
                        .buttonStyle(.borderedProminent)
                } else {
                    OpenSettingsButton(tab: .phone) { Text("Set Up Phone…") }
                }
            }
        }
        .padding()
    }

    private var idleText: String {
        if phone.readyDevice == nil { return "Connect your phone by USB to see its camera here." }
        if phone.scrcpyPath == nil { return "Install scrcpy to see the phone's camera here (Settings › Phone)." }
        return stream.source == .cameraApp
            ? "See the phone's camera app here and tap it with your mouse."
            : "See the camera picture here without the camera app."
    }
}

struct RecordingBadge: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { context in
            let seconds = Int(context.date.timeIntervalSince(since))
            HStack(spacing: 6) {
                Circle().fill(Color.red).frame(width: 8, height: 8)
                Text(String(format: "%d:%02d", seconds / 60, seconds % 60)).monospacedDigit()
            }
            .font(.callout.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.black.opacity(0.55), in: Capsule())
        }
    }
}

/// Stand-in picture for screenshots made without a phone.
struct DemoPicture: View {
    var body: some View {
        GeometryReader { geo in
            let w = min(geo.size.width, geo.size.height * 16 / 9)
            let h = w * 9 / 16
            ZStack {
                LinearGradient(colors: [Color(red: 0.38, green: 0.62, blue: 0.86), Color(red: 0.98, green: 0.80, blue: 0.62)],
                               startPoint: .top, endPoint: .bottom)
                Circle().fill(Color(red: 1, green: 0.93, blue: 0.75)).frame(width: w * 0.08).offset(x: w * 0.22, y: -h * 0.18)
                Path { p in
                    p.move(to: CGPoint(x: 0, y: h * 0.72))
                    p.addLine(to: CGPoint(x: w * 0.25, y: h * 0.45))
                    p.addLine(to: CGPoint(x: w * 0.45, y: h * 0.62))
                    p.addLine(to: CGPoint(x: w * 0.7, y: h * 0.38))
                    p.addLine(to: CGPoint(x: w, y: h * 0.66))
                    p.addLine(to: CGPoint(x: w, y: h))
                    p.addLine(to: CGPoint(x: 0, y: h))
                }
                .fill(Color(red: 0.24, green: 0.32, blue: 0.42))
            }
            .frame(width: w, height: h)
            .clipped()
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }
}

/// Phone connection indicator in the toolbar.
struct PhoneBadge: View {
    @EnvironmentObject var phone: PhoneController

    var body: some View {
        OpenSettingsButton(tab: .phone) {
            Label {
                Text(phone.readyDevice?.displayName ?? "No phone")
            } icon: {
                Image(systemName: phone.readyDevice == nil ? "iphone.slash" : "iphone")
            }
            .labelStyle(.titleAndIcon)
        }
        .foregroundStyle(phone.readyDevice == nil ? Color.secondary : Color.primary)
        .help(phone.readyDevice == nil ? "Phone not connected — click to set up" : "Phone connected by USB")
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

// MARK: - Device list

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

// MARK: - Components

final class MoveToModel: ObservableObject {
    @Published var yaw = 0.0
    @Published var pitch = 0.0
    @Published var roll = 0.0
    @Published var duration = 2.0
    @Published var mode: RotationMode = .absolute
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
    var title = "Shutter"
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
                if showsTitle { Text(title).font(.caption).foregroundStyle(.secondary) }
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

struct ConsoleView: View {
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

// MARK: - Settings window (⌘,)

enum SettingsTab: String, Hashable {
    case general, motion, phone, advanced
}

@MainActor
final class SettingsState: ObservableObject {
    static let shared = SettingsState()
    @Published var tab: SettingsTab = {
        switch DemoMode.page {
        case "settings-motion": return .motion
        case "settings-phone": return .phone
        case "settings-advanced": return .advanced
        default: return .general
        }
    }()
}

/// Opens the Settings window, optionally on a given tab.
struct OpenSettingsButton<Content: View>: View {
    let tab: SettingsTab?
    @ViewBuilder var label: Content

    var body: some View {
        if #available(macOS 14.0, *) {
            ModernOpenSettingsButton(tab: tab, label: label)
        } else {
            Button {
                if let tab { SettingsState.shared.tab = tab }
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            } label: { label }
        }
    }
}

@available(macOS 14.0, *)
private struct ModernOpenSettingsButton<Content: View>: View {
    @Environment(\.openSettings) private var openSettings
    let tab: SettingsTab?
    let label: Content

    var body: some View {
        Button {
            if let tab { SettingsState.shared.tab = tab }
            openSettings()
        } label: { label }
    }
}

/// Opens Settings on launch when screenshots of it are requested (OSMO_PAGE=settings…).
struct DemoSettingsOpener: View {
    var body: some View {
        if #available(macOS 14.0, *) {
            Opener()
        } else {
            Color.clear.onAppear {
                if DemoMode.page?.hasPrefix("settings") == true {
                    NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                }
            }
        }
    }

    @available(macOS 14.0, *)
    private struct Opener: View {
        @Environment(\.openSettings) private var openSettings
        var body: some View {
            Color.clear.onAppear {
                if DemoMode.page?.hasPrefix("settings") == true {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { openSettings() }
                }
            }
        }
    }
}

struct SettingsView: View {
    @ObservedObject private var state = SettingsState.shared

    var body: some View {
        TabView(selection: $state.tab) {
            GeneralSettings()
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(SettingsTab.general)
            MotionSettings()
                .tabItem { Label("Motion", systemImage: "timelapse") }
                .tag(SettingsTab.motion)
            PhoneSettings()
                .tabItem { Label("Phone", systemImage: "iphone") }
                .tag(SettingsTab.phone)
            ConsoleView()
                .tabItem { Label("Advanced", systemImage: "terminal") }
                .tag(SettingsTab.advanced)
        }
        .frame(width: 640, height: 560)
    }
}

struct GeneralSettings: View {
    @EnvironmentObject var store: GimbalStore

    var body: some View {
        Form {
            Section("Gimbal") {
                LabeledContent("Connection") {
                    GimbalMenu().fixedSize()
                }
                LabeledContent {
                    SnapSlider(value: $store.maxSpeed, range: 5...180, step: 5)
                } label: {
                    Text("Top speed")
                    Text("\(Int(store.maxSpeed))° per second")
                }
                LabeledContent {
                    Slider(value: $store.expo, in: 1...3)
                } label: {
                    Text("Smoothing")
                    Text("Higher gives finer control near the centre")
                }
                Toggle("Invert tilt", isOn: $store.invertPitch)
                Toggle("Control with the keyboard", isOn: $store.keyboardEnabled)
                Toggle("Show all Bluetooth devices", isOn: $store.showAllDevices)
            }
            Section {
                Picker("Portrait turns", selection: $store.portraitCounterClockwise) {
                    Text("Clockwise").tag(false)
                    Text("Counter-clockwise").tag(true)
                }
                Toggle(isOn: $store.swapTiltAndRoll) {
                    Text("Swap tilt and roll")
                    Text("Turn on if the portrait switch moves the phone up and down")
                }
                LabeledContent("Test the motors") {
                    HStack {
                        Button("Test Tilt") { store.testAxis(.tilt) }
                        Button("Test Roll") { store.testAxis(.roll) }
                    }
                    .disabled(!store.isReady)
                }
            } header: {
                Text("Landscape / Portrait")
            } footer: {
                Text("Test Tilt should nod the phone up and down, and Test Roll should turn it sideways. If they are the other way round, turn on Swap tilt and roll.")
                    .footerText()
            }
            Section("Keyboard Shortcuts") {
                LabeledContent("Pan and tilt", value: "Arrow keys or W A S D")
                LabeledContent("Roll", value: "Q  E")
                LabeledContent("Fine movement", value: "Hold Shift")
                LabeledContent("Recenter", value: "C")
                LabeledContent("Landscape / Portrait", value: "O")
                LabeledContent("Track subject", value: "T")
                LabeledContent("Stop", value: "Esc")
                LabeledContent("Phone shutter", value: "P")
            }
        }
        .formStyle(.grouped)
    }
}

final class PhoneSettingsModel: ObservableObject {
    @Published var keepAwake = false
}

struct PhoneSettings: View {
    @StateObject private var model = PhoneSettingsModel()
    @EnvironmentObject var phone: PhoneController

    static let installCommand = "brew install android-platform-tools scrcpy"

    var body: some View {
        Form {
            Section("Status") {
                LabeledContent("Phone") {
                    HStack(spacing: 6) {
                        Circle().fill(statusColor).frame(width: 8, height: 8)
                        Text(statusText)
                    }
                }
                if phone.devices.count > 1 {
                    Picker("Use", selection: $phone.selectedSerial) {
                        ForEach(phone.devices) { Text($0.displayName).tag(Optional($0.serial)) }
                    }
                }
                LabeledContent("Android tools") {
                    Text(phone.adbPath == nil ? "Not installed" : (phone.scrcpyPath == nil ? "adb only (install scrcpy for live view)" : "Installed"))
                        .foregroundStyle(.secondary)
                }
            }

            Section {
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
                SetupStep(number: 2, text: "On the phone, open Settings › About phone and tap Build number 7 times.")
                SetupStep(number: 3, text: "Open Settings › System › Developer options and turn on USB debugging.")
                SetupStep(number: 4, text: "Connect the USB cable and tap Allow on the phone.")
            } header: {
                Text("Setup")
            } footer: {
                Text("The install needs Homebrew (brew.sh). Unlock the phone before using the camera controls.").footerText()
            }

            Section("Camera") {
                Picker("Shutter", selection: $phone.shutterKey) {
                    ForEach(PhoneController.ShutterKey.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Keep phone screen on while plugged in", isOn: Binding(get: { model.keepAwake },
                                                                            set: { model.keepAwake = $0; phone.keepAwake($0) }))
                    .disabled(phone.readyDevice == nil)
            }
        }
        .formStyle(.grouped)
    }

    private var statusColor: Color {
        switch phone.device?.state {
        case .ready: return .green
        case .unauthorized: return .orange
        default: return .secondary
        }
    }

    private var statusText: String {
        if phone.adbPath == nil { return "Install the Android tools first" }
        guard let device = phone.device else { return "Not connected" }
        switch device.state {
        case .ready: return "\(device.displayName) connected"
        case .unauthorized: return "Tap Allow on the phone"
        case .offline: return "Offline — reconnect the cable"
        case let .other(state): return state
        }
    }
}
#endif
