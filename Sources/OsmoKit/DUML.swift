import Foundation

// MARK: - Checksums

/// DJI's DUML checksums: a reflected CRC-8 (poly 0x31) seeded with 0x77 over the
/// first three header bytes, and a reflected CRC-16 (poly 0x1021) seeded with
/// 0x3692 over everything before the trailing checksum.
public enum DUMLChecksum {
    public static func crc8<S: Sequence>(_ bytes: S, seed: UInt8 = 0x77) -> UInt8 where S.Element == UInt8 {
        var crc = seed
        for byte in bytes {
            crc ^= byte
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0x8C : crc >> 1
            }
        }
        return crc
    }

    public static func crc16<S: Sequence>(_ bytes: S, seed: UInt16 = 0x3692) -> UInt16 where S.Element == UInt8 {
        var crc = seed
        for byte in bytes {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0x8408 : crc >> 1
            }
        }
        return crc
    }
}

// MARK: - Frame

/// One DUML packet.
///
/// ```
///  0      1-2            3     4       5         6-7  8        9       10     11..n-3  n-2..n-1
///  0x55   len|ver<<10    crc8  sender  receiver  seq  cmdType  cmdSet  cmdId  payload  crc16
/// ```
/// All multi-byte fields are little endian. `len` is the total packet length (10 bits).
public struct DUMLFrame: Equatable, CustomStringConvertible {
    public static let magic: UInt8 = 0x55
    public static let headerLength = 11
    public static let overhead = headerLength + 2
    public static let maxLength = 0x3FF

    public var sender: UInt8
    public var receiver: UInt8
    public var sequence: UInt16
    public var commandType: UInt8
    public var commandSet: UInt8
    public var commandID: UInt8
    public var payload: [UInt8]
    public var version: UInt8

    public init(sender: UInt8 = DUMLDevice.app,
                receiver: UInt8 = DUMLDevice.gimbal,
                sequence: UInt16,
                commandType: UInt8 = 0x00,
                commandSet: UInt8,
                commandID: UInt8,
                payload: [UInt8] = [],
                version: UInt8 = 1) {
        self.sender = sender
        self.receiver = receiver
        self.sequence = sequence
        self.commandType = commandType
        self.commandSet = commandSet
        self.commandID = commandID
        self.payload = payload
        self.version = version
    }

    /// `true` when bit 7 of the command type is set (the packet answers a request).
    public var isResponse: Bool { commandType & 0x80 != 0 }

    public var key: String { String(format: "%02X:%02X", commandSet, commandID) }

    public func encoded() -> [UInt8] {
        let length = Self.overhead + payload.count
        precondition(length <= Self.maxLength, "DUML payload too large")
        let lenField = UInt16(length) | (UInt16(version & 0x3F) << 10)
        var out: [UInt8] = [Self.magic, UInt8(lenField & 0xFF), UInt8(lenField >> 8)]
        out.append(DUMLChecksum.crc8(out))
        out += [sender, receiver, UInt8(sequence & 0xFF), UInt8(sequence >> 8),
                commandType, commandSet, commandID]
        out += payload
        let crc = DUMLChecksum.crc16(out)
        out += [UInt8(crc & 0xFF), UInt8(crc >> 8)]
        return out
    }

    public enum DecodeError: Error, Equatable {
        case tooShort, badMagic, badHeaderChecksum, lengthMismatch, badChecksum
    }

    /// Decodes exactly one complete packet.
    public init(decoding bytes: [UInt8]) throws {
        guard bytes.count >= Self.overhead else { throw DecodeError.tooShort }
        guard bytes[0] == Self.magic else { throw DecodeError.badMagic }
        guard DUMLChecksum.crc8(bytes[0..<3]) == bytes[3] else { throw DecodeError.badHeaderChecksum }
        let lenField = UInt16(bytes[1]) | UInt16(bytes[2]) << 8
        let length = Int(lenField & 0x3FF)
        guard length == bytes.count else { throw DecodeError.lengthMismatch }
        let crc = UInt16(bytes[length - 2]) | UInt16(bytes[length - 1]) << 8
        guard DUMLChecksum.crc16(bytes[0..<(length - 2)]) == crc else { throw DecodeError.badChecksum }
        self.init(sender: bytes[4],
                  receiver: bytes[5],
                  sequence: UInt16(bytes[6]) | UInt16(bytes[7]) << 8,
                  commandType: bytes[8],
                  commandSet: bytes[9],
                  commandID: bytes[10],
                  payload: Array(bytes[11..<(length - 2)]),
                  version: UInt8(lenField >> 10))
    }

    public var description: String {
        let dir = isResponse ? "rsp" : "req"
        return String(format: "%02X→%02X seq=%5d %@ %@ | ", sender, receiver, Int(sequence), dir, key)
            + payload.hexString
    }
}

/// Well-known DUML endpoint bytes used by the Osmo Mobile.
public enum DUMLDevice {
    public static let app: UInt8 = 0x02
    public static let gimbal: UInt8 = 0x04
}

// MARK: - Stream parser

/// Re-assembles DUML packets from BLE notification chunks. Garbage and corrupt
/// packets are skipped by re-synchronising on the next 0x55 byte.
public final class DUMLStreamParser {
    private var buffer: [UInt8] = []
    public private(set) var droppedBytes = 0

    public init() {}

    public func reset() { buffer.removeAll() }

    public func feed<S: Sequence>(_ data: S) -> [DUMLFrame] where S.Element == UInt8 {
        buffer.append(contentsOf: data)
        var frames: [DUMLFrame] = []
        while true {
            guard let start = buffer.firstIndex(of: DUMLFrame.magic) else {
                droppedBytes += buffer.count
                buffer.removeAll()
                break
            }
            if start > 0 {
                droppedBytes += start
                buffer.removeFirst(start)
            }
            guard buffer.count >= 4 else { break }
            guard DUMLChecksum.crc8(buffer[0..<3]) == buffer[3] else { skipOne(); continue }
            let length = Int((UInt16(buffer[1]) | UInt16(buffer[2]) << 8) & 0x3FF)
            guard length >= DUMLFrame.overhead else { skipOne(); continue }
            guard buffer.count >= length else { break }
            if let frame = try? DUMLFrame(decoding: Array(buffer[0..<length])) {
                frames.append(frame)
                buffer.removeFirst(length)
            } else {
                skipOne()
            }
        }
        return frames
    }

    private func skipOne() {
        droppedBytes += 1
        buffer.removeFirst()
    }
}

// MARK: - Hex helpers

public extension Sequence where Element == UInt8 {
    var hexString: String { map { String(format: "%02x", $0) }.joined(separator: " ") }
}

public enum Hex {
    /// Parses "55 15 04", "551504" or "0x55,0x15" style strings.
    public static func parse(_ text: String) -> [UInt8]? {
        let cleaned = text.lowercased()
            .replacingOccurrences(of: "0x", with: "")
            .filter { !" ,:\n\t".contains($0) }
        guard cleaned.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let next = cleaned.index(index, offsetBy: 2)
            guard let byte = UInt8(cleaned[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }
}
