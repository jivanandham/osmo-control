#if os(macOS)
import AppKit

/// Launch options used to render screenshots of the UI on a build machine:
/// `OSMO_DEMO=1` fills the app with sample data (no Bluetooth or adb),
/// `OSMO_PAGE=main|connect|settings|settings-motion|settings-phone|settings-advanced` picks what to show,
/// `OSMO_SNAPSHOT=/path.png` saves the window as an image and quits.
enum DemoMode {
    static let environment = ProcessInfo.processInfo.environment
    static var isOn: Bool { environment["OSMO_DEMO"] == "1" }
    static var page: String? { environment["OSMO_PAGE"] }
    static var snapshotPath: String? { environment["OSMO_SNAPSHOT"] }

    /// `OSMO_APPEARANCE=dark|light` forces the appearance for screenshots.
    @MainActor
    static func applyAppearance() {
        switch environment["OSMO_APPEARANCE"] {
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        default: break
        }
    }

    @MainActor
    static func scheduleSnapshot() {
        guard let path = snapshotPath else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            // Titled windows only: skips the menu bar icon's window.
            let visible = NSApp.windows.filter { $0.isVisible && $0.styleMask.contains(.titled) }
            let isSettings = page?.hasPrefix("settings") == true
            let window = isSettings
                ? visible.first { $0.title != "Osmo Control" }
                : visible.first { $0.title == "Osmo Control" } ?? visible.first
            guard let window else { exit(2) }
            if window.styleMask.contains(.resizable) {
                window.setFrame(NSRect(x: 40, y: 40, width: 1180, height: 820), display: true)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                // The window's frame view includes the title bar and toolbar.
                guard let view = window.contentView?.superview ?? window.contentView,
                      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(3) }
                view.cacheDisplay(in: view.bounds, to: rep)
                guard let png = rep.representation(using: .png, properties: [:]) else { exit(4) }
                do { try png.write(to: URL(fileURLWithPath: path)) } catch { exit(5) }
                exit(0)
            }
        }
    }
}
#endif
