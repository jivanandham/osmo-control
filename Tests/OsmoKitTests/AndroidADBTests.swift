import XCTest
@testable import OsmoKit

final class AndroidADBTests: XCTestCase {
    func testParsesDevices() {
        let output = """
        * daemon not running; starting now at tcp:5037
        * daemon started successfully
        List of devices attached
        28071JEGR12345         device usb:1-1 product:bluejay model:Pixel_6a device:bluejay transport_id:3
        0A1B2C3D               unauthorized usb:1-2 transport_id:4
        emulator-5554          offline transport_id:1

        """
        let devices = AndroidADB.parseDevices(output)
        XCTAssertEqual(devices.count, 3)
        XCTAssertEqual(devices[0], AndroidDevice(serial: "28071JEGR12345", state: .ready, model: "Pixel 6a"))
        XCTAssertEqual(devices[0].displayName, "Pixel 6a")
        XCTAssertEqual(devices[1].state, .unauthorized)
        XCTAssertEqual(devices[1].displayName, "0A1B2C3D")
        XCTAssertEqual(devices[2].state, .offline)
        XCTAssertTrue(AndroidADB.parseDevices("List of devices attached\n\n").isEmpty)
    }

    func testNewestMediaSkipsPendingAndOtherFiles() {
        let listing = """
        .pending-1734600000-PXL_20261219_101500123.jpg
        PXL_20261219_101455000.MP.jpg
        PXL_20261219_101400000.mp4
        .trashed-1735000000-PXL_20261201_090000000.jpg
        thumbnails
        PXL_20261219_101300000.RAW-01.MP.COVER.jpg
        PXL_20261219_101200000.dng
        """
        XCTAssertEqual(AndroidADB.newestMedia(fromListing: listing, limit: 3),
                       ["PXL_20261219_101455000.MP.jpg", "PXL_20261219_101400000.mp4",
                        "PXL_20261219_101300000.RAW-01.MP.COVER.jpg"])
        XCTAssertEqual(AndroidADB.newestMedia(fromListing: listing, limit: 0), [])
    }

    func testCommandArguments() {
        XCTAssertEqual(AndroidADB.keyEvent(.volumeDown, serial: "X"), ["-s", "X", "shell", "input", "keyevent", "25"])
        XCTAssertEqual(AndroidADB.openCamera(video: true, serial: "X").last, "android.media.action.VIDEO_CAMERA")
        XCTAssertEqual(AndroidADB.pull("a.jpg", to: "/tmp", serial: "X"), ["-s", "X", "pull", "/sdcard/DCIM/Camera/a.jpg", "/tmp"])
        XCTAssertEqual(AndroidADB.scrcpyCamera(serial: "X", title: "T", back: true, recordTo: "/m.mp4"),
                       ["--serial=X", "--video-source=camera", "--camera-facing=back", "--camera-ar=16:9", "--window-title=T", "--record=/m.mp4"])
    }
}
