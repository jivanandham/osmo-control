#if os(macOS)
import AppKit
import AVFoundation
import Combine
import CoreImage
import CoreMedia
import Darwin
import ImageIO
import OsmoKit
import SwiftUI
import VideoToolbox

/// Shows the phone's screen or camera inside the app: starts `scrcpy-server` on the
/// phone through adb, reads its H.264 stream over a local socket and displays it with
/// AVSampleBufferDisplayLayer. Taps on the picture are sent back as touches.
///
/// Video frames never touch the main thread: the stream thread hands them straight to the
/// display layer (and recorder), so the interface stays smooth. The stream starts by itself
/// when the phone is plugged in and reconnects by itself if it drops, keeping the last
/// picture on screen meanwhile.
@MainActor
final class PhoneStream: ObservableObject {
    enum Source: String, CaseIterable, Identifiable {
        /// The phone's screen (e.g. the camera app), interactive. The phone saves photos and videos.
        case cameraApp
        /// The camera itself, without app UI. Photos and videos are saved on the Mac.
        case cameraOnly
        var id: String { rawValue }
        var label: String { self == .cameraApp ? "Camera App" : "Camera Only" }
    }

    enum State: Equatable {
        case idle
        case starting
        case streaming
        /// Lost the stream; trying again on its own.
        case reconnecting
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var videoSize: CGSize = .zero
    @Published var source: Source = Source(rawValue: UserDefaults.standard.string(forKey: "streamSource") ?? "") ?? .cameraOnly {
        didSet { UserDefaults.standard.set(source.rawValue, forKey: "streamSource") }
    }
    @Published private(set) var recordingSince: Date?
    @Published var backCamera = true
    /// Changes each time a photo is taken on the Mac, for the shutter flash.
    @Published private(set) var flashes = 0
    /// The newest photo or video saved on the Mac.
    @Published private(set) var lastSaved: URL?
    /// True when a picture is on screen (live, or frozen while reconnecting).
    @Published private(set) var hasPicture = false

    /// Decoded frames go here on a background thread, for Center Stage, photos and framed recording.
    let frameTap = FrameTap()
    /// The part of the picture shown (and recorded), normalised with the origin at the top left.
    private(set) var crop = CGRect(x: 0, y: 0, width: 1, height: 1)
    weak var videoView: PhoneVideoView.VideoNSView?

    let displayLayer = AVSampleBufferDisplayLayer()
    private let output: VideoOutput

    private var session: StreamSession?
    private var framedRecorder: FramedRecorder?
    private var formatDescription: CMVideoFormatDescription?
    private weak var phone: PhoneController?
    private var phoneWatch: AnyCancellable?
    /// Set when the user stops the camera; no automatic start until they start it again.
    private var userStopped = false
    private var retries = 0
    private var retryTask: Task<Void, Never>?
    /// Running while the phone is unplugged and the last picture is kept on screen.
    private var unplugTask: Task<Void, Never>?
    private var streamingSince: Date?

