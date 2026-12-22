#if os(macOS)
import AppKit
import OsmoKit
import SwiftUI

// MARK: - Models

/// Fades the floating controls out a few seconds after the pointer stops, like QuickTime Player.
@MainActor
final class HUDModel: ObservableObject {
    @Published private(set) var visible = true
    /// Hide only while video is playing.
    var autoHide = false { didSet { poke() } }
    /// True while the pointer is over the controls themselves.
    var pinned = false { didSet { poke() } }
    /// True while the gimbal stick is held.
    var held = false { didSet { poke() } }
    private var hideTask: Task<Void, Never>?

    func poke() {
        if !visible { withAnimation(.easeOut(duration: 0.2)) { visible = true } }
        hideTask?.cancel()
        guard autoHide, !pinned, !held, !DemoMode.isOn else { return }
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, !Task.isCancelled, self.autoHide, !self.pinned, !self.held else { return }
            withAnimation(.easeInOut(duration: 0.6)) { self.visible = false }
        }
    }
}

/// A short message at the top of the video that fades away on its own.
@MainActor
final class ToastModel: ObservableObject {
    @Published private(set) var text: String?
    /// The file the message is about, offered with a Show button.
    @Published private(set) var file: URL?
    private var hideTask: Task<Void, Never>?

    func show(_ message: String, file: URL? = nil) {
        withAnimation(.easeOut(duration: 0.2)) {
            text = message
            self.file = file
        }
        hideTask?.cancel()
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: file == nil ? 3_000_000_000 : 5_000_000_000)
            guard let self, !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.4)) { self.text = nil }
        }
    }
}

/// White flash over the picture when the Mac saves a photo.
@MainActor
final class FlashModel: ObservableObject {
    @Published private(set) var opacity = 0.0

    func fire() {
        opacity = 0.7
        withAnimation(.easeOut(duration: 0.35)) { opacity = 0 }
    }
}

final class PopoverModel: ObservableObject {
    @Published var isShown = false
}

// MARK: - Main window

/// The video fills the window; the few controls float over it and step aside when not needed.
struct ContentView: View {
    @EnvironmentObject var phone: PhoneController
    @EnvironmentObject var stream: PhoneStream
    @StateObject private var hud = HUDModel()
    @StateObject private var toast = ToastModel()
    @StateObject private var flash = FlashModel()

    var body: some View {
        ZStack {
            Color.black
            VideoStage()
            Color.white.opacity(flash.opacity).allowsHitTesting(false)

            VStack(spacing: 0) {
                TopStatus(toast: toast)
                Spacer(minLength: 0)
                ZStack(alignment: .bottom) {
                    HStack(alignment: .bottom) {
                        GimbalDock(hud: hud)
                        Spacer(minLength: 0)
                    }
                    ControlBar()
                }
                .onHover { hud.pinned = $0 }
                .opacity(hud.visible ? 1 : 0)
                .allowsHitTesting(hud.visible)
            }
            .padding(16)
        }
        .onContinuousHover { _ in hud.poke() }
        .onReceive(stream.$state) { hud.autoHide = ($0 == .streaming) }
        .onReceive(phone.$lastMessage.dropFirst()) { message in
            guard let message else { return }
            toast.show(message, file: message.hasSuffix(" saved") ? stream.lastSaved : nil)
        }
        .onReceive(stream.$flashes.dropFirst()) { _ in flash.fire() }
        .frame(minWidth: 760, minHeight: 480)
        .navigationTitle("Osmo Control")
        .toolbarBackground(Color.black, for: .windowToolbar)
        .preferredColorScheme(.dark) // the picture is the only bright thing in the window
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

// MARK: - Video

/// The picture, or a calm card explaining what's needed when there isn't one yet.
struct VideoStage: View {
    @EnvironmentObject var phone: PhoneController
    @EnvironmentObject var stream: PhoneStream

    var body: some View {
        ZStack {
            if DemoMode.isOn && stream.hasPicture {
                DemoPicture()
            } else {
                PhoneVideoView(stream: stream)
                    .opacity(stream.hasPicture ? 1 : 0)
                    .animation(.easeInOut(duration: 0.3), value: stream.hasPicture)
            }
            if stream.hasPicture {
                if stream.state == .starting || stream.state == .reconnecting {
                    // Keep showing the last picture; just say what's happening.
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(stream.state == .reconnecting ? "Reconnecting…" : "Switching…")
                    }
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.55), in: Capsule())
                    .transition(.opacity)
                }
            } else {
                StatusCard()
            }
        }
        .animation(.easeInOut(duration: 0.25), value: stream.state)
    }
}

