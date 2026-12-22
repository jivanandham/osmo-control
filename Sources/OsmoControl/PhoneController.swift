#if os(macOS)
import AppKit
import Foundation
import OsmoKit

/// Controls the camera of an Android phone (e.g. the Pixel on the gimbal) connected
/// to the Mac by USB, using Google's `adb` tool and, for live view, `scrcpy`.
@MainActor
final class PhoneController: ObservableObject {
    enum ShutterKey: String, CaseIterable, Identifiable {
        case volume, camera
        var id: String { rawValue }
        var label: String { self == .volume ? "Volume key (Google Camera default)" : "Camera key" }
        var code: AndroidADB.KeyCode { self == .volume ? .volumeDown : .camera }
    }

    @Published private(set) var adbPath: String?
    @Published private(set) var scrcpyPath: String?
    @Published private(set) var devices: [AndroidDevice] = []
    @Published var selectedSerial: String?
    @Published private(set) var lastMessage: String?
    @Published private(set) var isBusy = false
    @Published private(set) var liveViewRunning = false
    @Published private(set) var intervalShotsTaken: Int?
    /// Last mode the camera app was opened in from this app.
    @Published private(set) var videoMode = false
    @Published var shutterKey: ShutterKey = ShutterKey(rawValue: UserDefaults.standard.string(forKey: "shutterKey") ?? "") ?? .volume {
        didSet { UserDefaults.standard.set(shutterKey.rawValue, forKey: "shutterKey") }
    }

    private var pollTimer: Timer?
    private var liveView: Process?
    private var intervalTask: Task<Void, Never>?

    static let searchDirectories = ["/opt/homebrew/bin", "/usr/local/bin",
                                    NSHomeDirectory() + "/Library/Android/sdk/platform-tools", "/usr/bin"]

    var device: AndroidDevice? {
        devices.first { $0.serial == selectedSerial } ?? devices.first
    }

    var readyDevice: AndroidDevice? {
        guard let device, device.state == .ready else { return nil }
        return device
    }

    var mediaFolder: URL {
        FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Osmo Control", isDirectory: true)
    }

    init() {
        if DemoMode.isOn {
            adbPath = "/opt/homebrew/bin/adb"
            scrcpyPath = "/opt/homebrew/bin/scrcpy"
            devices = [AndroidDevice(serial: "28071JEGR00000", state: .ready, model: "Pixel 6a")]
            selectedSerial = devices.first?.serial
            return
        }
        locateTools()
        let timer = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refreshDevices() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        Task { await refreshDevices() }
    }

    func locateTools() {
        func find(_ name: String) -> String? {
            Self.searchDirectories.map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
        }
        adbPath = find("adb")
        scrcpyPath = find("scrcpy")
    }

    // MARK: Devices

    func refreshDevices() async {
        if adbPath == nil || scrcpyPath == nil { locateTools() }
        guard let adb = adbPath else { devices = []; return }
        let result = await Self.run(adb, ["devices", "-l"])
        let found = AndroidADB.parseDevices(result.output)
        if found != devices { devices = found }
        if let selected = selectedSerial, !found.contains(where: { $0.serial == selected }) { selectedSerial = nil }
        if selectedSerial == nil { selectedSerial = found.first { $0.state == .ready }?.serial ?? found.first?.serial }
    }

    // MARK: Camera actions

    /// Switches between photo and video. In Camera Only view the Mac captures, so this only
    /// changes what the shutter does — nothing restarts.
    func openCamera(video: Bool) {
        videoMode = video
        if let blocked = cameraAppBlocked, blocked() { return }
        launchCameraApp()
    }

    /// Opens the phone's Camera app in the current photo/video mode.
    func launchCameraApp(quietly: Bool = false) {
        let video = videoMode
        adb({ AndroidADB.openCamera(video: video, serial: $0) },
            done: quietly ? nil : video ? "Camera app in video mode" : "Camera app in photo mode")
    }