    init() {
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        output = VideoOutput(layer: displayLayer)
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stopRecording(waitUntilSaved: true)
                self?.stop()
            }
        }
        if DemoMode.isOn && DemoMode.page == "main" {
            source = .cameraOnly
            videoSize = CGSize(width: 1920, height: 1080)
            state = .streaming
            hasPicture = true
        }
    }

    var isActive: Bool { state == .starting || state == .streaming || state == .reconnecting }
    var acceptsTouches: Bool { source == .cameraApp && state == .streaming }
    /// In Camera Only view the Mac takes the photos and videos, so the phone's Camera app
    /// never has to take the camera away from the stream.
    var capturesOnMac: Bool { source == .cameraOnly && state != .idle }

    /// Connects the phone's shutter and Photo/Video to this stream, and starts the stream
    /// whenever the phone is plugged in.
    func attach(_ phone: PhoneController) {
        self.phone = phone
        phone.macShutter = { [weak self] video in
            guard let self, self.capturesOnMac else { return false }
            if video { self.toggleRecording() } else { self.takePhoto() }
            return true
        }
        phone.cameraAppBlocked = { [weak self] in
            guard let self, self.capturesOnMac else { return false }
            if self.recordingSince != nil { self.stopRecording() }
            return true
        }
        phoneWatch = phone.$devices.map { _ in () }
            .merge(with: phone.$scrcpyPath.map { _ in () })
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.phoneChanged() }
            }
    }

    private func phoneChanged() {
        guard !DemoMode.isOn, let phone else { return }
        if phone.readyDevice == nil {
            userStopped = false // plugging the phone back in turns the camera on again
            if hasPicture { waitForPhone() } else if state != .idle { stop() }
        } else if unplugTask != nil {
            start(phone: phone) // back again: carry on from the frozen picture
        } else if state == .idle, !userStopped, phone.scrcpyPath != nil {
            start(phone: phone)
        }
    }

    // MARK: Start / stop

    /// Starts (or restarts, e.g. after changing the view) the stream. Called by the user.
    func start(phone: PhoneController) {
        userStopped = false
        retries = 0
        state = .starting
        connect(phone: phone)
    }

    /// Switches between the back and front camera, keeping the last picture up meanwhile.
    func flipCamera() {
        guard source == .cameraOnly else { return }
        backCamera.toggle()
        if state != .idle, let phone { start(phone: phone) }
    }

    /// Stops the stream. Called by the user: no automatic start until they start it again.
    func userStop() {
        userStopped = true
        stop()
    }

    /// The cable came loose: keep the last picture for a while in case the phone comes back.
    private func waitForPhone() {
        guard unplugTask == nil else { return }
        retryTask?.cancel()
        retryTask = nil
        closeSession()
        state = .reconnecting
        unplugTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard let self, !Task.isCancelled else { return }
            self.stop()
        }
    }

    private func connect(phone: PhoneController) {
        let source = self.source
        cancelWaiting()
        closeSession()
        guard let adb = phone.adbPath, let device = phone.readyDevice else {
            giveUp("Connect your phone by USB first")
            return
        }
        guard let scrcpy = phone.scrcpyPath else {
            giveUp("Install scrcpy to see the phone in the app (Settings › Phone)")
            return
        }
        if state != .reconnecting { state = .starting }
        if source == .cameraApp {
            phone.launchCameraApp(quietly: true)
        } else {
            phone.press(.home, quietly: true) // close the Camera app so it lets go of the camera
        }

        let session = StreamSession(adb: adb, scrcpy: scrcpy, serial: device.serial,
                                    source: source == .cameraApp ? .screen : .camera(back: backCamera),
                                    output: output)
        session.onEvent = { [weak self, weak session] event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let session, self.session === session else { return }
                    self.handle(event)
                }
            }
        }
        let tap = frameTap
        session.pixelSink = { tap.deliver($0, $1) }
        self.session = session
        session.start()
    }

    private func stop() {
        cancelWaiting()
        closeSession()
        output.flush(keepImage: false)
        hasPicture = false
        state = .idle
    }

    /// Clears the frozen picture so the message and Try Again show.
    private func giveUp(_ message: String) {
        output.flush(keepImage: false)
        hasPicture = false
        state = .failed(message)
    }

    private func cancelWaiting() {
        retryTask?.cancel()
        retryTask = nil
        unplugTask?.cancel()
        unplugTask = nil
    }

    private func closeSession() {
        stopRecording()
        session?.stop()
        session = nil
        formatDescription = nil
    }

    /// Tries again after a growing pause (1, 2, 4, 8 s…), keeping the last picture on screen.
    private func scheduleRetry(after failure: String) {
        // Only a stream that lasted counts as recovered; one that dies at once uses up a try.
        if let since = streamingSince, Date().timeIntervalSince(since) > 10 { retries = 0 }
        streamingSince = nil
        guard !userStopped, let phone, phone.readyDevice != nil, retries < 6 else {
            giveUp(failure)
            return
        }
        retries += 1
        state = .reconnecting
        let delay = min(8.0, pow(2, Double(retries - 1)))
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled, self.state == .reconnecting, let phone = self.phone else { return }
            self.connect(phone: phone)
        }
    }

    // MARK: Touch

    /// `point` is in video pixel coordinates.
    func touch(_ action: Scrcpy.TouchAction, at point: CGPoint) {
        guard acceptsTouches, videoSize != .zero else { return }
        session?.send(Scrcpy.touch(action, x: Int(point.x), y: Int(point.y),
                                   width: Int(videoSize.width), height: Int(videoSize.height)))
    }

    // MARK: Framing

    /// Shows only `rect` of the picture (Center Stage). Photos and recordings follow it too.
    func setCrop(_ rect: CGRect) {
        crop = rect
        frameTap.crop = rect
        videoView?.applyCrop(rect)
    }

    // MARK: Photos and recording on the Mac

    private static func newFile(in directory: FileManager.SearchPathDirectory, extension ext: String) -> URL {
        let folder = FileManager.default.urls(for: directory, in: .userDomainMask)[0]
            .appendingPathComponent("Osmo Control", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Milliseconds keep quick shots from overwriting each other.
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss.SSS"
        return folder.appendingPathComponent("Osmo \(formatter.string(from: Date())).\(ext)")
    }

    /// Saves the next frame (as framed on screen) to Pictures › Osmo Control.
    func takePhoto() {
        guard state == .streaming else { return reportNoPicture() }
        let url = Self.newFile(in: .picturesDirectory, extension: "jpg")
        flashes += 1
        frameTap.captureNext { [weak self] buffer, crop in
            let saved = FramedRecorder.writePhoto(buffer, crop: crop, to: url)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.finished(saved ? url : nil, "Photo") }
            }
        }
    }

    private func finished(_ url: URL?, _ kind: String) {
        if let url { lastSaved = url }
        phone?.report(url != nil ? "\(kind) saved" : "Couldn't save the \(kind.lowercased())")
    }

    private func reportNoPicture() {
        phone?.report("The camera isn't ready yet")
    }

    func toggleRecording() {
        recordingSince == nil ? startRecording() : stopRecording()
    }

    /// Records what the preview shows (with Center Stage framing) to Movies › Osmo Control.
    func startRecording() {
        guard framedRecorder == nil else { return }
        guard state == .streaming else { return reportNoPicture() }
        let recorder = FramedRecorder(url: Self.newFile(in: .moviesDirectory, extension: "mp4"))
        framedRecorder = recorder
        frameTap.recorder = recorder
        recordingSince = Date()
    }

    /// `waitUntilSaved` is for quitting: an MP4 that isn't finished can't be played.
    func stopRecording(waitUntilSaved: Bool = false) {
        guard let recorder = framedRecorder else { return }
        framedRecorder = nil
        frameTap.recorder = nil
        recordingSince = nil
        let done = DispatchSemaphore(value: 0)
        recorder.finish { [weak self] url in
            done.signal()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.finished(url, "Video") }
            }
        }
        if waitUntilSaved { _ = done.wait(timeout: .now() + 5) }
    }

    // MARK: Stream events (main thread; frames don't come here)

    private func handle(_ event: StreamSession.Event) {
        switch event {
        case let .failed(message):
            closeSession()
            let text = source == .cameraOnly && message.localizedCaseInsensitiveContains("camera")
                ? "Another app on the phone is using the camera. Close the phone's Camera app and try again, or use Camera App view."
                : message
            scheduleRetry(after: text)
        case let .videoSize(size):
            if videoSize != size { videoSize = size }
        case let .config(description):
            if framedRecorder != nil, let old = formatDescription,
               CMVideoFormatDescriptionGetDimensions(old).width != CMVideoFormatDescriptionGetDimensions(description).width {
                stopRecording() // the picture rotated: one file per orientation
            }
            formatDescription = description
        case .firstFrame:
            state = .streaming
            hasPicture = true
            streamingSince = Date()
        }
    }
}

