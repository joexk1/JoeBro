#if DEBUG
import SwiftUI
import AppKit
import WebKit

/// Marketing screenshots without Screen Recording or an unlocked screen.
/// `-JoeBroDemo -JoeBroShots <dir>` opens the main window at 1440x900, walks the
/// key panels and writes PNGs of the window content (NSView.cacheDisplay), then quits.
/// Optional: `-JoeBroShotsPalettes ember,cobalt` (default: the launch palette).
/// WKWebView content (some email bodies) may come out blank.
@MainActor enum DemoShots {
    static var dir: String? {
        let a = ProcessInfo.processInfo.arguments
        guard DemoMode.active, let i = a.firstIndex(of: "-JoeBroShots"), a.indices.contains(i + 1) else { return nil }
        return a[i + 1]
    }

    private static func option(_ name: String) -> String? {
        let a = ProcessInfo.processInfo.arguments
        return a.firstIndex(of: name).flatMap { a.indices.contains($0 + 1) ? a[$0 + 1] : nil }
    }

    private static func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    private static func mainWindow() -> NSWindow? {
        NSApp.windows.first { $0.isVisible && $0.contentView != nil && $0.canBecomeMain }
            ?? NSApp.windows.first { $0.contentView != nil && $0.canBecomeMain }
    }

    private static func webViews(in v: NSView) -> [WKWebView] {
        (v as? WKWebView).map { [$0] } ?? v.subviews.flatMap { webViews(in: $0) }
    }