struct StatusCard: View {
    @EnvironmentObject var phone: PhoneController
    @EnvironmentObject var stream: PhoneStream

    var body: some View {
        VStack(spacing: 12) {
            switch stream.state {
            case .starting, .reconnecting:
                ProgressView().controlSize(.large).tint(.white)
                Text(stream.state == .reconnecting ? "Reconnecting…"
                                                   : "Connecting to \(phone.readyDevice?.displayName ?? "the phone")…")
                    .foregroundStyle(.white.opacity(0.8))
            case let .failed(message):
                Image(systemName: "exclamationmark.triangle").font(.system(size: 34)).foregroundStyle(.yellow)
                Text(message).multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.85)).frame(maxWidth: 420)
                Button("Try Again") { stream.start(phone: phone) }
                    .buttonStyle(.borderedProminent)
            default:
                Image(systemName: icon)
                    .font(.system(size: 44, weight: .ultraLight))
                    .foregroundStyle(.white.opacity(0.55))
                Text(title).font(.title3.weight(.medium)).foregroundStyle(.white.opacity(0.9))
                Text(detail).multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.6)).frame(maxWidth: 380)
                if phone.readyDevice != nil && phone.scrcpyPath != nil {
                    Button("Turn Camera On") { stream.start(phone: phone) }
                        .buttonStyle(.borderedProminent)
                } else {
                    OpenSettingsButton(tab: .phone) { Text("Set Up…") }
                }
            }
        }
        .padding(28)
    }

    private var icon: String {
        phone.readyDevice == nil ? "iphone.slash" : (phone.scrcpyPath == nil ? "arrow.down.circle" : "video.slash")
    }

    private var title: String {
        if phone.readyDevice == nil { return "Connect Your Phone" }
        if phone.scrcpyPath == nil { return "One More Step" }
        return "Camera Is Off"
    }

    private var detail: String {
        if phone.adbPath == nil { return "Install the free Android tools, then plug the phone in by USB." }
        if phone.readyDevice == nil {
            switch phone.device?.state {
            case .unauthorized: return "Tap Allow on the phone's USB debugging prompt."
            case .offline: return "Unplug and reconnect the USB cable."
            default: return "Plug it in by USB with USB debugging turned on. The camera appears here by itself."
            }
        }
        if phone.scrcpyPath == nil { return "Install scrcpy to see the phone's camera here." }
        return "Turn the camera back on to see it here."
    }
}

// MARK: - Top status

struct TopStatus: View {
    @EnvironmentObject var store: GimbalStore
    @EnvironmentObject var phone: PhoneController
    @EnvironmentObject var stream: PhoneStream
    @ObservedObject var toast: ToastModel

    var body: some View {
        ZStack(alignment: .top) {
            HStack(alignment: .top, spacing: 8) {
                if let since = stream.recordingSince { RecordingBadge(since: since) }
                if let remaining = store.timedPanRemaining {
                    HStack(spacing: 8) {
                        Image(systemName: "timelapse")
                        Text("Time-lapse · \(Int(remaining)) s").monospacedDigit()
                        Button {
                            store.stopMotion()
                            phone.stopIntervalCapture()
                        } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .help("Stop the time-lapse")
                    }
                    .pill()
                }
                Spacer(minLength: 0)
                CenterStageBadge()
            }
            if let text = toast.text {
                HStack(spacing: 10) {
                    Text(text)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    if let file = toast.file {
                        Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                            .buttonStyle(.plain)
                            .foregroundStyle(.yellow)
                            .help("Show in Finder")
                    }
                }
                .frame(maxWidth: 420)
                .fixedSize(horizontal: false, vertical: true)
                .pill()
                .transition(.move(edge: .top).combined(with: .opacity))
                .allowsHitTesting(toast.file != nil)
            }
        }
    }
}