/// Displays frames from the stream thread. AVSampleBufferDisplayLayer accepts frames from
/// any thread, so they skip the main thread entirely.
final class VideoOutput: @unchecked Sendable {
    private let layer: AVSampleBufferDisplayLayer

    init(layer: AVSampleBufferDisplayLayer) { self.layer = layer }

    func display(_ sample: CMSampleBuffer) {
        if #available(macOS 14.0, *) {
            let renderer = layer.sampleBufferRenderer
            if renderer.status == .failed { renderer.flush() }
            renderer.enqueue(sample)
        } else {
            if layer.status == .failed { layer.flush() }
            layer.enqueue(sample)
        }
    }

    /// `keepImage` leaves the last picture up until new frames arrive (no black flash).
    func flush(keepImage: Bool) {
        if #available(macOS 14.0, *) {
            layer.sampleBufferRenderer.flush(removingDisplayedImage: !keepImage, completionHandler: nil)
        } else if keepImage {
            layer.flush()
        } else {
            layer.flushAndRemoveImage()
        }
    }
}

// MARK: - Session (background thread)

/// One connection to scrcpy-server. Everything here runs off the main thread.
final class StreamSession: @unchecked Sendable {
    enum Event {
        case videoSize(CGSize)
        case config(CMVideoFormatDescription)
        case firstFrame
        case failed(String)
    }

