# Osmo Control

A native macOS app (and command-line tool) that controls a **DJI Osmo Mobile** gimbal from a Mac mini or MacBook Pro over Bluetooth LE. You don't need a phone or the DJI Mimo app.

- **Live control:** an on-screen joystick, the keyboard (arrows/WASD), or any game controller (Xbox, PlayStation or MFi).
- **Move to angle** (Settings › Motion): absolute or relative yaw, pitch and roll, with a set move time.
- **Time-lapse** (Settings › Motion): slow, steady pans over many minutes, optionally with a phone photo every few seconds. A running time-lapse shows under the preview with a Stop button.
- **Subject tracking:** keeps a face, a person or an object you box in the middle of the picture, using Apple's Vision framework on the phone's live view. It's like ActiveTrack, but it runs on the Mac.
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
| C or ⌘R | Recenter (keeps the current orientation) |
| O or ⌘O | Switch landscape / portrait |
| P or ⇧⌘P | Phone shutter (photo, or start/stop recording) |
| Esc or ⌘. | Stop |
| Game controller left stick | Pan / tilt |
| Right stick X | Roll |
| A / ✕ | Recenter |
| B / ◯ | Stop |
| X / □ | Phone shutter |
| Y / △ | Switch landscape / portrait |
| L1 / R1 | Max speed −/+ 10°/s |

**Menu bar:** the aperture icon at the top right of the screen has the same controls (gimbal and phone status, Landscape / Portrait, Recenter, Stop, Take Photo / Record, Photo / Video) and works while the window is closed or another app is in front. Closing the window keeps the app running there. Use Quit in that menu to exit.

**Landscape / portrait:** the switch under the joystick turns the phone with the roll motor (absolute roll 90° for portrait, 0° for landscape). DJI hasn't published a dedicated orientation command, so this is the same rotate command the joystick uses. Some firmware limits how far roll can go. If the phone nods up and down instead of turning sideways, open **Settings → General → Landscape / Portrait**. Use **Test Tilt** and **Test Roll** to see which motor answers, then turn on **Swap tilt and roll** if they are reversed. You can also pick which way portrait turns. If yours stops short, turn the clamp by hand or use the gimbal's own button (on most OM models, a double or triple press of M or the trigger). From the terminal: `osmoctl portrait` / `osmoctl landscape`.

Live control sends speed commands at 10 Hz. Each command only lasts 0.3 s, so the gimbal stops by itself if the Mac sleeps or the app quits mid-move.

## Phone camera (Android over USB)

The **Phone camera** panel controls the phone mounted on the gimbal through its USB cable. It uses two free tools: Google's `adb` and `scrcpy`.

**One-time setup**

1. On the phone, go to Settings → About phone and tap **Build number** 7 times.
2. Go to Settings → System → Developer options and turn on **USB debugging**.
3. Connect the cable and tap **Allow** on the phone. Tick *Always allow from this computer*.
4. On the Mac, install the tools (needs [Homebrew](https://brew.sh)):

```bash
brew install android-platform-tools scrcpy
```

**What it can do** (camera controls are on the main screen; setup is in Settings → Phone)

| Button | What happens |
|---|---|
| Preview → Camera App | Shows the phone's camera app inside Osmo Control. Click on the picture to tap the phone (zoom, lens, settings) |
| Preview → Camera Only | Shows the camera's picture inside Osmo Control, without the camera app (Android 12+) |
| Preview → Record | Records whatever the preview shows to an MP4 in `Movies/Osmo Control` |
| Photo mode / Video mode | Opens the camera app in that mode |
| Shutter / Record (P) | Presses the volume key, which Google Camera uses as the shutter by default: takes a photo, or starts/stops a video |
| Mirror phone screen | Shows the phone's screen in a Mac window. Click on it to use every camera control: zoom, lens, settings |
| Camera feed | Streams the phone's camera straight to a Mac window. You can capture that window in OBS |
| Record feed to Mac | Same, and saves an MP4 in `Movies/Osmo Control` |
| Copy latest N to Mac | Copies the newest photos/videos to `Pictures/Osmo Control` |
| Settings › Motion › Time-lapse with Phone photo every N s | Motion time-lapse: the gimbal pans slowly while the phone takes a photo at each interval |

Notes:
- Unlock the phone first. Android doesn't allow unlocking a PIN-protected phone this way.
- *Camera feed* and the phone's camera app can't use the camera at the same time. Use *Mirror phone screen* while the camera app is open.
- If your camera app uses a different shutter key, switch **Shutter** to *Camera key*.

## Subject tracking

1. Show the phone's camera in the app (Camera App or Camera Only).
2. Click **Track** under the preview (or press **T**) and pick **Face**, **Person** or **Object**. For Object, drag a box around the subject on the preview.
3. A yellow box follows the subject, and the gimbal turns to keep it centred. Press **Stop Tracking**, **T** or **Esc** to stop.

Moving the joystick, keys or controller always takes over; tracking resumes when you let go. The video is decoded and analysed on the Mac (about 20 frames a second), so nothing leaves your computer.

If the gimbal turns away from the subject, open **Settings › Motion › Subject Tracking** and reverse pan or tilt. If it pans when it should tilt, turn on **Swap pan and tilt**. **Follow speed** sets how quickly it catches up. The front lens in Camera Only view is reversed automatically.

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
