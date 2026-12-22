# Osmo Control

A native macOS app (and command-line tool) that controls a **DJI Osmo Mobile** gimbal from a Mac mini or MacBook Pro over Bluetooth LE. You don't need a phone or the DJI Mimo app.

- **Live control:** an on-screen joystick, the keyboard (arrows/WASD), or any game controller (Xbox, PlayStation or MFi).
- **Move to angle** (Settings › Motion): absolute or relative yaw, pitch and roll, with a set move time.
- **Time-lapse** (Settings › Motion): slow, steady pans over many minutes, optionally with a phone photo every few seconds. A running time-lapse shows at the top of the picture with a Stop button.
- **Center Stage:** automatic framing of the people in the phone's live view, like Center Stage on a Mac or iPad, using Apple's Vision framework on the Mac.
- **Battery** readout, and attitude when the gimbal reports it.
- **Phone camera over USB:** control the phone on the gimbal (tested target: Pixel 6a): open photo/video mode, take a photo or start/stop recording, see a live view on the Mac, copy new photos to the Mac, and take photos automatically during a timed pan.
- **Protocol console:** send raw DUML commands and watch the packets coming in, to explore models that aren't supported yet.
- **`osmoctl`:** a CLI for scripts, Stream Deck, Shortcuts and OBS.

## Compatibility

