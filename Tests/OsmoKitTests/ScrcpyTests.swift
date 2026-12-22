import XCTest
@testable import OsmoKit

final class ScrcpyTests: XCTestCase {
    func testParsesVersion() {
        XCTAssertEqual(Scrcpy.parseVersion("scrcpy 5.1 <https://github.com/Genymobile/scrcpy>\n\nDependencies (compiled / linked):\n"), "5.1")
        XCTAssertEqual(Scrcpy.parseVersion("scrcpy 3.3.4 <https://github.com/Genymobile/scrcpy>"), "3.3.4")
        XCTAssertNil(Scrcpy.parseVersion("command not found"))
        XCTAssertEqual(Scrcpy.StreamFormat(version: "5.1"), .sessions)
        XCTAssertEqual(Scrcpy.StreamFormat(version: "4.0"), .sessions)
        XCTAssertEqual(Scrcpy.StreamFormat(version: "3.3.4"), .legacy)
    }

    func testServerArguments() {
        let camera = Scrcpy.serverArguments(serial: "S", version: "5.1", scid: 0x1234abcd,
                                            source: .camera(back: true), maxSize: 1280, control: false)
        XCTAssertEqual(camera, ["-s", "S", "shell", "CLASSPATH=/data/local/tmp/scrcpy-server.jar", "app_process", "/",
                                "com.genymobile.scrcpy.Server", "5.1", "scid=1234abcd", "log_level=info", "audio=false",
                                "video_codec=h264", "tunnel_forward=true", "max_size=1280", "control=false",
                                "video_source=camera", "camera_facing=back", "camera_ar=16:9"])
        let screen = Scrcpy.serverArguments(serial: "S", version: "5.1", scid: 1, source: .screen, maxSize: 1600, control: true)
        XCTAssertFalse(screen.contains("control=false"))
        XCTAssertTrue(screen.contains("stay_awake=true"))
        XCTAssertEqual(Scrcpy.socketName(scid: 0x1234abcd), "scrcpy_1234abcd")
    }

    func testTouchMessageLayout() {
        let msg = Scrcpy.touch(.down, x: 540, y: 1200, width: 1080, height: 2400)
        XCTAssertEqual(msg.count, 32)
        XCTAssertEqual(msg[0], 2)            // INJECT_TOUCH_EVENT
        XCTAssertEqual(msg[1], 0)            // ACTION_DOWN
        XCTAssertEqual(Array(msg[2..<10]), [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE]) // generic finger
        XCTAssertEqual(Array(msg[10..<14]), [0, 0, 0x02, 0x1C])  // x = 540
        XCTAssertEqual(Array(msg[14..<18]), [0, 0, 0x04, 0xB0])  // y = 1200
        XCTAssertEqual(Array(msg[18..<22]), [0x04, 0x38, 0x09, 0x60]) // 1080 x 2400
        XCTAssertEqual(Array(msg[22..<24]), [0xFF, 0xFF])        // pressure 1.0
        XCTAssertEqual(Array(Scrcpy.touch(.up, x: 0, y: 0, width: 1, height: 1)[22..<24]), [0, 0])
    }

    private func header(_ ptsFlags: UInt64, _ length: Int) -> [UInt8] {
        Scrcpy.be(ptsFlags, 8) + Scrcpy.be(UInt64(length), 4)
    }

    private func deviceName(_ name: String) -> [UInt8] {
        Array(name.utf8) + [UInt8](repeating: 0, count: Scrcpy.deviceNameLength - name.utf8.count)
    }

    func testParsesSessionFormatInSmallChunks() throws {
        var stream = deviceName("Pixel 6a")
        stream += Scrcpy.be(UInt64(Scrcpy.codecH264), 4)
        stream += [0x80, 0, 0, 0] + Scrcpy.be(1080, 4) + Scrcpy.be(2400, 4)          // session
        stream += header(1 << 62, 3) + [0xA, 0xB, 0xC]                                // config
        stream += header((1 << 61) | 1_000, 2) + [0x1, 0x2]                           // key frame, pts 1000
        stream += header(2_000, 1) + [0x3]                                            // normal frame
        stream += [0x80, 0, 0, 1] + Scrcpy.be(2400, 4) + Scrcpy.be(1080, 4)          // rotated

        let parser = ScrcpyStreamParser(format: .sessions)
        var events: [ScrcpyStreamParser.Event] = []
        for chunk in stride(from: 0, to: stream.count, by: 5) {
            events += try parser.feed(stream[chunk..<min(chunk + 5, stream.count)])
        }
        XCTAssertEqual(events, [
            .deviceName("Pixel 6a"),
            .codec(Scrcpy.codecH264),
            .videoSize(width: 1080, height: 2400),
            .packet(pts: 0, isConfig: true, isKeyFrame: false, data: [0xA, 0xB, 0xC]),
            .packet(pts: 1_000, isConfig: false, isKeyFrame: true, data: [0x1, 0x2]),
            .packet(pts: 2_000, isConfig: false, isKeyFrame: false, data: [0x3]),
            .videoSize(width: 2400, height: 1080),
        ])
    }

    func testParsesLegacyFormat() throws {
        var stream = deviceName("Pixel")
        stream += Scrcpy.be(UInt64(Scrcpy.codecH264), 4) + Scrcpy.be(1280, 4) + Scrcpy.be(720, 4)
        stream += header(1 << 63, 1) + [0x9]
        stream += header((1 << 62) | 42, 1) + [0x8]
        let events = try ScrcpyStreamParser(format: .legacy).feed(stream)
        XCTAssertEqual(events, [
            .deviceName("Pixel"),
            .codec(Scrcpy.codecH264),
            .videoSize(width: 1280, height: 720),
            .packet(pts: 0, isConfig: true, isKeyFrame: false, data: [0x9]),
            .packet(pts: 42, isConfig: false, isKeyFrame: true, data: [0x8]),
        ])
    }

    func testRejectsCorruptLength() {
        let parser = ScrcpyStreamParser(format: .sessions)
        var stream = deviceName("x") + Scrcpy.be(UInt64(Scrcpy.codecH264), 4)
        stream += header(0, 0)
        XCTAssertThrowsError(try parser.feed(stream))
    }

    func testH264NalSplittingAndAVCC() {
        let annexB: [UInt8] = [0, 0, 0, 1, 0x67, 0xAA, 0xBB, 0, 0, 1, 0x68, 0xCC, 0, 0, 0, 1, 0x65, 0x01, 0x02]
        let units = H264.nalUnits(annexB)
        XCTAssertEqual(units, [[0x67, 0xAA, 0xBB], [0x68, 0xCC], [0x65, 0x01, 0x02]])
        XCTAssertEqual(units.map(H264.type), [H264.sps, H264.pps, 5])
        XCTAssertEqual(H264.avcc([[0x65, 0x01]]), [0, 0, 0, 2, 0x65, 0x01])
        XCTAssertEqual(H264.nalUnits([0x65, 0x01]), []) // no start code
    }
}
