import Foundation

/// Client side of scrcpy's device protocol (https://github.com/Genymobile/scrcpy),
/// used to show the phone's screen or camera inside the app. The phone side is
/// `scrcpy-server`, which ships with the scrcpy install and must match its version.
public enum Scrcpy {
    public static let deviceServerPath = "/data/local/tmp/scrcpy-server.jar"
    public static let deviceNameLength = 64
    public static let codecH264: UInt32 = 0x6832_3634 // "h264"

    /// Wire format of the video stream, which changed in scrcpy 4.0.
    public enum StreamFormat: Equatable {
        /// 4.0 and later: session packets carry the video size; flags in bits 62 (config) and 61 (key frame).
        case sessions
        /// 2.x–3.x: width and height follow the codec id once; flags in bits 63 (config) and 62 (key frame).
        case legacy

        public init(version: String) {
            let major = Int(version.split(separator: ".").first ?? "") ?? 0
            self = major >= 4 ? .sessions : .legacy
        }
    }

    /// Extracts "5.1" from `scrcpy --version` output ("scrcpy 5.1 <https://…>").
    public static func parseVersion(_ output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ")
            if parts.count >= 2, parts[0] == "scrcpy", parts[1].first?.isNumber == true {
                return String(parts[1])
            }
        }
        return nil
    }

    public enum VideoSource: Equatable {
        /// The phone's screen. Taps can be sent back with `touch`.
        case screen
        /// One of the phone's cameras, without any app UI.
        case camera(back: Bool)
    }

    public static func socketName(scid: UInt32) -> String {
        String(format: "scrcpy_%08x", scid)
    }

    /// Arguments for `adb` that start the server on the phone.
    public static func serverArguments(serial: String, version: String, scid: UInt32,
                                       source: VideoSource, maxSize: Int, control: Bool) -> [String] {
        var args = ["-s", serial, "shell", "CLASSPATH=\(deviceServerPath)", "app_process", "/",
                    "com.genymobile.scrcpy.Server", version,
                    String(format: "scid=%08x", scid),
                    "log_level=info", "audio=false", "video_codec=h264",
                    "tunnel_forward=true", "max_size=\(maxSize)"]
        if !control { args.append("control=false") }
        switch source {
        case .screen:
            args.append("stay_awake=true")
        case let .camera(back):
            // Without a shape scrcpy takes the widest and then tallest size, often a square
            // that cuts off the sides. 16:9 is what phones record video in.
            args += ["video_source=camera", "camera_facing=\(back ? "back" : "front")", "camera_ar=16:9"]
        }
        return args
    }

    // MARK: Control messages (client → phone)

    public enum TouchAction: UInt8 {
        case down = 0, up = 1, move = 2
    }

    /// "Generic finger" pointer, so the phone sees a normal touch.
    static let genericFingerPointerID = UInt64(bitPattern: -2)

    /// INJECT_TOUCH_EVENT: a 32-byte big-endian message.
    public static func touch(_ action: TouchAction, x: Int, y: Int, width: Int, height: Int) -> [UInt8] {
        var out: [UInt8] = [2, action.rawValue]
        out += be(genericFingerPointerID, 8)
        out += be(UInt64(UInt32(bitPattern: Int32(clamping: x))), 4)
        out += be(UInt64(UInt32(bitPattern: Int32(clamping: y))), 4)
        out += be(UInt64(UInt16(clamping: width)), 2)
        out += be(UInt64(UInt16(clamping: height)), 2)
        out += be(action == .up ? 0 : 0xFFFF, 2) // pressure, 16-bit fixed point
        out += be(0, 4) // action button
        out += be(0, 4) // buttons
        return out
    }

    static func be(_ value: UInt64, _ count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: value >> UInt64(8 * (count - 1 - $0))) }
    }
}

// MARK: - Video stream parser

/// Incrementally parses the video socket after its first (dummy) byte:
/// device name, codec id, then session and media packets.
public final class ScrcpyStreamParser {
    public enum Event: Equatable {
        case deviceName(String)
        case codec(UInt32)
        case videoSize(width: Int, height: Int)
        case packet(pts: UInt64, isConfig: Bool, isKeyFrame: Bool, data: [UInt8])
    }

    public enum ParseError: Error, Equatable {
        case badPacketLength(UInt32)
    }

