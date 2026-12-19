#if os(macOS)
import AppKit
import AVFoundation
import CoreImage
import CoreMedia
import Darwin
import OsmoKit
import SwiftUI
import VideoToolbox

/// Shows the phone's screen or camera inside the app: starts `scrcpy-server` on the
/// phone through adb, reads its H.264 stream over a local socket and displays it with
/// AVSampleBufferDisplayLayer. Taps on the picture are sent back as touches.
@MainActor
final class PhoneStream: ObservableObject {
    enum Source: String, CaseIterable, Identifiable {
        /// The phone's screen (e.g. the camera app), interactive.
        case cameraApp
        /// The camera itself, without app UI.
        case cameraOnly
        var id: String { rawValue }
        var label: String { self == .cameraApp ? "Camera App" : "Camera Only" }
    }

    enum State: Equatable {
        case idle
        case starting
        case streaming
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var videoSize: CGSize = .zero
    @Published var source: Source = .cameraApp
    @Published private(set) var recordingSince: Date?
    @Published var backCamera = true
    /// Decoded frames go here on a background thread, for Center Stage and framed recording.
    let frameTap = FrameTap()
    /// The part of the picture shown (and recorded), normalised with the origin at the top left.
    private(set) var crop = CGRect(x: 0, y: 0, width: 1, height: 1)
    weak var videoView: PhoneVideoView.VideoNSView?

    let displayLayer = AVSampleBufferDisplayLayer()

    private var session: StreamSession?
    private var recorder: StreamRecorder?
    private var framedRecorder: FramedRecorder?
    private var formatDescription: CMVideoFormatDescription?

    init() {
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        if DemoMode.isOn && DemoMode.page == "main" {
            source = .cameraOnly
            videoSize = CGSize(width: 1920, height: 1080)
            state = .streaming
        }
    }

    var isActive: Bool { state == .starting || state == .streaming }

    /// Photo/Video and the shutter drive the phone's Camera app. While Camera Only holds the
    /// camera, the app would take it away and break the stream, so switch the preview to the
    /// Camera App view first and run the action once that stream is up.
    func attach(_ phone: PhoneController) {
        phone.prepareForCameraApp = { [weak self, weak phone] action in
            guard let self, let phone, self.source == .cameraOnly, self.isActive else { return action() }
            self.source = .cameraApp
            phone.report("Preview switched to Camera App: the phone's Camera app needs the camera")
            self.start(phone: phone)
            Task { @MainActor [weak self] in
                for _ in 0..<40 {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard let self, self.state == .starting else { break }
                }
                try? await Task.sleep(nanoseconds: 800_000_000) // let the Camera app open the camera
                action()
            }
        }
    }
    var acceptsTouches: Bool { source == .cameraApp && state == .streaming }

    // MARK: Start / stop

