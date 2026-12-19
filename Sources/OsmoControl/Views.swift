#if os(macOS)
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

                Text("Arrows/WASD pan & tilt · Q/E roll · Shift precise · C recenter · Esc stop")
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
    @Binding var vector: CGVector
    @State private var knob: CGSize = .zero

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
    @EnvironmentObject var store: GimbalStore
    @State private var yaw = 0.0
    @State private var pitch = 0.0
    @State private var roll = 0.0
    @State private var duration = 2.0
    @State private var mode: RotationMode = .absolute

    var body: some View {
        Panel(title: "Move to angle", systemImage: "angle") {
            VStack(alignment: .leading, spacing: 10) {
                Picker("Mode", selection: $mode) {
                    Text("Absolute").tag(RotationMode.absolute)
                    Text("Relative").tag(RotationMode.relative)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Grid(alignment: .leading, verticalSpacing: 6) {
                    angleRow("Yaw (pan)", $yaw, -180...180)
                    angleRow("Pitch (tilt)", $pitch, -90...90)
                    angleRow("Roll", $roll, -45...45)
                    GridRow {
                        Text("Duration")
                        Slider(value: $duration, in: 0.1...GimbalProtocol.maxDuration)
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
    @EnvironmentObject var store: GimbalStore
    @State private var degrees = 90.0
    @State private var minutes = 1.0
    @State private var tilt = 0.0

    var seconds: Double { minutes * 60 }

    var body: some View {
        Panel(title: "Timed pan (time-lapse)", systemImage: "timer") {
            VStack(alignment: .leading, spacing: 10) {
                Grid(alignment: .leading, verticalSpacing: 6) {
                    GridRow {
                        Text("Pan")
                        Slider(value: $degrees, in: -360...360, step: 5)
                        Text("\(Int(degrees))°").monospacedDigit().frame(width: 60, alignment: .trailing)
                    }
                    GridRow {
                        Text("Tilt")
                        Slider(value: $tilt, in: -90...90, step: 5)
                        Text("\(Int(tilt))°").monospacedDigit().frame(width: 60, alignment: .trailing)
                    }
                    GridRow {
                        Text("Over")
                        Slider(value: $minutes, in: 0.25...30, step: 0.25)
                        Text(minutes < 1 ? "\(Int(seconds)) s" : String(format: "%.2g min", minutes))
                            .monospacedDigit().frame(width: 60, alignment: .trailing)
                    }
                }
                .font(.callout)
                Text(String(format: "%.2f°/s pan, %.2f°/s tilt", degrees / seconds, tilt / seconds))
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    if let remaining = store.timedPanRemaining {
                        Button("Cancel") { store.stopMotion() }
                        Text("\(Int(remaining)) s left").monospacedDigit().foregroundStyle(.secondary)
                    } else {
                        Button("Start") {
                            store.startTimedPan(yawSpeed: degrees / seconds, pitchSpeed: tilt / seconds, seconds: seconds)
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

// MARK: - Console

struct ConsolePanel: View {
    @EnvironmentObject var store: GimbalStore
    @State private var command = ""
    @State private var showStats = false

    var body: some View {
        Panel(title: "Console", systemImage: "terminal") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Toggle("Log incoming packets", isOn: $store.logIncomingPackets).toggleStyle(.checkbox)
                    Toggle("Packet stats", isOn: $showStats).toggleStyle(.checkbox)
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
                    TextField("04 0c 00 00 00 00 00 00 80 05   (cmdSet cmdId payload…)  or  raw 55 …", text: $command)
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