    var onEvent: ((Event) -> Void)?
    /// Set before start(): every frame is also decoded and handed here with its time.
    var pixelSink: ((CVPixelBuffer, CMTime) -> Void)?

    private let adb: String
    private let scrcpy: String
    private let serial: String
    private let source: Scrcpy.VideoSource
    private let output: VideoOutput
    private let scid = UInt32.random(in: 1...0x7FFF_FFFF)
    private let port = UInt16.random(in: 27200...27999)
    private let lock = NSLock()
    private var stopped = false
    private var server: Process?
    private var video: LocalSocket?
    private var control: LocalSocket?

    /// The scrcpy version is looked up once per app run.
    private static let cacheLock = NSLock()
    private static var versions: [String: String] = [:]

    init(adb: String, scrcpy: String, serial: String, source: Scrcpy.VideoSource, output: VideoOutput) {
        self.adb = adb
        self.scrcpy = scrcpy
        self.serial = serial
        self.source = source
        self.output = output
    }

    func start() {
        let thread = Thread { [self] in run() }
        thread.qualityOfService = .userInteractive
        thread.name = "Phone stream"
        thread.start()
    }

    func stop() {
        lock.lock()
        stopped = true
        let (video, control, server) = (self.video, self.control, self.server)
        lock.unlock()
        video?.close()
        control?.close()
        server?.terminate()
        let (adb, serial, port) = (self.adb, self.serial, self.port)
        DispatchQueue.global(qos: .utility).async {
            _ = Self.runSync(adb, ["-s", serial, "forward", "--remove", "tcp:\(port)"])
        }
    }

    func send(_ bytes: [UInt8]) {
        lock.lock()
        let control = self.control
        lock.unlock()
        DispatchQueue.global(qos: .userInteractive).async { control?.write(bytes) }
    }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    private func fail(_ message: String) {
        guard !isStopped else { return }
        onEvent?(.failed(message))
        stop()
    }

    private func scrcpyVersion() -> String? {
        Self.cacheLock.lock()
        let cached = Self.versions[scrcpy]
        Self.cacheLock.unlock()
        if let cached { return cached }
        guard let version = Scrcpy.parseVersion(Self.runSync(scrcpy, ["--version"]).output) else { return nil }
        Self.cacheLock.lock(); Self.versions[scrcpy] = version; Self.cacheLock.unlock()
        return version
    }

    private func run() {
        // 1. Find the server that matches the installed scrcpy, and push it to the phone
        //    (every time: the server deletes itself from the phone once it has started).
        guard let version = scrcpyVersion() else {
            return fail("Couldn't read the scrcpy version — reinstall scrcpy")
        }
        guard let serverFile = Self.serverFile(scrcpy: scrcpy) else {
            return fail("scrcpy-server not found next to scrcpy — reinstall scrcpy")
        }
        let push = Self.runSync(adb, ["-s", serial, "push", serverFile, Scrcpy.deviceServerPath])
        guard push.status == 0 else { return fail("Couldn't copy scrcpy-server to the phone: \(push.output.lastLine)") }
        if isStopped { return }

        // 2. Forward a local port to the server's socket and start the server.
        let forward = Self.runSync(adb, ["-s", serial, "forward", "tcp:\(port)",
                                         "localabstract:\(Scrcpy.socketName(scid: scid))"])
        guard forward.status == 0 else { return fail("adb forward failed: \(forward.output.lastLine)") }

        let wantsControl = source == .screen
        let process = Process()
        process.executableURL = URL(fileURLWithPath: adb)
        process.arguments = Scrcpy.serverArguments(serial: serial, version: version, scid: scid, source: source,
                                                   maxSize: source == .screen ? 1280 : 1920, control: wantsControl)
        let log = Pipe()
        let lastLine = PhoneController.LastLine()
        log.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            // Empty means the server ended. Without this the handler is called non-stop from then on.
            if data.isEmpty { handle.readabilityHandler = nil } else { lastLine.feed(data) }
        }
        process.standardOutput = log
        process.standardError = log
        do { try process.run() } catch { return fail("Couldn't start the phone server: \(error.localizedDescription)") }
        lock.lock(); server = process; let stoppedMeanwhile = stopped; lock.unlock()
        if stoppedMeanwhile { return process.terminate() } // stop() ran before there was a server to end