    func start(phone: PhoneController) {
        let source = self.source
        stop()
        guard let adb = phone.adbPath, let device = phone.readyDevice else {
            state = .failed("Connect your phone by USB first")
            return
        }
        guard let scrcpy = phone.scrcpyPath else {
            state = .failed("Install scrcpy to see the phone in the app (Settings › Phone)")
            return
        }
        state = .starting
        if source == .cameraApp {
            phone.openCamera(video: phone.videoMode)
        } else {
            phone.press(.home) // close the Camera app so it lets go of the camera
        }

        let session = StreamSession(adb: adb, scrcpy: scrcpy, serial: device.serial,
                                    source: source == .cameraApp ? .screen : .camera(back: backCamera))
        session.onEvent = { [weak self, weak session] event in
            // A serial hop to the main queue keeps frames in order.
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

    func stop() {
        stopRecording()
        session?.stop()
        session = nil
        formatDescription = nil
        flushLayer()
        state = .idle
    }

    // MARK: Touch

    /// `point` is in video pixel coordinates.
    func touch(_ action: Scrcpy.TouchAction, at point: CGPoint) {
        guard acceptsTouches, videoSize != .zero else { return }
        session?.send(Scrcpy.touch(action, x: Int(point.x), y: Int(point.y),
                                   width: Int(videoSize.width), height: Int(videoSize.height)))
    }

    // MARK: Framing

    /// Shows only `rect` of the picture (Center Stage). Recordings made with `framed` follow it too.
    func setCrop(_ rect: CGRect) {
        crop = rect
        frameTap.crop = rect
        videoView?.applyCrop(rect)
    }

    // MARK: Recording

    /// `framed` records what the preview shows (re-encoded, for Center Stage); otherwise the
    /// phone's stream is saved as it arrives.
    func startRecording(framed: Bool = false) {
        guard state == .streaming, recorder == nil, framedRecorder == nil else { return }
        let folder = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Osmo Control", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = folder.appendingPathComponent("Osmo-\(stamp).mp4")
        if framed {
            let framedRecorder = FramedRecorder(url: url)
            self.framedRecorder = framedRecorder
            frameTap.recorder = framedRecorder
        } else {
            recorder = StreamRecorder(url: url)
        }
        recordingSince = Date()
    }

    func stopRecording() {
        let reveal: (URL?) -> Void = { url in
            if let url { DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
        }
        if let recorder {
            self.recorder = nil
            recorder.finish(reveal)
        }
        if let framedRecorder {
            self.framedRecorder = nil
            frameTap.recorder = nil
            framedRecorder.finish(reveal)
        }
        recordingSince = nil
    }

    // MARK: Stream events

    private func handle(_ event: StreamSession.Event) {
        switch event {
        case let .failed(message):
            stopRecording()
            session = nil
            if source == .cameraOnly, message.localizedCaseInsensitiveContains("camera") {
                state = .failed("Another app on the phone took the camera. Close the phone's Camera app and try again, or use Camera App view.")
            } else {
                state = .failed(message)
            }
        case let .videoSize(size):
            videoSize = size
        case let .config(description):
            if recorder != nil || framedRecorder != nil, let old = formatDescription,
               CMVideoFormatDescriptionGetDimensions(old).width != CMVideoFormatDescriptionGetDimensions(description).width {
                stopRecording() // the picture rotated: one file per orientation
            }
            formatDescription = description
            flushLayer()
        case let .frame(sample, isKeyFrame):
            if state != .streaming { state = .streaming }
            enqueue(sample)
            recorder?.append(sample, isKeyFrame: isKeyFrame, format: formatDescription)
        }
    }

    private func enqueue(_ sample: CMSampleBuffer) {
        if #available(macOS 14.0, *) {
            let renderer = displayLayer.sampleBufferRenderer
            if renderer.status == .failed { renderer.flush() }
            renderer.enqueue(sample)
        } else {
            if displayLayer.status == .failed { displayLayer.flush() }
            displayLayer.enqueue(sample)
        }
    }

    private func flushLayer() {
        if #available(macOS 14.0, *) {
            displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        } else {
            displayLayer.flushAndRemoveImage()
        }
    }
}

// MARK: - Session (background thread)

/// One connection to scrcpy-server. Everything here runs off the main thread.
final class StreamSession: @unchecked Sendable {
    enum Event {
        case videoSize(CGSize)
        case config(CMVideoFormatDescription)
        case frame(CMSampleBuffer, isKeyFrame: Bool)
        case failed(String)
    }

    var onEvent: ((Event) -> Void)?
    /// Set before start(): every frame is also decoded and handed here with its time.
    var pixelSink: ((CVPixelBuffer, CMTime) -> Void)?

    private let adb: String
    private let scrcpy: String
    private let serial: String
    private let source: Scrcpy.VideoSource
    private let scid = UInt32.random(in: 1...0x7FFF_FFFF)
    private let port = UInt16.random(in: 27200...27999)
    private let lock = NSLock()
    private var stopped = false
    private var server: Process?
    private var video: LocalSocket?
    private var control: LocalSocket?

    init(adb: String, scrcpy: String, serial: String, source: Scrcpy.VideoSource) {
        self.adb = adb
        self.scrcpy = scrcpy
        self.serial = serial
        self.source = source
    }

    func start() {
        Thread.detachNewThread { [self] in run() }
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

    private func run() {
        // 1. Find the server that matches the installed scrcpy, and push it to the phone.
        guard let version = Scrcpy.parseVersion(Self.runSync(scrcpy, ["--version"]).output) else {
            return fail("Couldn't read the scrcpy version — reinstall scrcpy")
        }
        guard let serverFile = Self.serverFile(scrcpy: scrcpy) else {
            return fail("scrcpy-server not found next to scrcpy — reinstall scrcpy")
        }
        let push = Self.runSync(adb, ["-s", serial, "push", serverFile, Scrcpy.deviceServerPath])
        guard push.status == 0 else { return fail("Couldn't copy scrcpy-server to the phone: \(push.output.lastLine)") }

        // 2. Forward a local port to the server's socket and start the server.
        let forward = Self.runSync(adb, ["-s", serial, "forward", "tcp:\(port)",
                                         "localabstract:\(Scrcpy.socketName(scid: scid))"])
        guard forward.status == 0 else { return fail("adb forward failed: \(forward.output.lastLine)") }

        let wantsControl = source == .screen
        let process = Process()
        process.executableURL = URL(fileURLWithPath: adb)
        process.arguments = Scrcpy.serverArguments(serial: serial, version: version, scid: scid, source: source,
                                                   maxSize: 1280, control: wantsControl)
        let log = Pipe()
        let lastLine = PhoneController.LastLine()
        log.fileHandleForReading.readabilityHandler = { lastLine.feed($0.availableData) }
        process.standardOutput = log
        process.standardError = log
        do { try process.run() } catch { return fail("Couldn't start the phone server: \(error.localizedDescription)") }
        lock.lock(); server = process; lock.unlock()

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

        // 4. Read and decode.
        let parser = ScrcpyStreamParser(format: Scrcpy.StreamFormat(version: version))
        var format: CMVideoFormatDescription?
        var decoder: VTDecompressionSession?
        defer { if let decoder { VTDecompressionSessionInvalidate(decoder) } }
        while !isStopped {
            guard let chunk = videoSocket.read(maxLength: 256 * 1024) else {
                if !isStopped {
                    let reason = lastLine.value.map { ": \($0)" } ?? ""
                    fail("The phone stopped streaming\(reason)")
                }
                return
            }
            let events: [ScrcpyStreamParser.Event]
            do { events = try parser.feed(chunk) } catch { return fail("Unexpected data from the phone") }
            for event in events {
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
                            onEvent?(.config(f))
                            if let old = decoder { VTDecompressionSessionInvalidate(old) }
                            decoder = pixelSink == nil ? nil : Self.makeDecoder(f)
                        }
                    } else if let format, let sample = Self.sampleBuffer(data, pts: pts, isKeyFrame: isKeyFrame, format: format) {
                        onEvent?(.frame(sample, isKeyFrame: isKeyFrame))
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

    func read(maxLength: Int) -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: maxLength)
        let n = recv(fd, &buffer, maxLength, 0)
        guard n > 0 else { return nil }
        return Array(buffer[0..<n])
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
        Darwin.close(fd)
    }
}

// MARK: - Recording (H.264 passthrough into an MP4)

final class StreamRecorder {
    private let url: URL
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var failed = false

