#if os(macOS)
import AppKit
import CoreVideo
import SwiftUI
import Vision

/// Automatic framing in the style of Apple's Center Stage: finds the people in the phone's
/// picture and smoothly crops and zooms to keep them framed. Nothing moves mechanically, so it
/// doesn't depend on which way the gimbal's motors turn.
@MainActor
final class CenterStage: ObservableObject {
    enum Framing: String, CaseIterable, Identifiable {
        case tight, medium, wide
        var id: String { rawValue }
        var title: String {
            switch self {
            case .tight: return "Close"
            case .medium: return "Medium"
            case .wide: return "Wide"
            }
        }
        /// Share of the frame's height taken by the faces.
        var faceShare: CGFloat {
            switch self {
            case .tight: return 0.42
            case .medium: return 0.28
            case .wide: return 0.18
            }
        }
    }

    @Published private(set) var isOn = false
    /// True while at least one person is in view.
    @Published private(set) var hasPeople = false
    @Published var framing = Framing(rawValue: UserDefaults.standard.string(forKey: "centerStageFraming") ?? "") ?? .medium {
        didSet { UserDefaults.standard.set(framing.rawValue, forKey: "centerStageFraming") }
    }

    private weak var stream: PhoneStream?
    private let engine = FaceFinder()
    private static let full = CGRect(x: 0, y: 0, width: 1, height: 1)
    private var target = CenterStage.full
    private var current = CenterStage.full
    private var lastPeople = Date.distantPast
    private var timer: Timer?

    init(stream: PhoneStream) {
        self.stream = stream
        engine.onResult = { [weak self] result in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handle(result) }
            }
        }
        let engine = engine
        stream.frameTap.analyzer = { engine.submit($0) }
        if DemoMode.isOn && DemoMode.page == "main" {
            isOn = true
            hasPeople = true
        }
    }

    func toggle() { isOn ? stop() : start() }

    func start() {
        isOn = true
        hasPeople = false
        engine.isActive = true
        startTimer()
    }

    func stop() {
        isOn = false
        hasPeople = false
        engine.isActive = false
        target = Self.full // glide back out, then the timer stops itself
    }

    // MARK: Framing

    private func handle(_ result: FaceFinder.Result) {
        guard isOn else { return }
        guard let people = result.people else {
            // Keep the last framing for a moment, then zoom back out.
            if Date().timeIntervalSince(lastPeople) > 2.5 {
                hasPeople = false
                target = Self.full
            }
            return
        }
        lastPeople = Date()
        hasPeople = true
        let wanted = frame(around: people, imageSize: result.imageSize, upright: result.upright)
        // Like Center Stage, stay put for small movements and re-frame only when it matters.
        let moved = hypot(wanted.midX - target.midX, wanted.midY - target.midY) > target.width * 0.1
        let resized = abs(wanted.width / target.width - 1) > 0.15
        if moved || resized { target = wanted }
    }

    /// A crop with the picture's own shape (equal share of width and height) around `people`,
    /// which is in picture coordinates with the origin at the top left.
    private func frame(around people: CGRect, imageSize: CGSize, upright: Bool) -> CGRect {
        let aspect = imageSize.height > 0 ? imageSize.width / imageSize.height : 16 / 9
        // Faces fill `faceShare` of the height, everyone fits across with some room.
        var size = max(people.height / framing.faceShare, people.width * 1.5 + 0.08 / aspect)
        size = min(1, max(0.3, size))
        var midX = people.midX
        // Leave head room: faces sit a little above the middle when the picture is upright.
        var midY = people.midY + (upright ? size * 0.12 : 0)
        midX = min(1 - size / 2, max(size / 2, midX))
        midY = min(1 - size / 2, max(size / 2, midY))
        return CGRect(x: midX - size / 2, y: midY - size / 2, width: size, height: size)
    }

    private func startTimer() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.step() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Eases the crop towards the target, about a second to settle, like a camera operator.
    private func step() {
        let k: CGFloat = 0.045
        current = CGRect(x: current.minX + (target.minX - current.minX) * k,
                         y: current.minY + (target.minY - current.minY) * k,
                         width: current.width + (target.width - current.width) * k,
                         height: current.height + (target.height - current.height) * k)
        let settled = abs(current.minX - target.minX) + abs(current.minY - target.minY)
            + abs(current.width - target.width) < 0.0005
        if settled { current = target }
        stream?.setCrop(current)
        if !isOn && settled && current == Self.full {
            timer?.invalidate()
            timer = nil
        }
    }
}