        // 3. Connect. The first socket proves the server is listening by sending one byte.
        var connected: LocalSocket?
        for _ in 0..<60 where !isStopped {
            if let s = LocalSocket.connect(port: port), s.readByte(timeout: 1) { connected = s; break }
            if !process.isRunning { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard let videoSocket = connected else {
            return fail("The phone didn't start streaming. \(lastLine.value ?? "")".trimmingCharacters(in: .whitespaces))
        }
        lock.lock(); video = videoSocket; lock.unlock()
        if wantsControl {
            guard let c = LocalSocket.connect(port: port) else { return fail("Couldn't open the touch channel") }
            lock.lock(); control = c; lock.unlock()
        }

        // 4. Read, display and decode, all on this thread.
        let parser = ScrcpyStreamParser(format: Scrcpy.StreamFormat(version: version))
        var format: CMVideoFormatDescription?
        var decoder: VTDecompressionSession?
        var sawFrame = false
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        defer { if let decoder { VTDecompressionSessionInvalidate(decoder) } }
        while !isStopped {
            let count = videoSocket.read(into: &buffer)
            guard count > 0 else {
                if !isStopped {
                    let reason = lastLine.value.map { ": \($0)" } ?? ""
                    fail("The phone stopped streaming\(reason)")
                }
                return
            }
            let events: [ScrcpyStreamParser.Event]
            do { events = try parser.feed(Array(buffer[0..<count])) } catch { return fail("Unexpected data from the phone") }
            for event in events {
                if isStopped { return } // don't draw over the next session's picture
                switch event {
                case let .codec(id):
                    if id == 0 || id == 1 { return fail(source == .screen ? "The phone refused to share its screen"
                                                                        : "The phone refused to share its camera (Android 12+ needed)") }
                    if id != Scrcpy.codecH264 { return fail("Unsupported video format from the phone") }
                case let .videoSize(width, height):
                    onEvent?(.videoSize(CGSize(width: width, height: height)))
                case let .packet(pts, isConfig, isKeyFrame, data):
                    if isConfig {
                        if let f = Self.formatDescription(fromConfig: data) {
                            format = f
                            output.flush(keepImage: true) // new shape: drop queued frames, keep the picture
                            onEvent?(.config(f))
                            if let old = decoder { VTDecompressionSessionInvalidate(old) }
                            decoder = pixelSink == nil ? nil : Self.makeDecoder(f)
                        }
                    } else if let format, let sample = Self.sampleBuffer(data, pts: pts, isKeyFrame: isKeyFrame, format: format) {
                        output.display(sample)
                        if !sawFrame {
                            sawFrame = true
                            onEvent?(.firstFrame)
                        }
                        if let decoder, let sink = pixelSink {
                            VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
                                status, _, image, time, _ in
                                if status == noErr, let image { sink(image, time) }
                            }
                        }
                    }
                case .deviceName:
                    break
                }
            }
        }
    }

    // MARK: H.264 → CoreMedia

