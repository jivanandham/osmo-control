#if os(macOS)
import AppKit
import CoreVideo
import OsmoKit
import SwiftUI
import Vision

/// Keeps a face, a person or a chosen object in the middle of the picture by steering the gimbal.
/// Frames come from the in-app phone preview; Apple's Vision framework finds the subject.
@MainActor
final class SubjectTracker: ObservableObject {
    enum Mode: String, CaseIterable, Identifiable {
        case face, person, object
        var id: String { rawValue }
        var title: String {
            switch self {
            case .face: return "Face"
            case .person: return "Person"
            case .object: return "Object"
            }
        }
        var icon: String {
            switch self {
            case .face: return "face.smiling"
            case .person: return "figure.stand"
            case .object: return "viewfinder"
            }
        }
    }

    enum State: Equatable { case off, selecting, searching, tracking, lost }

    @Published private(set) var mode: Mode = .face
    @Published private(set) var state: State = .off
    /// The subject in the picture, normalised to 0…1 with the origin at the top left.
    @Published private(set) var box: CGRect?

    /// Multiplies how quickly the gimbal turns towards the subject.
    @Published var responsiveness: Double = SubjectTracker.stored("trackResponsiveness", 1.0) {
        didSet { UserDefaults.standard.set(responsiveness, forKey: "trackResponsiveness") }
    }
    @Published var reversePan = UserDefaults.standard.bool(forKey: "trackReversePan") {
        didSet { UserDefaults.standard.set(reversePan, forKey: "trackReversePan") }
    }
    @Published var reverseTilt = UserDefaults.standard.bool(forKey: "trackReverseTilt") {
        didSet { UserDefaults.standard.set(reverseTilt, forKey: "trackReverseTilt") }
    }
    @Published var swapAxes = UserDefaults.standard.bool(forKey: "trackSwapAxes") {
        didSet { UserDefaults.standard.set(swapAxes, forKey: "trackSwapAxes") }
    }

    private weak var store: GimbalStore?
    private weak var stream: PhoneStream?
    private let engine = TrackingEngine()
    private var smoothed = (yaw: 0.0, pitch: 0.0)
    private var lastSeen = Date.distantPast

    init(store: GimbalStore, stream: PhoneStream) {
        self.store = store
        self.stream = stream
        engine.onResult = { [weak self] result in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handle(result) }
            }
        }
        let engine = engine
        stream.pixelSink = { engine.submit($0) }
        if DemoMode.isOn && DemoMode.page == "main" {
            mode = .object
            state = .tracking
            box = CGRect(x: 0.655, y: 0.21, width: 0.13, height: 0.23)
        }
    }

    nonisolated private static func stored(_ key: String, _ fallback: Double) -> Double {
        UserDefaults.standard.object(forKey: key) as? Double ?? fallback
    }

    var isOn: Bool { state != .off }

    var statusText: String {
        switch state {
        case .off: return ""
        case .selecting: return "Drag a box around the subject"
        case .searching: return mode == .face ? "Looking for a face…" : "Looking for a person…"
        case .tracking: return "Tracking \(mode.title.lowercased())"
        case .lost: return mode == .object ? "Lost the subject · drag a new box" : "Lost · looking again…"
        }
    }

    // MARK: Control

    func start(_ mode: Mode) {
        self.mode = mode
        box = nil
        smoothed = (0, 0)
        store?.clearTracking()
        if mode == .object {
            state = .selecting
            engine.configure(.idle)
        } else {
            state = .searching
            engine.configure(mode == .face ? .face : .person)
        }
    }

    /// Starts again in the last mode, or stops if tracking is on.
    func toggle() {
        isOn ? stop() : start(mode)
    }

    /// `rect` is the box the user dragged, normalised with the origin at the top left.
    func select(_ rect: CGRect) {
        guard rect.width > 0.02, rect.height > 0.02 else { return }
        mode = .object
        box = rect
        smoothed = (0, 0)
        lastSeen = Date()
        state = .tracking
        // Vision's origin is the bottom left.
        engine.configure(.object(CGRect(x: rect.minX, y: 1 - rect.maxY, width: rect.width, height: rect.height)))
    }

    func stop() {
        state = .off
        box = nil
        engine.configure(.idle)
        store?.clearTracking()
    }

    // MARK: Results

    private func handle(_ result: TrackingEngine.Result) {
        guard state != .off, state != .selecting else { return }
        guard let found = result.box else {
            // Coast briefly through a missed frame, then hold still.
            smoothed = (smoothed.yaw * 0.5, smoothed.pitch * 0.5)
            if Date().timeIntervalSince(lastSeen) > 0.6 {
                if state == .tracking { state = .lost }
                smoothed = (0, 0)
                store?.clearTracking()
            } else {
                store?.setTracking(yaw: smoothed.yaw, pitch: smoothed.pitch)
            }
            return
        }
        lastSeen = Date()
        state = .tracking
        box = CGRect(x: found.minX, y: 1 - found.maxY, width: found.width, height: found.height)
        steer(toward: CGPoint(x: found.midX, y: found.midY), imageSize: result.imageSize)
    }

    /// Proportional control: turn at a speed proportional to how far off-centre the subject is.
    private func steer(toward point: CGPoint, imageSize: CGSize) {
        guard let store else { return }
        if store.hasManualInput { smoothed = (0, 0); return } // a hand on the stick wins

        let portraitImage = imageSize.height > imageSize.width
        // Rough field of view of a phone's main camera across the long and short side of the picture.
        let fovX = portraitImage ? 48.0 : 62.0
        let fovY = portraitImage ? 62.0 : 48.0
        var yaw = Double(point.x - 0.5) * fovX   // + : subject is right of centre
        var pitch = Double(point.y - 0.5) * fovY // + : subject is above centre (Vision's y points up)

        // The picture is sideways to the world when its shape doesn't match the gimbal's orientation
        // (e.g. a portrait-locked camera app while the phone is landscape).
        let sideways = portraitImage != (store.orientation == .portrait)
        if sideways != swapAxes { (yaw, pitch) = (pitch, -yaw) }

        // The front camera looks the other way, so both directions flip.
        if let stream, stream.source == .cameraOnly, !stream.backCamera { yaw = -yaw; pitch = -pitch }
        if reversePan { yaw = -yaw }
        if reverseTilt { pitch = -pitch }

        let deadZone = 1.5 // degrees: hold still when nearly centred
        let gain = 1.2 * responsiveness // per second
        let limit = min(store.maxSpeed, 90)
        func speed(_ error: Double) -> Double {
            abs(error) < deadZone ? 0 : min(limit, max(-limit, error * gain))
        }
        smoothed = (smoothed.yaw * 0.4 + speed(yaw) * 0.6, smoothed.pitch * 0.4 + speed(pitch) * 0.6)
        store.setTracking(yaw: smoothed.yaw, pitch: smoothed.pitch)
    }
}