    /// Takes a photo, or starts/stops recording. In Camera Only view the Mac does it from the
    /// stream; otherwise the phone's Camera app does.
    func shutter() {
        if let mac = macShutter, mac(videoMode) { return }
        let key = shutterKey.code
        adb({ AndroidADB.keyEvent(key, serial: $0) }, done: videoMode ? "Recording started or stopped on the phone" : "Photo taken on the phone")
    }

    /// Set by PhoneStream: handles the shutter on the Mac (true) or leaves it to the phone (false).
    /// Android lets one app use a camera at a time, so in Camera Only view the phone's Camera
    /// app must not be used.
    var macShutter: (@MainActor (_ video: Bool) -> Bool)?
    /// Set by PhoneStream: true while the phone's Camera app must stay closed.
    var cameraAppBlocked: (@MainActor () -> Bool)?

    func press(_ key: AndroidADB.KeyCode, quietly: Bool = false) {
        adb({ AndroidADB.keyEvent(key, serial: $0) }, done: quietly ? nil : "Pressed \(key)")
    }

    func wake() {
        adb({ AndroidADB.keyEvent(.wakeUp, serial: $0) }, done: "Screen woken (unlock the phone if it is locked)")
    }

    func keepAwake(_ on: Bool) {
        adb({ AndroidADB.stayAwake(on, serial: $0) }, done: on ? "Screen stays on while plugged in" : "Normal screen timeout restored")
    }

