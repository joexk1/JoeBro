import SwiftUI
import Foundation

final class LocalBackend {
    static let shared = LocalBackend()
    private var process: Process?
    private var terminateObserver: NSObjectProtocol?
    private let port = 8765
    private let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("joebro-backend-launch.log")

    var url: URL { URL(string: "http://127.0.0.1:\(port)")! }

    func start() {
        #if PERSONAL
        // The personal build is a client of one fixed remote backend: it never spawns its own.
        PersonalSetup.configureRemoteBackend()
        #else
        startBundled()
        #endif
    }

    private func startBundled() {
        UserDefaults.standard.set(url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")), forKey: "serverURL")
        guard process?.isRunning != true else { return }
        guard let script = backendScriptURL() else {
            log("JoeBro backend script not found")
            return
        }

        guard let python = pythonURL() else {
            log("No usable python3 interpreter found")
            return
        }
        let p = Process()
        p.executableURL = python
        p.arguments = [
            script.path, "--host", "127.0.0.1", "--port", String(port),
            "--parent-pid", String(ProcessInfo.processInfo.processIdentifier),
        ]
        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        p.environment = env
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let logFH = try? FileHandle(forWritingTo: logURL)
        p.standardOutput = logFH
        p.standardError = logFH
        do {
            try p.run()
            try? logFH?.close()
            process = p
            log("Started backend pid \(p.processIdentifier) with \(python.path) from \(script.path)")
        } catch {
            try? logFH?.close()
            log("Could not start JoeBro backend: \(error.localizedDescription)")
        }
        if terminateObserver == nil {
            terminateObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification, object: nil, queue: .main
            ) { _ in
                LocalBackend.shared.stop()
            }
        }
    }

    func stop() {
        guard let proc = process else { return }
        process = nil
        var req = URLRequest(url: url.appendingPathComponent("api/shutdown"))
        req.httpMethod = "POST"
        req.timeoutInterval = 1.0
        BackendToken.authorize(&req)
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { _, _, _ in sem.signal() }.resume()
        _ = sem.wait(timeout: .now() + 0.8)
        if proc.isRunning {
            proc.terminate()
            let pid = proc.processIdentifier
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) {
                if proc.isRunning { kill(pid, SIGKILL) }
            }
        }
    }

    private func backendScriptURL() -> URL? {
        let fm = FileManager.default
        var candidates: [URL?] = [
            Bundle.main.url(forResource: "joebro_backend", withExtension: "py"),
            Bundle.main.resourceURL?.appendingPathComponent("Backend/joebro_backend.py"),
        ]
        #if DEBUG
        // Running from Xcode: the source tree's copy. (Debug only: #filePath bakes the build path into the binary.)
        candidates.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Backend/joebro_backend.py"))
        #endif
        return candidates.compactMap { $0 }.first { fm.fileExists(atPath: $0.path) }
    }

    private func pythonURL() -> URL? {
        let fm = FileManager.default
        let candidates = [
            "/Library/Developer/CommandLineTools/usr/bin/python3",
            "/Applications/Xcode.app/Contents/Developer/usr/bin/python3",
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3",
        ]
        return candidates.first { fm.isExecutableFile(atPath: $0) }.map(URL.init(fileURLWithPath:))
    }

    private func log(_ message: String) {
        let line = "[\(Date())] \(message)\n"
        if let data = line.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: logURL.path),
               let fh = try? FileHandle(forWritingTo: logURL) {
                _ = try? fh.seekToEnd()
                try? fh.write(contentsOf: data)
                try? fh.close()
            } else {
                try? data.write(to: logURL)
            }
        }
    }
}

@main
struct JoeBroApp: App {
    @State private var store = AppStore()