    init(url: URL) { self.url = url }

    func append(_ sample: CMSampleBuffer, isKeyFrame: Bool, format: CMVideoFormatDescription?) {
        guard !failed else { return }
        if writer == nil {
            guard isKeyFrame, let format else { return } // files must start on a key frame
            do {
                let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
                input.expectsMediaDataInRealTime = true
                guard writer.canAdd(input) else { failed = true; return }
                writer.add(input)
                guard writer.startWriting() else { failed = true; return }
                writer.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(sample))
                self.writer = writer
                self.input = input
            } catch {
                failed = true
                return
            }
        }
        if let input, input.isReadyForMoreMediaData { input.append(sample) }
    }

    func finish(_ completion: @escaping (URL?) -> Void) {
        guard let writer, let input else { return completion(nil) }
        input.markAsFinished()
        let url = self.url
        writer.finishWriting { completion(writer.status == .completed ? url : nil) }
    }
}

/// Hands decoded frames to Center Stage and to a framed recording. Thread-safe.
final class FrameTap: @unchecked Sendable {
    private let lock = NSLock()
    private var _analyzer: ((CVPixelBuffer) -> Void)?
    private var _recorder: FramedRecorder?
    private var _crop = CGRect(x: 0, y: 0, width: 1, height: 1)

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

    /// Called on the stream thread for every decoded frame.
    func deliver(_ buffer: CVPixelBuffer, _ time: CMTime) {
        lock.lock()
        let (analyzer, recorder, crop) = (_analyzer, _recorder, _crop)
        lock.unlock()
        analyzer?(buffer)
        recorder?.append(buffer, crop: crop, time: time)
    }
}

/// Records the framed picture: crops and scales each decoded frame back to full size and
/// encodes it to H.264. Used while Center Stage is on. Thread-safe.
final class FramedRecorder: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private let context = CIContext()
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var size: (width: Int, height: Int)?
    private var failed = false
    private var finished = false

    init(url: URL) { self.url = url }

    func append(_ buffer: CVPixelBuffer, crop: CGRect, time: CMTime) {
        lock.lock()
        defer { lock.unlock() }
        guard !failed, !finished, time.isValid else { return }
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

        let w = CGFloat(width), h = CGFloat(height)
        // Core Image's origin is the bottom left; the crop's is the top left.
        let region = CGRect(x: crop.minX * w, y: (1 - crop.maxY) * h, width: crop.width * w, height: crop.height * h)
        let outW = CGFloat(CVPixelBufferGetWidth(output)), outH = CGFloat(CVPixelBufferGetHeight(output))
        let framed = CIImage(cvPixelBuffer: buffer)
            .cropped(to: region)
            .transformed(by: CGAffineTransform(translationX: -region.minX, y: -region.minY))
            .transformed(by: CGAffineTransform(scaleX: outW / region.width, y: outH / region.height))
        context.render(framed, to: output)
        adaptor.append(output, withPresentationTime: time)
    }

    func finish(_ completion: @escaping (URL?) -> Void) {
        lock.lock()
        finished = true
        let (writer, input) = (self.writer, self.input)
        lock.unlock()
        guard let writer, let input else { return completion(nil) }
        input.markAsFinished()
        let url = self.url
        writer.finishWriting { completion(writer.status == .completed ? url : nil) }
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