    /// The window as a PNG. cacheDisplay can't see WKWebView content (animated
    /// backdrops), so each web view is snapshotted and drawn underneath.
    private static func write(_ window: NSWindow, to path: String) async {
        guard let view = window.contentView?.superview ?? window.contentView else { return }
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        var layers: [(NSImage, NSRect)] = []
        for wv in webViews(in: view) where !wv.isHidden && wv.bounds.width > 10 {
            let cfg = WKSnapshotConfiguration()
            if let img = try? await wv.takeSnapshot(configuration: cfg) {
                layers.append((img, wv.convert(wv.bounds, to: view)))
            }
        }
        var out = rep
        if !layers.isEmpty, let full = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: rep.pixelsWide, pixelsHigh: rep.pixelsHigh,
                                                        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) {
            full.size = view.bounds.size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: full)
            for (img, r) in layers {
                let flipped = view.isFlipped ? NSRect(x: r.minX, y: view.bounds.height - r.maxY, width: r.width, height: r.height) : r
                img.draw(in: flipped)
            }
            rep.draw(in: NSRect(origin: .zero, size: view.bounds.size), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
            out = full
        }
        if let png = out.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
        }
    }

    /// `-JoeBroShotsExternal`: instead of drawing the window into a bitmap (which
    /// misses WKWebView/animated backdrops), each shot writes "<name> <windowNumber>"
    /// to `<dir>/.pending` and waits until a capturer (screencapture -l) deletes it.
    private static var external: Bool { ProcessInfo.processInfo.arguments.contains("-JoeBroShotsExternal") }

    private static func shoot(_ window: NSWindow, _ path: String) async {
        guard external else { await write(window, to: path); return }
        let pending = (dir ?? "/tmp") + "/.pending"
        try? "\((path as NSString).lastPathComponent) \(window.windowNumber)".write(toFile: pending, atomically: true, encoding: .utf8)
        for _ in 0..<150 where FileManager.default.fileExists(atPath: pending) { await wait(0.2) }
    }

    /// Looks for the production README shots: solid colour backdrop, light and dark.
    /// "light", "dark" or "dark:cobalt" (appearance, optional palette).
    private struct Look { let mode: String; let palette: String?
        var name: String { palette.map { "\(mode)-\($0)" } ?? mode } }
    private static var looks: [Look] {
        if ProcessInfo.processInfo.arguments.contains("-JoeBroShotsSkipMain") { return [] }
        return (option("-JoeBroShotsLooks") ?? "light,dark").split(separator: ",").map {
            let f = $0.split(separator: ":").map(String.init)
            return Look(mode: f[0], palette: f.count > 1 ? f[1] : nil)
        }
    }

    /// `-JoeBroShotsOpenTools`: tool rows start expanded (Bash output, Edit diffs).
    static var expandTools: Bool { ProcessInfo.processInfo.arguments.contains("-JoeBroShotsOpenTools") }

    /// Truly headless offscreen capture: never activates the app, never brings a window on screen.
    private static func shootActive(_ w: NSWindow, _ path: String) async {
        await wait(0.35)
        await shoot(w, path)
    }

    private static var started = false

    static func runHeadless(store: AppStore) async {
        guard !started, let dir else { return }
        started = true
        NSApp.setActivationPolicy(.prohibited)
        FileHandle.standardError.write(Data("DemoShots: runHeadless start dir=\(dir) windows=\(NSApp.windows.count)\n".utf8))
        await store.bootstrap()
        let host = NSHostingController(
            rootView: RootView()
                .environment(store)
                .environment(GlassSettings.shared)
                .font(.jbBody)
                .tint(JB.accent)
                .frame(width: 1360, height: 860)
        )
        let w = NSWindow(
            contentRect: NSRect(x: -5000, y: -5000, width: 1360, height: 860),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.contentViewController = host
        w.setContentSize(NSSize(width: 1360, height: 860))
        w.setFrameOrigin(NSPoint(x: -5000, y: -5000))
        w.orderBack(nil)
        // Hide any default WindowGroup window offscreen too
        for existing in NSApp.windows where existing !== w {
            existing.orderOut(nil)
        }
        await run(store: store, explicitWindow: w)
    }

    static func run(store: AppStore, explicitWindow: NSWindow? = nil) async {
        guard let dir else { return }
        FileHandle.standardError.write(Data("DemoShots: start dir=\(dir) windows=\(NSApp.windows.count)\n".utf8))
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var found: NSWindow? = explicitWindow
        for _ in 0..<20 where found == nil { await wait(0.3); found = mainWindow() }
        guard let window = found else { FileHandle.standardError.write(Data("DemoShots: no window (count=\(NSApp.windows.count))\n".utf8)); exit(1) }
        await wait(1.0)
        window.contentMinSize = NSSize(width: 100, height: 100)
        let screen = NSScreen.screens.first { $0.backingScaleFactor >= 2 } ?? NSScreen.main
        if explicitWindow != nil {
            window.setContentSize(NSSize(width: 1360, height: 860))
            window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
            await wait(0.5)
        }
        print("DemoShots: window \(window.frame.size) content \(window.contentView?.bounds.size ?? .zero)")
        let only = option("-JoeBroShotsOnly").map { Set($0.split(separator: ",").map(String.init)) }
        let ap = JBAppearance.shared
        let nav = AgentNav.shared
        let basePalette = ap.palette
        for look in looks {
            NSApp.appearance = NSAppearance(named: look.mode == "dark" ? .darkAqua : .aqua)
            ap.backdrop = .palette; ap.solidity = 1
            ap.palette = look.palette.flatMap({ JBPalette(rawValue: $0) }) ?? basePalette
            await wait(1.5)
            func snap(_ name: String, settle: Double = 2.2) async {
                if let only, !only.contains(name) { return }

                await wait(settle)
                FileHandle.standardError.write(Data("DemoShots active=\(NSApp.isActive) key=\(window.isKeyWindow) \(name) \(look.name)\n".utf8))
                await shootActive(window, "\(dir)/mac-\(name)-\(look.name).png")
            }
            await nav.refresh()
            // Personal Agent: the one thread shared with the phone.
            nav.close(); store.select(personalSessionID); await snap("personal-agent", settle: 3)
            // Live Voice overlay with Living ASCII orb.
            NotificationCenter.default.post(name: Notification.Name("jbDemoLiveVoice"), object: true)
            await snap("live-voice", settle: 1.5)
            NotificationCenter.default.post(name: Notification.Name("jbDemoLiveVoice"), object: false)
            await wait(0.5)
            // The running agent: prose between tool groups, queue, effort / permission / context / usage ring.
            nav.open("wx1"); await snap("agent-thread", settle: 3.5)
            // Done and unread (green tick), rate limited (red !).
            nav.open("bs1"); await snap("agent-done", settle: 3)
            nav.open("bs2"); await snap("agent-limited", settle: 3)
            // Terminal-style split: three agents side by side, the middle one focused.
            nav.close(); nav.open("wx1"); nav.split("bs1"); nav.split("bs2"); nav.focus = 1
            await snap("split", settle: 4)
            nav.close(); store.select(personalSessionID)
            await wait(0.4)
        }
        // Settings (offscreen window): `-JoeBroSettingsSection <case>` picks the tab.
        let sw = NSWindow(
            contentRect: NSRect(x: -5000, y: -5000, width: 860, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        sw.title = "Settings"
        sw.contentViewController = NSHostingController(
            rootView: SettingsView()
                .environment(store)
                .environment(GlassSettings.shared)
                .font(.jbBody)
                .tint(JB.accent)
                .frame(width: 860, height: 640)
        )
        sw.setContentSize(NSSize(width: 860, height: 640))
        sw.setFrameOrigin(NSPoint(x: -5000, y: -5000))
        sw.orderBack(nil)
        let sec = option("-JoeBroSettingsSection") ?? "general"
        for mode in ["dark"] {
            NSApp.appearance = NSAppearance(named: mode == "dark" ? .darkAqua : .aqua)
            await wait(0.8)
            await shootActive(sw, "\(dir)/mac-settings-\(sec)-\(mode).png")
        }
        ap.palette = basePalette
        print("DemoShots: done")
        exit(0)
    }
}
#endif