    /// Hardware H.264 decoder producing frames Vision can read.
    static func makeDecoder(_ format: CMVideoFormatDescription) -> VTDecompressionSession? {
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        ]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format,
                                                  decoderSpecification: nil,
                                                  imageBufferAttributes: attributes as CFDictionary,
                                                  outputCallback: nil, decompressionSessionOut: &session)
        return status == noErr ? session : nil
    }

    static func formatDescription(fromConfig data: [UInt8]) -> CMVideoFormatDescription? {
        let units = H264.nalUnits(data)
        guard let sps = units.first(where: { H264.type($0) == H264.sps }),
              let pps = units.first(where: { H264.type($0) == H264.pps }) else { return nil }
        var description: CMVideoFormatDescription?
        let status = sps.withUnsafeBufferPointer { spsPtr in
            pps.withUnsafeBufferPointer { ppsPtr in
                let pointers = [spsPtr.baseAddress!, ppsPtr.baseAddress!]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &description)
            }
        }
        return status == noErr ? description : nil
    }

    static func sampleBuffer(_ data: [UInt8], pts: UInt64, isKeyFrame: Bool,
                             format: CMVideoFormatDescription) -> CMSampleBuffer? {
        let units = H264.nalUnits(data).filter { ![H264.sps, H264.pps].contains(H264.type($0)) }
        guard !units.isEmpty else { return nil }
        let avcc = H264.avcc(units)

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: avcc.count, flags: 0, blockBufferOut: &block) == noErr,
              let block,
              avcc.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                                                   offsetIntoDestination: 0, dataLength: avcc.count) }) == noErr
        else { return nil }

        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: CMTimeValue(pts), timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var size = avcc.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            if !isKeyFrame {
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        return sample
    }

    // MARK: Helpers

    /// scrcpy-server installed alongside the scrcpy binary (Homebrew: …/share/scrcpy/scrcpy-server).
    static func serverFile(scrcpy: String) -> String? {
        if let env = ProcessInfo.processInfo.environment["SCRCPY_SERVER_PATH"],
           FileManager.default.fileExists(atPath: env) { return env }
        let resolved = URL(fileURLWithPath: scrcpy).resolvingSymlinksInPath()
        let candidates = [
            resolved.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("share/scrcpy/scrcpy-server").path,
            "/opt/homebrew/share/scrcpy/scrcpy-server",
            "/usr/local/share/scrcpy/scrcpy-server",
            resolved.deletingLastPathComponent().appendingPathComponent("scrcpy-server").path,
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    struct Result { let status: Int32; let output: String }

    static func runSync(_ executable: String, _ arguments: [String]) -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return Result(status: -1, output: error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Result(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }
}

private extension String {
    var lastLine: String {
        split(whereSeparator: \.isNewline).last.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
    }
}

// MARK: - TCP socket to the adb-forwarded port

final class LocalSocket: @unchecked Sendable {
    private let fd: Int32
    private let lock = NSLock()
    private var closed = false

    private init(fd: Int32) { self.fd = fd }

    static func connect(port: UInt16) -> LocalSocket? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { Darwin.close(fd); return nil }
        return LocalSocket(fd: fd)
    }

    /// Reads the server's first byte; fails if nothing arrives in time.
    func readByte(timeout: TimeInterval) -> Bool {
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var byte: UInt8 = 0
        let n = recv(fd, &byte, 1, 0)
        var none = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &none, socklen_t(MemoryLayout<timeval>.size))
        if n != 1 { close() }
        return n == 1
    }

    /// Reads into a buffer the caller reuses; returns the byte count, 0 when closed.
    func read(into buffer: inout [UInt8]) -> Int {
        let n = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress!, $0.count, 0) }
        return max(0, n)
    }

    @discardableResult
    func write(_ bytes: [UInt8]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return false }
        var sent = 0
        while sent < bytes.count {
            let n = bytes[sent...].withUnsafeBytes { Darwin.send(fd, $0.baseAddress!, $0.count, 0) }
            if n <= 0 { return false }
            sent += n
        }
        return true
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        shutdown(fd, SHUT_RDWR)
    }

    /// Closed only once nobody uses it: a reused number would let the old reader steal the
    /// next connection's data.
    deinit { Darwin.close(fd) }
}

// MARK: - Frames for Center Stage, photos and recording

/// Hands decoded frames to Center Stage and to a framed recording. Thread-safe.
final class FrameTap: @unchecked Sendable {
    private let lock = NSLock()
    private var _analyzer: ((CVPixelBuffer) -> Void)?
    private var _recorder: FramedRecorder?
    private var _crop = CGRect(x: 0, y: 0, width: 1, height: 1)
    private var _snapshots: [(CVPixelBuffer, CGRect) -> Void] = []