    init() {
        JBFonts.register()
        if !DemoMode.active { LocalBackend.shared.start() }
        _ = UpdaterManager.shared   // start Sparkle's scheduled update checks
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(store)
                .environment(GlassSettings.shared)
                .font(.jbBody)
                .tint(JB.accent)
                .task { await store.bootstrap() }
                #if DEBUG
                .task { await DemoShots.run(store: store) }
                #endif
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .newItem) {
                Button("New Chat") { store.newChat() }
                    .keyboardShortcut("n", modifiers: .command)
            }
            CommandMenu("Go") {
                Button("Command Palette") {
                    NotificationCenter.default.post(name: .jbOpenPalette, object: nil)
                }
                .keyboardShortcut("k", modifiers: .command)
                Button("Toggle Sidebar") {
                    NotificationCenter.default.post(name: .jbToggleSidebar, object: nil)
                }
                .keyboardShortcut("\\", modifiers: .command)
                Divider()
                ForEach(Array(JBPanelOrder.jumpTabs.enumerated()), id: \.element) { idx, tab in
                    Button(tab.title) { store.activeTab = tab }
                        .keyboardShortcut(KeyEquivalent(Character("\(idx + 1)")), modifiers: .command)
                }
            }
        }

        Settings {
            SettingsView()
                .environment(store)
                .environment(GlassSettings.shared)
                .font(.jbBody)
                .tint(JB.accent)
        }

        // Pop-out editor — same surface, own window. Shares the store, so
        // tabs/autosave/AI co-editing all behave identically.
        Window("JoeBro Editor", id: "editor") {
            ZStack {
                WallpaperBackground()
                EditorPane()
                    .padding(12)
                    .padding(.top, 26)   // traffic lights
            }
            .ignoresSafeArea()
            .frame(minWidth: 520, minHeight: 480)
            .environment(store)
            .environment(GlassSettings.shared)
            .font(.jbBody)
            .tint(JB.accent)
            .onAppear { store.editorDetached = true }
            .onDisappear { store.editorDetached = false }
        }
        .windowStyle(.hiddenTitleBar)
    }
}

/// Locks the window to the screen's aspect ratio + a sane minimum size,
/// so every layout scales proportionally instead of spilling.
struct WindowConfigurator: NSViewRepresentable {
    /// The narrowest the content may get. Raised here so that, at the locked
    /// aspect ratio, the window is never shorter than the layout needs.
    @Binding var minWidth: CGFloat

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async {
            guard let window = v.window, let screen = window.screen ?? NSScreen.main else { return }
            let s = screen.visibleFrame.size
            window.aspectRatio = s
            window.minSize = NSSize(width: s.width * 0.55, height: s.height * 0.55)
            // SwiftUI enforces the content's minimum width, but with the aspect
            // ratio locked the height just follows the width: at 880 wide on a
            // 16:9 screen the window is ~480 tall, shorter than the 560 the
            // layout needs, and the content clips. Widen the minimum until the
            // matching height fits.
            let chrome = window.frame.height - window.contentLayoutRect.height
            let widthForHeight = ((RootView.minContent.height + chrome) * s.width / s.height).rounded(.up)
            minWidth = max(RootView.minContent.width, widthForHeight)
        }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct RootView: View {
    /// The dot-sphere intro plays once per launch (not in demo/screenshot runs unless asked).
    @State private var intro = !DemoMode.active || ProcessInfo.processInfo.arguments.contains("-JoeBroIntro")
    /// Smallest size the main layout fits in without clipping.
    static let minContent = CGSize(width: 880, height: 560)
    @State private var minWidth = RootView.minContent.width

    var body: some View {
        ZStack {
            WindowConfigurator(minWidth: $minWidth).frame(width: 0, height: 0)
            WallpaperBackground()
            MainSplitView()
            if intro { JBIntro { withAnimation(.easeOut(duration: 0.2)) { intro = false } }.transition(.opacity) }
        }
        .ignoresSafeArea()
        .frame(minWidth: minWidth, minHeight: RootView.minContent.height)
        .preferredColorScheme(nil)
    }
}
