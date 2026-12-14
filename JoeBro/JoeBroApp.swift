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
        // Prod: harnesses run on this Mac, beside the backend. Never an SSH host map, never the
        // personal Claude account switch, whatever the launching environment carries.
        env["JOEBRO_SSH_HOSTS"] = "{}"
        env.removeValue(forKey: "JOEBRO_CLAUDE_PROFILE_HOSTS")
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
        if !DemoMode.active {
            LocalBackend.shared.start()
            _ = UpdaterManager.shared   // start Sparkle's scheduled update checks
        }
        #if DEBUG
        if DemoShots.dir != nil {
            NSApplication.shared.setActivationPolicy(.prohibited)
            let s = store
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(0.8))
                await DemoShots.runHeadless(store: s)
            }
        }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(store)
                .environment(GlassSettings.shared)
                .font(.jbBody)
                .tint(JB.accent)
                .task { await store.bootstrap() }
        }
        .windowStyle(.hiddenTitleBar)
        // One main window: every launch (update, restart, login) opens it. Restoring "no windows open"
        // left JoeBro running with nothing on screen.
        .defaultLaunchBehavior(.presented)
        .restorationBehavior(.disabled)
        .commands {
            CommandGroup(after: .newItem) {
                Button("New Agent") {
                    NotificationCenter.default.post(name: .jbNewCodingAgent, object: nil)
                }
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
                // Terminal-style split: up to 4 agents side by side. ⌘-click an agent in the sidebar also splits.
                Button("Split Pane") { AgentNav.shared.splitNext(); store.activeTab = .chat }
                    .keyboardShortcut("d", modifiers: .command)
                    .disabled(AgentNav.shared.panes.isEmpty || AgentNav.shared.panes.count >= AgentNav.maxPanes)
                Button("Close Pane") { if let id = AgentNav.shared.openID { AgentNav.shared.closePane(id) } }
                    .keyboardShortcut("w", modifiers: [.command, .shift])
                    .disabled(AgentNav.shared.panes.isEmpty)   // never disabled with a pane open: ⇧⌘W would fall through to closing the window
                Button("Next Pane") { let n = AgentNav.shared; if !n.panes.isEmpty { n.focus = (n.focus + 1) % n.panes.count } }
                    .keyboardShortcut("]", modifiers: .command)
                Button("Previous Pane") { let n = AgentNav.shared; if !n.panes.isEmpty { n.focus = (n.focus + n.panes.count - 1) % n.panes.count } }
                    .keyboardShortcut("[", modifiers: .command)
                Divider()
                let visible = AgentNav.shared.shortcutRuns(search: store.sessionSearch)
                ForEach(0..<10) { index in
                    let number = (index + 1) % 10
                    Button(visible.indices.contains(index) ? visible[index].title : "Agent \(index + 1)") {
                        let current = AgentNav.shared.shortcutRuns(search: store.sessionSearch)
                        guard current.indices.contains(index) else { return }
                        AgentNav.shared.open(current[index].id)
                        store.activeTab = .chat
                    }
                    .keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: .command)
                    .disabled(!visible.indices.contains(index))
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
    }
}

struct RootView: View {
    // ponytail: no aspect lock, tiny floor — any shape and size.
    static let minContent = CGSize(width: 360, height: 320)
    #if !PERSONAL
    @AppStorage("jb.evolvedNoticeSeen") private var evolvedNoticeSeen = false
    @State private var showEvolved = false
    #endif

    var body: some View {
        ZStack {
            WallpaperBackground()
            MainSplitView()
        }
        .ignoresSafeArea()
        .frame(minWidth: RootView.minContent.width, minHeight: RootView.minContent.height)
        .preferredColorScheme(nil)
        #if !PERSONAL
        .onAppear {
            if !evolvedNoticeSeen && !DemoMode.active {
                showEvolved = true
            }
        }
        .sheet(isPresented: $showEvolved, onDismiss: { evolvedNoticeSeen = true }) {
            JoeBroEvolvedSheet {
                evolvedNoticeSeen = true
                showEvolved = false
            }
        }
        #endif
    }
}

#if !PERSONAL
private struct JoeBroEvolvedSheet: View {
    let onContinue: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("LOCAL-FIRST · UNIFIED BACKEND")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
            Text("JoeBro has evolved")
                .font(.system(size: 24, weight: .semibold))
            Text("JoeBro is local-first, and all the useful features — your personal agent, live voice, shared memory, tools, and coding-agent orchestration — have moved into one unified local backend to make the app faster, leaner, and better across Mac and iPhone.")
                .font(.system(size: 13.5))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Text("Still want the previous workspace layout or the Rust desktop app? Legacy JoeBro stays available in the JoeBro-Legacy repo with the final workspace releases for macOS, iOS, and Rust.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                if let url = URL(string: "https://github.com/joexk1/JoeBro-Legacy") {
                    Link("Legacy JoeBro ↗", destination: url)
                        .font(.system(size: 12.5, weight: .medium))
                }
                Spacer()
                Button("Continue", action: onContinue)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .padding(.top, 6)
        }
        .padding(24)
        .frame(width: 460)
    }
}
#endif

extension Notification.Name {
    static let jbNewCodingAgent = Notification.Name("jbNewCodingAgent")
}