extension View {
    /// Small dark capsule used for status over the video.
    func pill() -> some View {
        font(.callout.weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.black.opacity(0.55), in: Capsule())
    }
}

// MARK: - Control bar

/// Photo/Video, the shutter, Center Stage and a menu with everything else.
struct ControlBar: View {
    @EnvironmentObject var phone: PhoneController
    @EnvironmentObject var stream: PhoneStream
    @EnvironmentObject var centerStage: CenterStage

    var body: some View {
        HStack(spacing: 20) {
            Picker("Mode", selection: Binding(get: { phone.videoMode }, set: { phone.openCamera(video: $0) })) {
                Text("Photo").tag(false)
                Text("Video").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 138)
            .help(stream.capturesOnMac ? "Photos and videos are saved on the Mac" : "The phone's Camera app saves photos and videos")

            CaptureButton(video: phone.videoMode, recording: stream.recordingSince != nil) { phone.shutter() }
                .disabled(phone.readyDevice == nil)
                .help(shutterHelp)

            HStack(spacing: 12) {
                IconToggle(icon: "person.crop.rectangle", isOn: centerStage.isOn) { centerStage.toggle() }
                    .help(centerStage.isOn ? "Turn off Center Stage (T)" : "Center Stage: keep people framed (T)")
                IconToggle(icon: "arrow.triangle.2.circlepath.camera", isOn: false) { stream.flipCamera() }
                    .disabled(stream.source != .cameraOnly || phone.readyDevice == nil)
                    .opacity(stream.source == .cameraOnly && phone.readyDevice != nil ? 1 : 0.4)
                    .help(flipHelp)
                    .accessibilityLabel("Switch camera")
                MoreMenu()
            }
            .frame(width: 138)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.08)))
        .shadow(color: .black.opacity(0.3), radius: 12, y: 4)
    }

    private var flipHelp: String {
        if stream.source == .cameraApp { return "In Camera App view, use the switch button in the phone's picture" }
        return stream.backCamera ? "Switch to the front camera" : "Switch to the back camera"
    }

    private var shutterHelp: String {
        if phone.readyDevice == nil { return "Connect your phone by USB" }
        let place = stream.capturesOnMac ? "on the Mac" : "on the phone"
        return phone.videoMode ? "Start or stop recording \(place) (P)" : "Take a photo \(place) (P)"
    }
}

/// Camera-style shutter: a white ring around a white (photo) or red (video) disc that turns
/// into a red square while recording.
struct CaptureButton: View {
    let video: Bool
    let recording: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().strokeBorder(.white.opacity(isEnabled ? 0.95 : 0.4), lineWidth: 3)
                RoundedRectangle(cornerRadius: recording ? 5 : 21, style: .continuous)
                    .fill(video ? Color.red : Color.white)
                    .frame(width: recording ? 22 : 42, height: recording ? 22 : 42)
                    .opacity(isEnabled ? 1 : 0.4)
            }
            .frame(width: 54, height: 54)
            .contentShape(Circle())
            .animation(.spring(response: 0.3, dampingFraction: 0.75), value: recording)
            .animation(.easeInOut(duration: 0.2), value: video)
        }
        .buttonStyle(PressableStyle())
        .accessibilityLabel(video ? (recording ? "Stop recording" : "Record") : "Take photo")
    }
}

