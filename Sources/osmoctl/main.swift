import Foundation
import OsmoKit

let usage = """
osmoctl — control a DJI Osmo Mobile gimbal over Bluetooth LE

USAGE
  osmoctl scan [--seconds 8]
  osmoctl move   [--yaw D] [--pitch D] [--roll D] [--time S] [--relative]
  osmoctl speed  [--yaw D/s] [--pitch D/s] [--roll D/s] [--seconds S]
  osmoctl recenter [--time S] [--portrait]
  osmoctl portrait | landscape [--time S]
  osmoctl send <cmdSet> <cmdId> [payload hex…]
  osmoctl raw <hex bytes…>
  osmoctl monitor [--seconds S]

COMMON OPTIONS
  --device <text>   connect to the device whose name or UUID contains <text>
                    (default: first device that looks like an Osmo gimbal)
  --timeout <s>     give up if no gimbal is ready after this long (default 20)

EXAMPLES
  osmoctl move --yaw 45 --pitch -10 --time 2        # absolute angles, over 2 s
  osmoctl move --yaw 90 --relative                  # pan 90° right from current
  osmoctl speed --yaw 20 --seconds 5                # pan at 20°/s for 5 s
  osmoctl monitor --seconds 30                      # print packets from the gimbal
"""

// MARK: - Arguments

var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first, !["-h", "--help", "help"].contains(command) else {
    print(usage)
    exit(args.isEmpty ? 1 : 0)
}
args.removeFirst()

func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: "--\(name)"), i + 1 < args.count else { return nil }
    let value = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return value
}

func number(_ name: String, _ fallback: Double) -> Double {
    guard let text = option(name) else { return fallback }
    guard let value = Double(text) else { fail("--\(name) expects a number, got \(text)") }
    return value
}

func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: "--\(name)") else { return false }
    args.remove(at: i)
    return true
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(("error: " + message + "\n").data(using: .utf8)!)
    exit(1)
}

let deviceFilter = option("device")?.lowercased()
let timeout = number("timeout", 20)

#if canImport(CoreBluetooth)

let ble = OsmoBluetooth()
ble.autoReconnect = false
var started = false
var target: UUID?

func finish(after delay: TimeInterval = 0.4, code: Int32 = 0) {
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { // let queued writes go out
        ble.disconnect()
        exit(code)
    }
}

/// Connects to the selected gimbal, then runs `action` once it is ready.
func withGimbal(_ action: @escaping () -> Void) {
    ble.onLog = { FileHandle.standardError.write(("· " + $0 + "\n").data(using: .utf8)!) }
    ble.onDevicesChanged = { devices in
        guard !started, target == nil else { return }
        let match = devices.first { d in
            if let filter = deviceFilter {
                return d.name.lowercased().contains(filter) || d.id.uuidString.lowercased().contains(filter)
            }
            return d.looksLikeGimbal
        }
        if let match {
            target = match.id
            ble.connect(match.id)
        }
    }
    ble.onStatus = { status in
        switch status {
        case .ready:
            guard !started else { return }
            started = true
            action()
        case let .failed(reason), let .unavailable(reason):
            fail(reason)
        default:
            break
        }
    }
    ble.startScan()
    DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
        if !started { fail("no gimbal ready after \(Int(timeout)) s — is it on, and not connected to a phone?") }
    }
}

func printFrames() {
    ble.onFrame = { frame in
        var line = frame.description
        if let telemetry = GimbalTelemetry(frame: frame) { line += "   ⇒ \(telemetry)" }
        print(line)
    }
}

switch command {
case "scan":
    let seconds = number("seconds", 8)
    ble.onDevicesChanged = { _ in }
    ble.startScan()
    FileHandle.standardError.write("Scanning for \(Int(seconds)) s…\n".data(using: .utf8)!)
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
        ble.stopScan()
        for d in ble.sortedDevices {
            let tag = d.looksLikeGimbal ? "★" : " "
            let rssi = d.alreadyConnected ? "paired" : "\(d.rssi) dBm"
            print("\(tag) \(d.name.padding(toLength: 28, withPad: " ", startingAt: 0)) \(rssi.padding(toLength: 9, withPad: " ", startingAt: 0)) \(d.id)")
        }
        exit(0)
    }

case "move":
    let yaw = number("yaw", 0), pitch = number("pitch", 0), roll = number("roll", 0)
    let time = number("time", 1.5)
    let mode: RotationMode = flag("relative") ? .relative : .absolute
    withGimbal {
        ble.send(GimbalProtocol.rotate(yaw: yaw, pitch: pitch, roll: roll, duration: time,
                                       mode: mode, sequence: ble.nextSequence()))
        finish(after: min(time, GimbalProtocol.maxDuration) + 0.3)
    }

case "recenter":
    let time = number("time", 1.0)
    let orientation: GimbalOrientation = flag("portrait") ? .portrait : .landscape
    withGimbal {
        ble.send(GimbalProtocol.recenter(duration: time, orientation: orientation, sequence: ble.nextSequence()))
        finish(after: time + 0.3)
    }

case "portrait", "landscape":
    let time = number("time", 1.2)
    let orientation: GimbalOrientation = command == "portrait" ? .portrait : .landscape
    withGimbal {
        ble.send(GimbalProtocol.orientation(orientation, duration: time, sequence: ble.nextSequence()))
        finish(after: time + 0.3)
    }

case "speed":
    let yaw = number("yaw", 0), pitch = number("pitch", 0), roll = number("roll", 0)
    let seconds = number("seconds", 1)
    withGimbal {
        let end = Date().addingTimeInterval(seconds)
        func pulse() {
            let remaining = end.timeIntervalSinceNow
            guard remaining > 0 else {
                ble.send(GimbalProtocol.stop(sequence: ble.nextSequence()))
                return finish()
            }
            ble.send(GimbalProtocol.rotate(yaw: yaw, pitch: pitch, roll: roll, duration: min(0.5, remaining),
                                           mode: .speed, sequence: ble.nextSequence()))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: pulse)
        }
        pulse()
    }

case "send":
    guard let bytes = Hex.parse(args.joined()), bytes.count >= 2 else { fail("usage: osmoctl send <cmdSet> <cmdId> [payload hex]") }
    let frame = DUMLFrame(sequence: 0, commandSet: bytes[0], commandID: bytes[1], payload: Array(bytes.dropFirst(2)))
    withGimbal {
        printFrames()
        var f = frame
        f.sequence = ble.nextSequence()
        print("→ " + f.encoded().hexString)
        ble.send(f)
        finish(after: 1.5) // show any replies
    }

case "raw":
    guard let bytes = Hex.parse(args.joined()), !bytes.isEmpty else { fail("usage: osmoctl raw <hex bytes>") }
    withGimbal {
        printFrames()
        ble.sendRaw(bytes)
        finish(after: 1.5)
    }

case "monitor":
    let seconds = number("seconds", 3600)
    withGimbal {
        printFrames()
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { finish(after: 0) }
    }

default:
    fail("unknown command '\(command)'\n\n\(usage)")
}

signal(SIGINT, SIG_IGN)
let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigint.setEventHandler {
    if ble.status.isReady { ble.send(GimbalProtocol.stop(sequence: ble.nextSequence())) }
    finish(after: 0.2, code: 130)
}
sigint.resume()
dispatchMain()

#else
_ = command
fail("osmoctl needs CoreBluetooth (macOS). On Linux use the protocol library only.")
#endif
