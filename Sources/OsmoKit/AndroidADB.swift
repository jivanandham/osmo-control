import Foundation

/// An Android phone as reported by `adb devices -l`.
public struct AndroidDevice: Identifiable, Equatable, Hashable {
    public enum State: Equatable, Hashable {
        /// Connected and USB debugging authorised.
        case ready
        /// The phone is showing (or needs) the "Allow USB debugging?" prompt.
        case unauthorized
        case offline
        case other(String)
    }

    public var id: String { serial }
    public let serial: String
    public let state: State
    /// Marketing model name, e.g. "Pixel 6a" (adb reports `model:Pixel_6a`).
    public let model: String?

    public var displayName: String { model ?? serial }

    public init(serial: String, state: State, model: String?) {
        self.serial = serial
        self.state = state
        self.model = model
    }
}

/// Pure helpers for driving a phone's camera with adb. Kept free of process
/// handling so they can be unit-tested anywhere.
public enum AndroidADB {
    /// Android key codes used to operate the camera app.
    public enum KeyCode: Int {
        case home = 3
        case back = 4
        case appSwitch = 187
        case volumeDown = 25
        case camera = 27
        case wakeUp = 224
    }

    /// Folder where Google Camera (and most camera apps) save photos and videos.
    public static let cameraFolder = "/sdcard/DCIM/Camera"

    public static func parseDevices(_ output: String) -> [AndroidDevice] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 2, !line.hasPrefix("List of devices"), !line.hasPrefix("*") else { return nil }
            let state: AndroidDevice.State
            switch parts[1] {
            case "device": state = .ready
            case "unauthorized": state = .unauthorized
            case "offline": state = .offline
            default: state = .other(parts[1])
            }
            let model = parts.first { $0.hasPrefix("model:") }
                .map { String($0.dropFirst("model:".count)).replacingOccurrences(of: "_", with: " ") }
            return AndroidDevice(serial: parts[0], state: state, model: model)
        }
    }

    /// Picks the newest finished media files from `ls -t` output (newest first),
    /// skipping hidden and still-being-written files such as `.pending-…`.
    public static func newestMedia(fromListing output: String, limit: Int) -> [String] {
        let extensions = ["jpg", "jpeg", "heic", "dng", "mp4", "png"]
        return output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { name in
                !name.isEmpty && !name.hasPrefix(".") && !name.contains("/")
                    && extensions.contains((name as NSString).pathExtension.lowercased())
            }
            .prefix(max(0, limit))
            .map { $0 }
    }

    // MARK: Command arguments (passed to the adb executable)

    public static func keyEvent(_ key: KeyCode, serial: String) -> [String] {
        ["-s", serial, "shell", "input", "keyevent", String(key.rawValue)]
    }

    public static func openCamera(video: Bool, serial: String) -> [String] {
        ["-s", serial, "shell", "am", "start", "-a",
         video ? "android.media.action.VIDEO_CAMERA" : "android.media.action.STILL_IMAGE_CAMERA"]
    }

    /// Keeps the screen on while the phone is powered over USB (`false` restores normal sleep).
    public static func stayAwake(_ on: Bool, serial: String) -> [String] {
        ["-s", serial, "shell", "svc", "power", "stayon", on ? "usb" : "false"]
    }

    public static func listCameraFolder(serial: String) -> [String] {
        ["-s", serial, "shell", "ls", "-t", cameraFolder]
    }

    public static func pull(_ name: String, to directory: String, serial: String) -> [String] {
        ["-s", serial, "pull", "\(cameraFolder)/\(name)", directory]
    }

    // MARK: scrcpy arguments

    /// Mirror the phone screen; the mouse and keyboard control the phone.
    public static func scrcpyMirror(serial: String, title: String) -> [String] {
        ["--serial=\(serial)", "--stay-awake", "--window-title=\(title)"]
    }

    /// Stream the phone's camera itself (Android 12+), optionally recording to a file on the Mac.
    public static func scrcpyCamera(serial: String, title: String, back: Bool, recordTo path: String?) -> [String] {
        var args = ["--serial=\(serial)", "--video-source=camera",
                    "--camera-facing=\(back ? "back" : "front")", "--camera-ar=16:9", "--window-title=\(title)"]
        if let path { args.append("--record=\(path)") }
        return args
    }
}