    var analyzer: ((CVPixelBuffer) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _analyzer }
        set { lock.lock(); _analyzer = newValue; lock.unlock() }
    }
    var recorder: FramedRecorder? {
        get { lock.lock(); defer { lock.unlock() }; return _recorder }
        set { lock.lock(); _recorder = newValue; lock.unlock() }
    }
    var crop: CGRect {
        get { lock.lock(); defer { lock.unlock() }; return _crop }
        set { lock.lock(); _crop = newValue; lock.unlock() }
    }

    /// Hands the next decoded frame (and the crop at that moment) to `handler`, on a background queue.
    func captureNext(_ handler: @escaping (CVPixelBuffer, CGRect) -> Void) {
        lock.lock(); _snapshots.append(handler); lock.unlock()
    }

    /// Called on the stream thread for every decoded frame.
    func deliver(_ buffer: CVPixelBuffer, _ time: CMTime) {
        lock.lock()
        let (analyzer, recorder, crop, snapshots) = (_analyzer, _recorder, _crop, _snapshots)
        _snapshots.removeAll()
        lock.unlock()
        analyzer?(buffer)
        recorder?.append(buffer, crop: crop, time: time)
        for snapshot in snapshots { DispatchQueue.global(qos: .userInitiated).async { snapshot(buffer, crop) } }
    }
}

/// Records the framed picture: crops and scales each decoded frame back to full size and
/// encodes it to H.264, on its own queue so recording never holds up the live picture.
final class FramedRecorder: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "osmo.recorder", qos: .userInitiated)
    private var pending = 0
    /// Expensive to make, safe to share between threads.
    private static let context = CIContext()
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var size: (width: Int, height: Int)?
    private var failed = false
    private var finished = false

    init(url: URL) { self.url = url }

    func append(_ buffer: CVPixelBuffer, crop: CGRect, time: CMTime) {
        lock.lock()
        let accept = !finished && pending < 4 // drop frames rather than fall behind
        if accept { pending += 1 }
        lock.unlock()
        guard accept else { return }
        queue.async { [self] in
            write(buffer, crop: crop, time: time)
            lock.lock(); pending -= 1; lock.unlock()
        }
    }

    /// On `queue`.
    private func write(_ buffer: CVPixelBuffer, crop: CGRect, time: CMTime) {
        guard !failed, time.isValid else { return }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        if writer == nil {
            let outWidth = width & ~1, outHeight = height & ~1
            do {
                let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
                let settings: [String: Any] = [
                    AVVideoCodecKey: AVVideoCodecType.h264,
                    AVVideoWidthKey: outWidth,
                    AVVideoHeightKey: outHeight,
                    AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 10_000_000],
                ]
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
                input.expectsMediaDataInRealTime = true
                let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: outWidth,
                    kCVPixelBufferHeightKey as String: outHeight,
                ])
                guard writer.canAdd(input) else { failed = true; return }
                writer.add(input)
                guard writer.startWriting() else { failed = true; return }
                writer.startSession(atSourceTime: time)
                self.writer = writer
                self.input = input
                self.adaptor = adaptor
                self.size = (width, height)
            } catch {
                failed = true
                return
            }
        }
        // The picture changed shape (the phone rotated): skip until the recording is restarted.
        guard let size, size.width == width, size.height == height,
              let input, input.isReadyForMoreMediaData, let adaptor, let pool = adaptor.pixelBufferPool else { return }
        var output: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &output) == kCVReturnSuccess,
              let output else { return }

        let outSize = CGSize(width: CVPixelBufferGetWidth(output), height: CVPixelBufferGetHeight(output))
        Self.context.render(Self.framed(CIImage(cvPixelBuffer: buffer), crop: crop, size: outSize), to: output)
        adaptor.append(output, withPresentationTime: time)
    }

    /// Saves one frame, cropped like the preview and scaled back to full size, as a JPEG.
    static func writePhoto(_ buffer: CVPixelBuffer, crop: CGRect, to url: URL) -> Bool {
        let image = framed(CIImage(cvPixelBuffer: buffer), crop: crop,
                           size: CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return false }
        do {
            try context.writeJPEGRepresentation(of: image, to: url, colorSpace: space,
                                                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92])
            return true
        } catch {
            return false
        }
    }

    /// `image` cropped to `crop` (origin top left) and scaled to `size`.
    static func framed(_ image: CIImage, crop: CGRect, size: CGSize) -> CIImage {
        let w = image.extent.width, h = image.extent.height
        // Core Image's origin is the bottom left; the crop's is the top left.
        let region = CGRect(x: crop.minX * w, y: (1 - crop.maxY) * h, width: crop.width * w, height: crop.height * h)
        return image
            .cropped(to: region)
            .transformed(by: CGAffineTransform(translationX: -region.minX, y: -region.minY))
            .transformed(by: CGAffineTransform(scaleX: size.width / region.width, y: size.height / region.height))
    }

    func finish(_ completion: @escaping (URL?) -> Void) {
        lock.lock(); finished = true; lock.unlock()
        queue.async { [self] in // after the frames already waiting
            guard let writer, let input else { return completion(nil) }
            input.markAsFinished()
            let url = self.url
            writer.finishWriting { completion(writer.status == .completed ? url : nil) }
        }
    }
}