// MARK: - Vision (background queue)

/// Runs Vision on the newest frame, dropping frames while busy so it never falls behind.
final class TrackingEngine: @unchecked Sendable {
    enum Target {
        case idle, face, person
        /// Initial box in Vision coordinates (origin bottom left).
        case object(CGRect)
    }

    struct Result {
        /// Vision coordinates (origin bottom left), nil when the subject isn't found.
        let box: CGRect?
        let imageSize: CGSize
    }

    var onResult: ((Result) -> Void)?

    private let queue = DispatchQueue(label: "osmo.tracking", qos: .userInitiated)
    private let lock = NSLock()
    private var target: Target = .idle
    private var generation = 0
    private var busy = false
    private var lastSubmit: CFAbsoluteTime = 0

    // Used only on `queue`.
    private var processedGeneration = -1
    private var sequence = VNSequenceRequestHandler()
    private var objectRequest: VNTrackObjectRequest?
    private var lastBox: CGRect?

    func configure(_ target: Target) {
        lock.lock()
        self.target = target
        generation += 1
        lock.unlock()
    }

    /// Called on the stream thread for every decoded frame.
    func submit(_ buffer: CVPixelBuffer) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        if case .idle = target { lock.unlock(); return }
        guard !busy, now - lastSubmit >= 1.0 / 20 else { lock.unlock(); return }
        busy = true
        lastSubmit = now
        let target = self.target
        let generation = self.generation
        lock.unlock()

        queue.async { [self] in
            let result = process(buffer, target: target, generation: generation)
            lock.lock()
            busy = false
            let current = self.generation
            lock.unlock()
            if generation == current, let result { onResult?(result) }
        }
    }

    private func process(_ buffer: CVPixelBuffer, target: Target, generation: Int) -> Result? {
        if generation != processedGeneration {
            processedGeneration = generation
            sequence = VNSequenceRequestHandler()
            objectRequest = nil
            lastBox = nil
        }
        let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))

        switch target {
        case .idle:
            return nil

        case .face, .person:
            let request: VNImageBasedRequest = {
                if case .face = target { return VNDetectFaceRectanglesRequest() }
                return VNDetectHumanRectanglesRequest()
            }()
            do {
                try VNImageRequestHandler(cvPixelBuffer: buffer, options: [:]).perform([request])
            } catch {
                return Result(box: nil, imageSize: size)
            }
            let observations = (request.results as [VNObservation]?) ?? []
            let boxes = observations.compactMap { ($0 as? VNDetectedObjectObservation)?.boundingBox }
            let chosen = pick(boxes)
            lastBox = chosen ?? lastBox
            return Result(box: chosen, imageSize: size)

        case let .object(initial):
            let request = objectRequest ?? {
                let r = VNTrackObjectRequest(detectedObjectObservation: VNDetectedObjectObservation(boundingBox: initial))
                r.trackingLevel = .accurate
                return r
            }()
            do {
                try sequence.perform([request], on: buffer)
            } catch {
                return Result(box: nil, imageSize: size)
            }
            guard let observation = ((request.results as [VNObservation]?)?.first) as? VNDetectedObjectObservation else {
                return Result(box: nil, imageSize: size)
            }
            request.inputObservation = observation
            objectRequest = request
            return Result(box: observation.confidence > 0.3 ? observation.boundingBox : nil, imageSize: size)
        }
    }

    /// Stays on the same subject: the box nearest the last one, or else the biggest.
    private func pick(_ boxes: [CGRect]) -> CGRect? {
        guard !boxes.isEmpty else { return nil }
        if let last = lastBox {
            func distance(_ r: CGRect) -> CGFloat { hypot(r.midX - last.midX, r.midY - last.midY) }
            if let nearest = boxes.min(by: { distance($0) < distance($1) }), distance(nearest) < 0.25 {
                return nearest
            }
        }
        return boxes.max { $0.width * $0.height < $1.width * $1.height }
    }
}