    /// Copies the newest photos/videos from the phone to ~/Pictures/Osmo Control and shows them in Finder.
    func fetchLatest(count: Int) {
        guard let adb = adbPath, let serial = readyDevice?.serial else { return report(notReadyMessage) }
        isBusy = true
        let folder = mediaFolder
        Task {
            defer { isBusy = false }
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let listing = await Self.run(adb, AndroidADB.listCameraFolder(serial: serial))
            let names = AndroidADB.newestMedia(fromListing: listing.output, limit: count)
            guard !names.isEmpty else { return report("No photos or videos found in \(AndroidADB.cameraFolder)") }
            var copied: [URL] = []
            for name in names {
                let r = await Self.run(adb, AndroidADB.pull(name, to: folder.path, serial: serial))
                if r.status == 0 { copied.append(folder.appendingPathComponent(name)) }
            }
            report("Copied \(copied.count) of \(names.count) to \(folder.path)")
            if !copied.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(copied) }
        }
    }

    /// Takes a photo every `interval` seconds for `duration` seconds (e.g. during a timed pan).
    func startIntervalCapture(every interval: TimeInterval, for duration: TimeInterval) {
        stopIntervalCapture()
        guard readyDevice != nil else { return report(notReadyMessage) }
        let end = Date().addingTimeInterval(duration)
        intervalShotsTaken = 0
        // In video mode the shutter would start and stop recordings instead.
        let switched = videoMode
        if switched { openCamera(video: false) }
        intervalTask = Task { [weak self] in
            if switched { try? await Task.sleep(nanoseconds: 1_500_000_000) }
            while !Task.isCancelled, Date() < end {
                guard let self else { return }
                self.shutter()
                self.intervalShotsTaken = (self.intervalShotsTaken ?? 0) + 1
                try? await Task.sleep(nanoseconds: UInt64(max(0.5, interval) * 1_000_000_000))
            }
            guard let self, !Task.isCancelled else { return }
            self.report("Interval capture finished: \(self.intervalShotsTaken ?? 0) photos")
            self.intervalTask = nil
            self.intervalShotsTaken = nil
        }
    }

    func stopIntervalCapture() {
        intervalTask?.cancel()
        intervalTask = nil
        if let shots = intervalShotsTaken { report("Interval capture stopped after \(shots) photos") }
        intervalShotsTaken = nil
    }

    // MARK: Live view (scrcpy)

    enum LiveViewMode { case mirror, camera(back: Bool, record: Bool) }

    func startLiveView(_ mode: LiveViewMode) {
        stopLiveView()
        guard let scrcpy = scrcpyPath else { return report("scrcpy is not installed — see the setup steps in this panel") }
        guard let device = readyDevice else { return report(notReadyMessage) }
        let title = "\(device.displayName) — Osmo Control"
        let args: [String]
        switch mode {
        case .mirror:
            args = AndroidADB.scrcpyMirror(serial: device.serial, title: title)
        case let .camera(back, record):
            var path: String?
            if record {
                let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("Osmo Control", isDirectory: true)
                try? FileManager.default.createDirectory(at: movies, withIntermediateDirectories: true)
                let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
                path = movies.appendingPathComponent("Osmo-\(stamp).mp4").path
            }
            args = AndroidADB.scrcpyCamera(serial: device.serial, title: title, back: back, recordTo: path)
            if let path { report("Recording to \(path) — close the window to stop") }
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: scrcpy)
        process.arguments = args
        var env = ProcessInfo.processInfo.environment
        if let adb = adbPath { env["ADB"] = adb } // scrcpy needs adb; apps launched from Finder have no Homebrew PATH
        env["PATH"] = (Self.searchDirectories + [env["PATH"] ?? ""]).joined(separator: ":")
        process.environment = env
        // Drain scrcpy's log continuously (a full pipe would stall it) and keep the last line for errors.
        let errors = Pipe()
        let lastLine = LastLine()
        errors.fileHandleForReading.readabilityHandler = { handle in
            lastLine.feed(handle.availableData)
        }
        process.standardError = errors
        process.standardOutput = errors
        process.terminationHandler = { [weak self] p in
            errors.fileHandleForReading.readabilityHandler = nil
            let tail = lastLine.value
            Task { @MainActor in
                guard let self, self.liveView === p else { return }
                self.liveView = nil
                self.liveViewRunning = false
                if p.terminationStatus != 0, let tail { self.report("Live view ended: \(tail)") }
            }
        }
        do {
            try process.run()
            liveView = process
            liveViewRunning = true
        } catch {
            report("Could not start scrcpy: \(error.localizedDescription)")
        }
    }

    func stopLiveView() {
        liveView?.terminate()
        liveView = nil
        liveViewRunning = false
    }

    // MARK: Helpers

    private var notReadyMessage: String {
        guard adbPath != nil else { return "adb is not installed — see the setup steps in this panel" }
        switch device?.state {
        case nil: return "No phone found — connect it by USB and turn on USB debugging"
        case .unauthorized: return "Tap “Allow” on the USB debugging prompt on the phone"
        default: return "The phone isn't ready (\(String(describing: device!.state)))"
        }
    }

    private func adb(_ makeArgs: (String) -> [String], done: String?) {
        guard let adb = adbPath, let serial = readyDevice?.serial else { return report(notReadyMessage) }
        let args = makeArgs(serial)
        Task {
            let r = await Self.run(adb, args)
            if r.status != 0 {
                report("adb failed: \(r.output.trimmingCharacters(in: .whitespacesAndNewlines))")
            } else if let done {
                report(done)
            }
        }
    }

    func report(_ message: String) {
        lastMessage = message
    }

    /// Thread-safe holder for the last non-empty line of a process's output.
    final class LastLine: @unchecked Sendable {
        private let lock = NSLock()
        private var line: String?
        var value: String? { lock.lock(); defer { lock.unlock() }; return line }
        func feed(_ data: Data) {
            guard let last = String(decoding: data, as: UTF8.self)
                .split(whereSeparator: \.isNewline).last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
            else { return }
            lock.lock(); line = String(last); lock.unlock()
        }
    }

    struct CommandResult { let status: Int32; let output: String }

    nonisolated static func run(_ executable: String, _ arguments: [String]) async -> CommandResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe
                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: CommandResult(status: -1, output: error.localizedDescription))
                    return
                }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                continuation.resume(returning: CommandResult(status: process.terminationStatus,
                                                             output: String(decoding: data, as: UTF8.self)))
            }
        }
    }
}
#endif