| Model | Status |
|---|---|
| Osmo Mobile 2, 3, 4 | The protocol was checked on real hardware by the [om-research](https://github.com/alkersan/om-research) project. This app sends byte-for-byte the same commands. |
| Osmo Mobile 5 / OM SE / 6 / 7 / 8 | **Untested.** If the gimbal exposes BLE service `FFF0`, it will probably work. Newer firmware may require an authentication handshake. If so, the app tells you the control service wasn't found or nothing moves, and you can use the console to experiment. |

The protocol is reverse-engineered and DJI doesn't support it. Use at your own risk.

## Install (no Xcode needed)

GitHub builds the app on every push. It runs on macOS 13 Ventura or later, on Apple silicon and Intel.

1. Download `OsmoControl.dmg`. Tagged versions are on the repository's **Releases** page. For the latest build, open the **Actions** tab, pick the newest *Build macOS app* run and download the **OsmoControl** artifact.
2. Open the DMG and drag **Osmo Control** into **Applications**.
3. The app isn't signed with a paid Apple Developer ID, so the first time macOS says it can't verify the app. Open it once, then go to **System Settings → Privacy & Security** and click **Open Anyway**. Or run:

```bash
xattr -dr com.apple.quarantine "/Applications/Osmo Control.app"
```

4. Allow Bluetooth when asked.

To publish a new version, create a GitHub Release (for example tag `v1.1.0`) on the repository page. The workflow builds the app and attaches the DMG and the CLI to that release automatically.

## Build it yourself

Requires Xcode 15+ or just the Xcode Command Line Tools (`xcode-select --install`). When the full Xcode app is installed, the script uses it automatically.

```bash
cd OsmoControl
```

```bash
./scripts/build-app.sh
```

```bash
open "build/Osmo Control.app"
```

The script also produces `build/OsmoControl.dmg` (drag-to-install) and `build/osmoctl`.

The first launch asks for Bluetooth permission. Allow it. If you denied it earlier, go to **System Settings → Privacy & Security → Bluetooth**.

You can also open `Package.swift` in Xcode and run the `OsmoControl` scheme. You can also run `swift run OsmoControl` from Terminal. In that case Terminal is the app that needs Bluetooth permission.

## Connecting

1. Unfold the Osmo and power it on.
2. **Disconnect it from your phone.** Close DJI Mimo or turn off the phone's Bluetooth. The gimbal accepts only one controller at a time.
3. The app scans automatically. Click **Connect** next to the device. Its name usually starts with `OM`. Gimbals are listed first, and **Show all Bluetooth devices** shows everything.
4. The app remembers the gimbal and reconnects automatically on later launches, and also after the link drops.

If the gimbal is paired to the Mac as a Bluetooth keyboard (the shutter button uses HID), it shows up as *Paired with this Mac*. You can still connect to it.

## Controls

| Input | Action |
|---|---|
| ← → / A D | Pan (yaw) |
| ↑ ↓ / W S | Tilt (pitch) |
| Q / E | Roll |
| hold Shift | Precision mode (¼ speed) |
| C or ⌘R | Recenter |
| P or ⇧⌘P | Phone shutter (photo, or start/stop recording) |
| Esc or ⌘. | Stop |
| Game controller left stick | Pan / tilt |
| Right stick X | Roll |
| A / ✕ | Recenter |
| B / ◯ | Stop |
| X / □ | Phone shutter |
| L1 / R1 | Max speed −/+ 10°/s |

**Menu bar:** the aperture icon at the top right of the screen has the same controls (gimbal and phone status, Recenter, Stop, Take Photo / Record, Photo / Video) and works while the window is closed or another app is in front. Closing the window keeps the app running there. Use Quit in that menu to exit.

Live control sends speed commands at 10 Hz. Each command only lasts 0.3 s, so the gimbal stops by itself if the Mac sleeps or the app quits mid-move.

## Phone camera (Android over USB)

Osmo Control controls the phone mounted on the gimbal through its USB cable. It uses two free tools: Google's `adb` and `scrcpy`.

**One-time setup**

1. On the phone, go to Settings → About phone and tap **Build number** 7 times.
2. Go to Settings → System → Developer options and turn on **USB debugging**.
3. Connect the cable and tap **Allow** on the phone. Tick *Always allow from this computer*.
4. On the Mac, install the tools (needs [Homebrew](https://brew.sh)):

```bash
brew install android-platform-tools scrcpy
```

**The main window** is the camera picture, filling the window. A small bar floats over it and fades away when you stop moving the mouse:

| Control | What happens |
|---|---|
| Photo / Video | Chooses what the shutter does. Switching never restarts the picture |
| Shutter (P) | Takes a photo, or starts/stops a video. A red square means it's recording |
| Center Stage (T) | Keeps people framed (see below) |
| Switch camera | Swaps the back and front camera (Camera Only view). A recording in progress is saved first |
| ••• menu | Camera Only or Camera App view, turn the camera on/off, open it in a separate window, copy the phone's latest photos to the Mac |
| Gimbal (bottom left) | A small stick with Recenter and Stop, once the gimbal is connected. Until then, a **Connect Gimbal** button |

The camera turns on by itself when you plug the phone in, and reconnects by itself if the cable or phone hiccups. The last picture stays on screen while it does (up to 15 seconds if the cable is out). After a photo or video, click **Show** in the message at the top to find it in Finder.

**Two views**

- **Camera Only** (default): the camera's picture without the camera app (Android 12+), in 16:9 widescreen like the phone's own video. Photos and videos are taken by the Mac from the picture, framed like the preview, and saved to `Pictures/Osmo Control` and `Movies/Osmo Control`. The phone's camera app is never opened, so nothing interrupts the picture.
- **Camera App**: the phone's camera app inside Osmo Control. Click on the picture to tap the phone (zoom, lens, settings). Photos and videos are saved on the phone; the shutter presses the volume key, which Google Camera uses as its shutter.

**Also**: Settings › Motion › Time-lapse can take a photo every N seconds while the gimbal pans slowly.

Notes:
- Unlock the phone first. Android doesn't allow unlocking a PIN-protected phone this way.
- Android lets one app use the camera at a time, so don't open the phone's camera app yourself while you're in Camera Only view.
- If your camera app uses a different shutter key, switch **Shutter** to *Camera key*.

## Center Stage

Like Center Stage on a Mac or iPad: the app finds the people in the phone's picture and smoothly crops and zooms the preview to keep everyone framed.

1. Show the phone's camera in the app (Camera App or Camera Only).
2. Click the **Center Stage** button (the person in a frame) in the floating bar, or press **T**.

It frames everyone in view together and leaves room above their heads. It glides gently, ignores small movements, and zooms back out a few seconds after people leave. When nobody faces the camera, it follows upper bodies instead. Choose **Close**, **Medium** or **Wide** framing in **Settings › Phone**. Photos and videos taken in Camera Only view while Center Stage is on are framed the same way. The gimbal doesn't move: the framing is digital, done on the Mac, and nothing leaves your computer.

## Command-line tool

`build/osmoctl` is built next to the app:

```bash
osmoctl scan
```

```bash
osmoctl move --yaw 45 --pitch -10 --time 2
```

```bash
osmoctl move --yaw 90 --relative
```

```bash
osmoctl speed --yaw 20 --seconds 5
```

```bash
osmoctl recenter
```

```bash
osmoctl monitor --seconds 30
```

```bash
osmoctl send 04 0c 00 00 00 00 00 00 80 05
```

Pass `--device <name or UUID fragment>` to choose a gimbal when more than one is nearby. When you run it from Terminal, macOS asks you to give Terminal Bluetooth access.

## Protocol summary

The gimbal uses DJI's **DUML** framing over a vendor GATT service:

| | UUID |
|---|---|
| Service | `0000FFF0-0000-1000-8000-00805F9B34FB` |
| Write (commands) | `FFF5` |
| Notify (replies / telemetry) | `FFF4` |

```
0x55 | len:10 bits + ver:6 bits (LE) | crc8 | sender | receiver | seq (LE16) | cmdType | cmdSet | cmdId | payload | crc16 (LE)
crc8:  reflected poly 0x31,   seed 0x77,   over bytes 0-2
crc16: reflected poly 0x1021, seed 0x3692, over everything before the crc16
```

Gimbal rotation uses `sender 0x02 → receiver 0x04`, cmdSet `0x04`, cmdId `0x14` (angle) or `0x0C` (speed):

```
yaw:int16  roll:int16  pitch:int16  mode:uint8  time:uint8
units: 0.1° (or 0.1°/s), time in 0.1 s; mode 0x04 relative, 0x05 absolute, 0x80 speed
```

Telemetry: `05:06` is the battery push (`payload[0]` = %, last byte = charging). `04:05` is decoded as an attitude push. The attitude decoding is experimental: other DJI gimbals use that format, and it isn't confirmed on the Osmo.

Everything above lives in `Sources/OsmoKit`. The unit tests in `Tests/OsmoKitTests` check it against packets captured from DJI's own app.

```bash
swift test
```

## Project layout

```
Sources/OsmoKit/        DUML framing, CRCs, gimbal commands, CoreBluetooth transport, adb helpers
Sources/OsmoControl/    SwiftUI app: UI, keyboard + game controller input, control loop
Sources/osmoctl/        command-line tool
Tests/OsmoKitTests/     protocol tests (run on macOS or Linux)
Resources/               Info.plist (Bluetooth usage description) and AppIcon.png
.github/workflows/       macOS build: tests, universal .app, DMG, releases
scripts/build-app.sh    builds and ad-hoc signs the .app, DMG and CLI
```

## Troubleshooting

- **Gimbal not listed:** it is probably still connected to your phone, or it is folded or asleep. Turn on *Show all Bluetooth devices*.
- **"Does not expose the Osmo control service":** the model or firmware uses a different service. The log lists every service and characteristic the gimbal reports. Please share that list.
- **Connected but it doesn't move:** open the console, turn on *Log incoming packets*, and try **Recenter**. If no `04:xx` replies arrive, the firmware probably needs a handshake that isn't implemented yet.
- **Permission prompt never appears:** run the bundled `.app` from `build/`, not a bare binary, or reset the permission with `tccutil reset BluetoothAlways local.osmocontrol.app`.

## Credits

The protocol details come from Dmytro Aleksandrov's [om-research](https://github.com/alkersan/om-research) (MIT). That project has no code in this app.