    private enum State { case deviceName, codec, legacySize, header }

    private let format: Scrcpy.StreamFormat
    private var state = State.deviceName
    private var buffer: [UInt8] = []
    private var offset = 0

    public init(format: Scrcpy.StreamFormat) {
        self.format = format
    }

    public func feed<S: Sequence>(_ bytes: S) throws -> [Event] where S.Element == UInt8 {
        buffer.append(contentsOf: bytes)
        var events: [Event] = []
        loop: while true {
            switch state {
            case .deviceName:
                guard let name = take(Scrcpy.deviceNameLength) else { break loop }
                let end = name.firstIndex(of: 0) ?? name.count
                events.append(.deviceName(String(decoding: name[0..<end], as: UTF8.self)))
                state = .codec
            case .codec:
                guard let raw = take(4) else { break loop }
                events.append(.codec(UInt32(Self.read(raw, 0, 4))))
                state = format == .legacy ? .legacySize : .header
            case .legacySize:
                guard let raw = take(8) else { break loop }
                events.append(.videoSize(width: Int(Self.read(raw, 0, 4)), height: Int(Self.read(raw, 4, 4))))
                state = .header
            case .header:
                guard available >= 12 else { break loop }
                let header = Array(buffer[offset..<(offset + 12)])
                if format == .sessions && header[0] & 0x80 != 0 {
                    offset += 12
                    events.append(.videoSize(width: Int(Self.read(header, 4, 4)), height: Int(Self.read(header, 8, 4))))
                    continue
                }
                let ptsFlags = Self.read(header, 0, 8)
                let length = UInt32(Self.read(header, 8, 4))
                guard length > 0, length <= 64 * 1024 * 1024 else { throw ParseError.badPacketLength(length) }
                guard available >= 12 + Int(length) else { break loop }
                offset += 12
                let data = take(Int(length))!
                let configBit: UInt64 = format == .sessions ? 1 << 62 : 1 << 63
                let keyBit: UInt64 = format == .sessions ? 1 << 61 : 1 << 62
                let ptsMask: UInt64 = keyBit - 1
                events.append(.packet(pts: ptsFlags & ptsMask,
                                      isConfig: ptsFlags & configBit != 0,
                                      isKeyFrame: ptsFlags & keyBit != 0,
                                      data: data))
            }
        }
        compact()
        return events
    }

    private var available: Int { buffer.count - offset }

    private func take(_ count: Int) -> [UInt8]? {
        guard available >= count else { return nil }
        defer { offset += count }
        return Array(buffer[offset..<(offset + count)])
    }

    private func compact() {
        if offset > 0 {
            buffer.removeFirst(offset)
            offset = 0
        }
    }

    static func read(_ bytes: [UInt8], _ start: Int, _ count: Int) -> UInt64 {
        bytes[start..<(start + count)].reduce(0) { $0 << 8 | UInt64($1) }
    }
}

// MARK: - H.264 helpers

public enum H264 {
    /// Splits an Annex B byte stream (00 00 01 / 00 00 00 01 start codes) into NAL units.
    public static func nalUnits(_ data: [UInt8]) -> [[UInt8]] {
        var units: [[UInt8]] = []
        var start: Int?
        var i = 0
        while i + 2 < data.count {
            if data[i] == 0, data[i + 1] == 0, data[i + 2] == 1 {
                if let s = start {
                    var end = i
                    if end > s, data[end - 1] == 0 { end -= 1 } // 4-byte start code
                    units.append(Array(data[s..<end]))
                }
                i += 3
                start = i
            } else {
                i += 1
            }
        }
        if let s = start, s < data.count { units.append(Array(data[s...])) }
        return units.filter { !$0.isEmpty }
    }

    public static func type(_ nal: [UInt8]) -> UInt8 { nal.first.map { $0 & 0x1F } ?? 0 }

    public static let sps: UInt8 = 7
    public static let pps: UInt8 = 8

    /// Converts NAL units to AVCC (4-byte big-endian length prefixes), as Apple's decoders expect.
    public static func avcc(_ units: [[UInt8]]) -> [UInt8] {
        var out: [UInt8] = []
        for unit in units {
            out += Scrcpy.be(UInt64(unit.count), 4)
            out += unit
        }
        return out
    }
}
