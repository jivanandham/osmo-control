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

    enum State: Equatable { case off, selecting, searching, calibrating, tracking, lost, failed }

    @Published private(set) var mode: Mode = .face
    @Published private(set) var state: State = .off
    /// The subject in the picture, normalised to 0…1 with the origin at the top left.
    @Published private(set) var box: CGRect?

    /// Multiplies how quickly the gimbal turns towards the subject.
    @Published var responsiveness: Double = SubjectTracker.stored("trackResponsiveness", 1.0) {
        didSet { UserDefaults.standard.set(responsiveness, forKey: "trackResponsiveness") }
    }

    /// How the subject moves in the picture per degree of pan and tilt, measured by nudging the
    /// gimbal. Columns: pan, tilt. Rows: x, y (Vision coordinates). This takes care of mirrored
    /// selfie previews, sideways pictures and front or back lenses without any guessing.
    private struct Response {
        let xPerPan, xPerTilt, yPerPan, yPerTilt: Double
        var determinant: Double { xPerPan * yPerTilt - xPerTilt * yPerPan }
    }

    private weak var store: GimbalStore?
    private weak var stream: PhoneStream?
    private let engine = TrackingEngine()
    private var smoothed = (yaw: 0.0, pitch: 0.0)
    private var lastSeen = Date.distantPast
    private var center: CGPoint?
    private var response: Response?
    /// Measured responses, per view, lens and picture size, kept until the app quits.
    private var learned: [String: Response] = [:]
    private var calibration: Task<Void, Never>?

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
        case .calibrating: return "Learning directions · hold still"
        case .tracking: return "Tracking \(mode.title.lowercased())"
        case .lost: return mode == .object ? "Lost the subject · drag a new box" : "Lost · looking again…"
        case .failed: return "Couldn't learn directions · keep the subject in view and try again"
        }
    }

    // MARK: Control

    func start(_ mode: Mode) {
        cancelCalibration()
        self.mode = mode
        box = nil
        center = nil
        smoothed = (0, 0)
        response = nil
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
        cancelCalibration()
        mode = .object
        box = rect
        center = nil
        smoothed = (0, 0)
        lastSeen = Date()
        state = .searching
        // Vision's origin is the bottom left.
        engine.configure(.object(CGRect(x: rect.minX, y: 1 - rect.maxY, width: rect.width, height: rect.height)))
    }

    func stop() {
        cancelCalibration()
        state = .off
        box = nil
        engine.configure(.idle)
        store?.clearTracking()
    }

    /// Forgets the measured directions; the next start measures them again.
    func recalibrate() {
        learned.removeAll()
        if isOn { start(mode) }
    }

    var hasLearnedDirections: Bool { !learned.isEmpty }

    private func cancelCalibration() {
        calibration?.cancel()
        calibration = nil
    }

    // MARK: Results

    private func handle(_ result: TrackingEngine.Result) {
        guard state != .off, state != .selecting, state != .failed else { return }
        guard let found = result.box else {
            center = nil
            guard state != .calibrating else { return }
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
        center = CGPoint(x: found.midX, y: found.midY)
        box = CGRect(x: found.minX, y: 1 - found.maxY, width: found.width, height: found.height)

        switch state {
        case .calibrating:
            return
        case .searching, .lost:
            let key = viewKey(result.imageSize)
            if let known = response ?? learned[key] {
                response = known
                state = .tracking
            } else {
                calibrate(key: key)
                return
            }
        default:
            break
        }
        steer(toward: CGPoint(x: found.midX, y: found.midY))
    }

    private func viewKey(_ size: CGSize) -> String {
        guard let stream else { return "\(Int(size.width))x\(Int(size.height))" }
        return "\(stream.source.rawValue)-\(stream.backCamera)-\(Int(size.width))x\(Int(size.height))"
    }

    /// Nudges the gimbal a few degrees in pan, then in tilt, and watches where the subject goes.
    private func calibrate(key: String) {
        guard let store, store.isReady else { return }
        state = .calibrating
        store.clearTracking()
        calibration = Task { @MainActor [weak self] in
            await self?.runCalibration(key: key)
        }
    }

    private func runCalibration(key: String) async {
        let step = 8.0 // degrees
        guard await pause(0.3), let p0 = await settledPosition() else { return calibrationFailed() }
        nudge(pan: step, tilt: 0)
        guard await pause(1.1), let p1 = await settledPosition() else { nudge(pan: -step, tilt: 0); return calibrationFailed() }
        nudge(pan: -step, tilt: 0)
        guard await pause(1.1), let p2 = await settledPosition() else { return calibrationFailed() }
        nudge(pan: 0, tilt: step)
        guard await pause(1.1), let p3 = await settledPosition() else { nudge(pan: 0, tilt: -step); return calibrationFailed() }
        nudge(pan: 0, tilt: -step)
        guard await pause(0.9) else { return }

        let measured = Response(xPerPan: Double(p1.x - p0.x) / step, xPerTilt: Double(p3.x - p2.x) / step,
                                yPerPan: Double(p1.y - p0.y) / step, yPerTilt: Double(p3.y - p2.y) / step)
        // Expect roughly 1/60 of the picture per degree; refuse if the moves didn't register.
        guard abs(measured.determinant) > 0.00006 else { return calibrationFailed() }
        response = measured
        learned[key] = measured
        calibration = nil
        state = .tracking
    }

    /// False if the calibration was cancelled meanwhile.
    private func pause(_ seconds: Double) async -> Bool {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        return !Task.isCancelled
    }

    /// Where the subject is once the picture has caught up with the move.
    private func settledPosition() async -> CGPoint? {
        for _ in 0..<10 {
            if let c = center, Date().timeIntervalSince(lastSeen) < 0.3 { return c }
            guard await pause(0.1) else { return nil }
        }
        return nil
    }

    private func nudge(pan: Double, tilt: Double) {
        store?.rotate(yaw: pan, pitch: tilt, roll: 0, duration: 0.5, mode: .relative)
    }

    private func calibrationFailed() {
        guard !Task.isCancelled else { return } // stopped or restarted meanwhile
        calibration = nil
        state = .failed
        store?.clearTracking()
    }

    /// Turns at a speed proportional to how far off-centre the subject is, using the measured response.
    private func steer(toward point: CGPoint) {
        guard let store, let r = response else { return }
        if store.hasManualInput { smoothed = (0, 0); return } // a hand on the stick wins

        // Picture offset to remove, converted to degrees through the inverse response.
        let ex = Double(point.x - 0.5), ey = Double(point.y - 0.5)
        let det = r.determinant
        let yaw = -(r.yPerTilt * ex - r.xPerTilt * ey) / det
        let pitch = -(-r.yPerPan * ex + r.xPerPan * ey) / det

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
    /// Which way up the picture is; found by looking for the subject at each rotation.
    private var orientation: CGImagePropertyOrientation = .up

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
            func detect(_ orientation: CGImagePropertyOrientation) -> [CGRect] {
                let request: VNImageBasedRequest
                if case .face = target { request = VNDetectFaceRectanglesRequest() } else { request = VNDetectHumanRectanglesRequest() }
                let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: orientation, options: [:])
                guard (try? handler.perform([request])) != nil else { return [] }
                let observations = (request.results as [VNObservation]?) ?? []
                return observations.compactMap { ($0 as? VNDetectedObjectObservation)?.boundingBox }
                    .map { Self.toPicture($0, from: orientation) }
            }
            // Faces are only found upright, so when the picture is sideways try the other rotations.
            var boxes = detect(orientation)
            if boxes.isEmpty {
                for other in [CGImagePropertyOrientation.up, .right, .left, .down] where other != orientation {
                    boxes = detect(other)
                    if !boxes.isEmpty { orientation = other; break }
                }
            }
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

    /// Converts a normalised box from Vision's rotated view back to the picture as received
    /// (both with the origin at the bottom left).
    static func toPicture(_ r: CGRect, from orientation: CGImagePropertyOrientation) -> CGRect {
        func point(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
            switch orientation {
            case .right, .rightMirrored: return CGPoint(x: 1 - v, y: u) // picture needs a clockwise turn
            case .left, .leftMirrored: return CGPoint(x: v, y: 1 - u)   // picture needs an anticlockwise turn
            case .down, .downMirrored: return CGPoint(x: 1 - u, y: 1 - v)
            default: return CGPoint(x: u, y: v)
            }
        }
        let a = point(r.minX, r.minY), b = point(r.maxX, r.maxY)
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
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
                if tracker.hasLearnedDirections {
                    Divider()
                    Button("Learn Directions Again") { tracker.recalibrate() }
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