// MARK: - Vision (background queue)

/// Finds faces (or, when nobody faces the camera, upper bodies) in the newest frame,
/// dropping frames while busy so it never falls behind.
final class FaceFinder: @unchecked Sendable {
    struct Result {
        /// Everyone together, in picture coordinates with the origin at the top left; nil if nobody.
        let people: CGRect?
        let imageSize: CGSize
        /// False when the picture is sideways (faces were found only after rotating it).
        let upright: Bool
    }

    var onResult: ((Result) -> Void)?

    var isActive: Bool {
        get { lock.lock(); defer { lock.unlock() }; return active }
        set { lock.lock(); active = newValue; lock.unlock() }
    }

    private let queue = DispatchQueue(label: "osmo.centerstage", qos: .userInitiated)
    private let lock = NSLock()
    private var active = false
    private var busy = false
    private var lastSubmit: CFAbsoluteTime = 0
    /// Used only on `queue`: which way up the picture is, found by trying each rotation.
    private var orientation: CGImagePropertyOrientation = .up

    /// Called on the stream thread for every decoded frame.
    func submit(_ buffer: CVPixelBuffer) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        guard active, !busy, now - lastSubmit >= 1.0 / 15 else { lock.unlock(); return }
        busy = true
        lastSubmit = now
        lock.unlock()

        queue.async { [self] in
            let result = process(buffer)
            lock.lock()
            busy = false
            let stillActive = active
            lock.unlock()
            if stillActive { onResult?(result) }
        }
    }

    private func process(_ buffer: CVPixelBuffer) -> Result {
        let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        func detect(_ request: VNImageBasedRequest, _ orientation: CGImagePropertyOrientation) -> [CGRect] {
            let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: orientation, options: [:])
            guard (try? handler.perform([request])) != nil else { return [] }
            let observations = (request.results as [VNObservation]?) ?? []
            return observations.compactMap { ($0 as? VNDetectedObjectObservation)?.boundingBox }
                .map { Self.toPicture($0, from: orientation) }
        }

        // Faces are only found upright, so if none are found try the picture's other rotations.
        var boxes = detect(VNDetectFaceRectanglesRequest(), orientation)
        if boxes.isEmpty {
            for other in [CGImagePropertyOrientation.up, .right, .left, .down] where other != orientation {
                boxes = detect(VNDetectFaceRectanglesRequest(), other)
                if !boxes.isEmpty { orientation = other; break }
            }
        }
        // Nobody facing the camera: use upper bodies, treating their top part as the head.
        if boxes.isEmpty {
            boxes = detect(VNDetectHumanRectanglesRequest(), orientation).map { body in
                CGRect(x: body.minX + body.width * 0.25, y: body.maxY - body.height * 0.4,
                       width: body.width * 0.5, height: body.height * 0.4)
            }
        }
        guard var union = boxes.first else { return Result(people: nil, imageSize: size, upright: orientation == .up) }
        for box in boxes.dropFirst() { union = union.union(box) }
        // Vision's origin is the bottom left; the crop's is the top left.
        let people = CGRect(x: union.minX, y: 1 - union.maxY, width: union.width, height: union.height)
        return Result(people: people, imageSize: size, upright: orientation == .up)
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
}

// MARK: - Controls

/// The Center Stage switch in the preview's control bar.
struct CenterStageButton: View {
    @EnvironmentObject var centerStage: CenterStage

    var body: some View {
        if centerStage.isOn {
            button.buttonStyle(.borderedProminent)
        } else {
            button.buttonStyle(.bordered)
        }
    }

    private var button: some View {
        Button {
            centerStage.toggle()
        } label: {
            Label("Center Stage", systemImage: "person.crop.rectangle")
        }
        .help(centerStage.isOn ? "Turn off Center Stage (T)" : "Keep people framed automatically (T)")
    }
}

/// Small status label on the preview while Center Stage is on.
struct CenterStageBadge: View {
    @EnvironmentObject var centerStage: CenterStage

    var body: some View {
        if centerStage.isOn {
            VStack {
                HStack {
                    Spacer()
                    Label(centerStage.hasPeople ? "Center Stage" : "Center Stage · looking for people",
                          systemImage: "person.crop.rectangle")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.black.opacity(0.5), in: Capsule())
                }
                Spacer()
            }
            .padding(10)
            .allowsHitTesting(false)
        }
    }
}
#endif