/// Shrinks a little while pressed.
struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Round icon button that lights up when on.
struct IconToggle: View {
    let icon: String
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(isOn ? Color.black : Color.white)
                .frame(width: 38, height: 38)
                .background(Circle().fill(isOn ? Color.yellow : Color.white.opacity(0.14)))
                .animation(.easeInOut(duration: 0.2), value: isOn)
        }
        .buttonStyle(PressableStyle())
    }
}

/// Everything that isn't needed every minute.
struct MoreMenu: View {
    @EnvironmentObject var phone: PhoneController
    @EnvironmentObject var stream: PhoneStream

    var body: some View {
        Menu {
            Picker("View", selection: Binding(get: { stream.source }, set: { newValue in
                guard newValue != stream.source else { return }
                stream.source = newValue
                if stream.state != .idle { stream.start(phone: phone) }
            })) {
                Text("Camera Only · saves on the Mac").tag(PhoneStream.Source.cameraOnly)
                Text("Camera App · saves on the phone").tag(PhoneStream.Source.cameraApp)
            }
            .pickerStyle(.inline)

            if stream.source == .cameraApp {
                Button("Phone Back") { phone.press(.back) }
                Button("Phone Home") { phone.press(.home) }
            }

            Divider()
            if stream.isActive {
                Button("Turn Camera Off") { stream.userStop() }
            } else {
                Button("Turn Camera On") { stream.start(phone: phone) }
                    .disabled(phone.readyDevice == nil || phone.scrcpyPath == nil)
            }
            Button("Open in Separate Window") {
                stream.userStop()
                phone.startLiveView(stream.source == .cameraApp ? .mirror : .camera(back: stream.backCamera, record: false))
            }
            .disabled(phone.readyDevice == nil || phone.scrcpyPath == nil)

            Divider()
            Menu("Copy Phone Photos to Mac") {
                ForEach([1, 5, 10, 20], id: \.self) { count in
                    Button("Latest \(count)") { phone.fetchLatest(count: count) }
                }
            }
            .disabled(phone.readyDevice == nil || phone.isBusy)
            Button("Show Saved Photos") { show(phone.mediaFolder) }
            Button("Show Saved Videos") {
                show(FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("Osmo Control", isDirectory: true))
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(Circle().fill(Color.white.opacity(0.14)))
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(PressableStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More")
    }

    private func show(_ folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }
}

// MARK: - Gimbal

/// A small stick in the corner when the gimbal is connected, otherwise a button to connect it.
struct GimbalDock: View {
    @EnvironmentObject var store: GimbalStore
    @ObservedObject var hud: HUDModel
    @StateObject private var connect = PopoverModel()

    var body: some View {
        if store.isReady {
            HStack(spacing: 10) {
                JoystickPad(vector: $store.padVector)
                    .frame(width: 104, height: 104)
                VStack(spacing: 10) {
                    SmallRoundButton(icon: "scope") { store.recenter() }
                        .help("Recenter (C)")
                    SmallRoundButton(icon: "stop.fill") { store.stopMotion() }
                        .help("Stop (Esc)")
                }
            }
            // Keep the controls while the stick is held, even if the pointer strays off it.
            .onChange(of: store.padVector != .zero) { hud.held = $0 }
            .transition(.scale(scale: 0.9).combined(with: .opacity))
        } else {
            Button {
                connect.isShown.toggle()
                if !store.isScanning && !store.status.isConnecting { store.startScan() }
            } label: {
                HStack(spacing: 8) {
                    if store.status.isConnecting {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "camera.metering.center.weighted")
                    }
                    Text(store.status.isConnecting ? "Connecting…" : "Connect Gimbal")
                }
                .font(.callout.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(height: 34)
                .background(.ultraThinMaterial, in: Capsule())
            }
            .buttonStyle(PressableStyle())
            .popover(isPresented: $connect.isShown, arrowEdge: .top) {
                ConnectPanel()
            }
        }
    }
}

struct SmallRoundButton: View {
    let icon: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.12)))
        }
        .buttonStyle(PressableStyle())
    }
}
#endif