// MARK: - View

/// Hosts the stream's display layer and turns clicks and drags into phone touches.
struct PhoneVideoView: NSViewRepresentable {
    @ObservedObject var stream: PhoneStream

    func makeNSView(context: Context) -> VideoNSView {
        let view = VideoNSView()
        view.stream = stream
        view.attach(stream.displayLayer)
        stream.videoView = view
        view.applyCrop(stream.crop)
        return view
    }

    func updateNSView(_ view: VideoNSView, context: Context) {
        view.stream = stream
        view.attach(stream.displayLayer)
        stream.videoView = view
        view.needsLayout = true
        view.window?.invalidateCursorRects(for: view)
    }

    final class VideoNSView: NSView {
        weak var stream: PhoneStream?
        /// Clips the zoomed picture to where it would sit unzoomed.
        private let container = CALayer()
        private weak var videoLayer: CALayer?
        private var crop = CGRect(x: 0, y: 0, width: 1, height: 1)

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
            container.masksToBounds = true
            layer?.addSublayer(container)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        func attach(_ videoLayer: CALayer) {
            guard videoLayer.superlayer !== container else { return }
            videoLayer.removeFromSuperlayer()
            container.addSublayer(videoLayer)
            self.videoLayer = videoLayer
            updateFrames()
        }

        func applyCrop(_ crop: CGRect) {
            self.crop = crop
            updateFrames()
        }

        override func layout() {
            super.layout()
            updateFrames()
        }

        /// Where the whole picture sits in the view (aspect fit).
        private var pictureRect: CGRect {
            let video = stream?.videoSize ?? .zero
            guard video.width > 0, video.height > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
            let scale = min(bounds.width / video.width, bounds.height / video.height)
            let shown = CGSize(width: video.width * scale, height: video.height * scale)
            return CGRect(x: (bounds.width - shown.width) / 2, y: (bounds.height - shown.height) / 2,
                          width: shown.width, height: shown.height)
        }

        private func updateFrames() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let fit = pictureRect
            container.frame = fit
            // Enlarge the picture so the crop fills the container. Layers here have their origin at
            // the bottom left, the crop at the top left.
            let full = CGSize(width: fit.width / max(crop.width, 0.01), height: fit.height / max(crop.height, 0.01))
            videoLayer?.frame = CGRect(x: -crop.minX * full.width, y: -(1 - crop.maxY) * full.height,
                                       width: full.width, height: full.height)
            CATransaction.commit()
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            if stream?.acceptsTouches == true { addCursorRect(bounds, cursor: .pointingHand) }
        }

        override func mouseDown(with event: NSEvent) { send(.down, event) }
        override func mouseDragged(with event: NSEvent) { send(.move, event) }
        override func mouseUp(with event: NSEvent) { send(.up, event) }

        /// Maps a point in the view to video pixels, through the letterbox and any crop.
        private func send(_ action: Scrcpy.TouchAction, _ event: NSEvent) {
            guard let stream, stream.acceptsTouches else { return }
            let video = stream.videoSize
            let fit = pictureRect
            guard video.width > 0, video.height > 0, fit.width > 0, fit.height > 0 else { return }
            let p = convert(event.locationInWindow, from: nil)
            let nx = (p.x - fit.minX) / fit.width
            let ny = (fit.maxY - p.y) / fit.height // AppKit's y axis points up
            guard action != .down || ((0...1).contains(nx) && (0...1).contains(ny)) else { return }
            let x = (crop.minX + min(max(0, nx), 1) * crop.width) * video.width
            let y = (crop.minY + min(max(0, ny), 1) * crop.height) * video.height
            stream.touch(action, at: CGPoint(x: min(x, video.width - 1), y: min(y, video.height - 1)))
        }
    }
}
#endif
