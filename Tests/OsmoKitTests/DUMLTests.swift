import XCTest
@testable import OsmoKit

final class DUMLTests: XCTestCase {
    /// Packets captured from the official app talking to an Osmo Mobile
    /// (published in github.com/alkersan/om-research).
    let captured: [[UInt8]] = [
        Hex.parse("55 15 04 a9 02 04 47 00 40 04 14 c2 01 00 00 20 00 05 0f eb 63")!,
        Hex.parse("55 15 04 a9 02 04 5e 00 40 04 14 3e fe 00 00 20 00 05 0f a2 e7")!,
        Hex.parse("55 15 04 a9 02 03 1c 00 40 03 f8 ef 97 90 92 ef 39 63 f5 5e aa")!,
    ]

    func testHeaderChecksum() {
        XCTAssertEqual(DUMLChecksum.crc8([0x55, 0x15, 0x04]), 0xA9)
        XCTAssertEqual(DUMLChecksum.crc8([0x55, 0x0E, 0x04]), 0x66)
        XCTAssertEqual(DUMLChecksum.crc8([0x55, 0x19, 0x04]), 0xE4)
        XCTAssertEqual(DUMLChecksum.crc8([0x55, 0x13, 0x04]), 0x03)
    }

    func testDecodesCapturedPackets() throws {
        let frame = try DUMLFrame(decoding: captured[0])
        XCTAssertEqual(frame.sender, 0x02)
        XCTAssertEqual(frame.receiver, 0x04)
        XCTAssertEqual(frame.sequence, 0x47)
        XCTAssertEqual(frame.commandType, 0x40)
        XCTAssertEqual(frame.commandSet, 0x04)
        XCTAssertEqual(frame.commandID, 0x14)
        XCTAssertEqual(frame.payload, [0xC2, 0x01, 0x00, 0x00, 0x20, 0x00, 0x05, 0x0F])
        for packet in captured {
            XCTAssertEqual(try DUMLFrame(decoding: packet).encoded(), packet, "round trip")
        }
    }

    func testRotateCommandMatchesOfficialApp() {
        // Official app: absolute, yaw 45.0°, roll 0, pitch 3.2°, 1.5 s, seq 0x47, type 0x40.
        let frame = GimbalProtocol.rotate(yaw: 45, pitch: 3.2, roll: 0, duration: 1.5,
                                          mode: .absolute, sequence: 0x47, commandType: 0x40)
        XCTAssertEqual(frame.encoded(), captured[0])
        let back = GimbalProtocol.rotate(yaw: -45, pitch: 3.2, roll: 0, duration: 1.5,
                                         mode: .absolute, sequence: 0x5E, commandType: 0x40)
        XCTAssertEqual(back.encoded(), captured[1])
    }

    func testSpeedCommandMatchesReferenceImplementation() {
        // Same bytes the om-research Python driver sends for yaw -150°/s for 1 s.
        let frame = GimbalProtocol.rotate(yaw: -150, pitch: 0, duration: 1, mode: .speed, sequence: 1)
        XCTAssertEqual(frame.encoded(), Hex.parse("551504a90204010000040c24fa00000000800a049e"))
    }

    func testValueClamping() {
        let frame = GimbalProtocol.rotate(yaw: 10_000, pitch: -10_000, duration: 100, mode: .relative, sequence: 1)
        XCTAssertEqual(Array(frame.payload[0..<2]), [0xFF, 0x7F])
        XCTAssertEqual(Array(frame.payload[4..<6]), [0x00, 0x80])
        XCTAssertEqual(frame.payload[7], 255)
    }

    func testOrientationUsesAbsoluteRoll() {
        let portrait = GimbalProtocol.orientation(.portrait, duration: 1.2, sequence: 1)
        XCTAssertEqual(portrait.commandSet, 0x04)
        XCTAssertEqual(portrait.commandID, 0x14)
        // yaw 0, roll +90.0° (900 = 0x0384 LE), pitch 0, absolute, 1.2 s
        XCTAssertEqual(Array(portrait.payload), [0x00, 0x00, 0x84, 0x03, 0x00, 0x00, 0x05, 0x0C])
        let back = GimbalProtocol.recenter(orientation: .portrait, sequence: 2)
        XCTAssertEqual(Array(back.payload[2..<4]), [0x84, 0x03])
        XCTAssertEqual(Array(GimbalProtocol.recenter(sequence: 3).payload[2..<4]), [0x00, 0x00])
        XCTAssertEqual(GimbalOrientation.portrait.toggled, .landscape)
    }

    func testRejectsCorruptPackets() {
        var bad = captured[0]
        bad[12] ^= 0xFF
        XCTAssertThrowsError(try DUMLFrame(decoding: bad)) { XCTAssertEqual($0 as? DUMLFrame.DecodeError, .badChecksum) }
        var badHeader = captured[0]
        badHeader[3] = 0
        XCTAssertThrowsError(try DUMLFrame(decoding: badHeader))
    }

    func testStreamParserReassemblesChunksAndResyncs() {
        let parser = DUMLStreamParser()
        var stream: [UInt8] = [0x00, 0x55, 0x99] // garbage, including a false start byte
        stream += captured[0]
        var corrupt = captured[1]
        corrupt[15] ^= 0x01
        stream += corrupt
        stream += captured[2]
        var frames: [DUMLFrame] = []
        var i = 0
        while i < stream.count { // 7-byte chunks, like small BLE notifications
            frames += parser.feed(stream[i..<min(i + 7, stream.count)])
            i += 7
        }
        XCTAssertEqual(frames.map(\.sequence), [0x47, 0x1C])
    }

    func testTelemetry() {
        let battery = DUMLFrame(sender: 0x04, receiver: 0x02, sequence: 1, commandSet: 0x05, commandID: 0x06,
                                payload: [87, 0, 0, 1])
        XCTAssertEqual(GimbalTelemetry(frame: battery), .battery(percent: 87, charging: true))
        let attitude = DUMLFrame(sender: 0x04, receiver: 0x02, sequence: 1, commandSet: 0x04, commandID: 0x05,
                                 payload: [0x2C, 0x01, 0x00, 0x00, 0x7C, 0xFC])
        XCTAssertEqual(GimbalTelemetry(frame: attitude), .attitude(pitch: 30, roll: 0, yaw: -90))
    }

    func testHexParsing() {
        XCTAssertEqual(Hex.parse("0x55, 0x15"), [0x55, 0x15])
        XCTAssertEqual(Hex.parse("5515"), [0x55, 0x15])
        XCTAssertNil(Hex.parse("551"))
        XCTAssertNil(Hex.parse("zz"))
    }
}