// MARK: - Overlay

final class SelectionDrag: ObservableObject {
    @Published var start: CGPoint?
    @Published var current: CGPoint?

    var rect: CGRect? {
        guard let start, let current else { return nil }
        return CGRect(x: min(start.x, current.x), y: min(start.y, current.y),
                      width: abs(current.x - start.x), height: abs(current.y - start.y))
    }
}

/// Draws the tracked box on the preview, and lets the user drag a box around an object.
struct TrackingOverlay: View {
    @EnvironmentObject var stream: PhoneStream
    @EnvironmentObject var tracker: SubjectTracker
    @StateObject private var drag = SelectionDrag()

    var body: some View {
        GeometryReader { geo in
            let video = videoRect(in: geo.size)
            ZStack(alignment: .topLeading) {
                if tracker.state == .selecting {
                    Color.black.opacity(0.25)
                        .contentShape(Rectangle())
                        .gesture(selectGesture(video: video))
                }
                if let box = tracker.box {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(tracker.state == .tracking ? Color.yellow : Color.white.opacity(0.5),
                                style: StrokeStyle(lineWidth: 2, dash: tracker.state == .tracking ? [] : [6, 4]))
                        .frame(width: box.width * video.width, height: box.height * video.height)
                        .position(x: video.minX + box.midX * video.width, y: video.minY + box.midY * video.height)
                        .animation(.linear(duration: 0.08), value: box)
                }
                if let rect = drag.rect {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(Color.yellow, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                }
                if tracker.isOn {
                    VStack {
                        HStack {
                            Spacer()
                            Label(tracker.statusText, systemImage: tracker.mode.icon)
                                .font(.callout.weight(.medium))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(.black.opacity(0.55), in: Capsule())
                        }
                        Spacer()
                    }
                    .padding(10)
                    .allowsHitTesting(false)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .allowsHitTesting(tracker.state == .selecting)
    }

    /// Where the aspect-fit picture sits inside the view.
    private func videoRect(in size: CGSize) -> CGRect {
        let video = stream.videoSize
        guard video.width > 0, video.height > 0 else { return CGRect(origin: .zero, size: size) }
        let scale = min(size.width / video.width, size.height / video.height)
        let shown = CGSize(width: video.width * scale, height: video.height * scale)
        return CGRect(x: (size.width - shown.width) / 2, y: (size.height - shown.height) / 2,
                      width: shown.width, height: shown.height)
    }

    private func selectGesture(video: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { value in
                drag.start = value.startLocation
                drag.current = value.location
            }
            .onEnded { _ in
                if let rect = drag.rect?.intersection(video), !rect.isNull, video.width > 0, video.height > 0 {
                    tracker.select(CGRect(x: (rect.minX - video.minX) / video.width,
                                          y: (rect.minY - video.minY) / video.height,
                                          width: rect.width / video.width,
                                          height: rect.height / video.height))
                }
                drag.start = nil
                drag.current = nil
            }
    }
}

/// The Track button in the preview's control bar.
struct TrackButton: View {
    @EnvironmentObject var tracker: SubjectTracker
    @EnvironmentObject var store: GimbalStore

    var body: some View {
        if tracker.isOn {
            Button {
                tracker.stop()
            } label: {
                Label("Stop Tracking", systemImage: "viewfinder")
            }
            .tint(.yellow)
            .help("Stop following the subject (T or Esc)")
        } else {
            Menu {
                ForEach(SubjectTracker.Mode.allCases) { mode in
                    Button { tracker.start(mode) } label: { Label(mode.title, systemImage: mode.icon) }
                }
            } label: {
                Label("Track", systemImage: "viewfinder")
            } primaryAction: {
                tracker.start(tracker.mode)
            }
            .fixedSize()
            .disabled(!store.isReady)
            .help(store.isReady ? "Keep a face, a person or an object centred (T)"
                                : "Connect the gimbal to track a subject")
        }
    }
}
#endif
