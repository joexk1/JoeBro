import Darwin
import Foundation

/// This Mac's coding-agent CLIs: which are installed, plus the lookup/end of any app-owned PTY session.
/// Every agent JoeBro starts now runs through the backend's structured adapters, so nothing spawns here.
@MainActor
final class LocalPtyManager {
    static let shared = LocalPtyManager()

    final class Session: @unchecked Sendable {
        let ptyID: String
        let harness: String
        let hostSlug: String
        let resumeID: String
        let cwd: String
        let branch: String
        let pid: pid_t
        private let masterFD: Int32
        private let lock = NSLock()
        private var lines: [String] = []
        private var partial = ""
        private var _running = true
        private var _notifiedExit = false
        private var readSource: DispatchSourceRead?
        var agentID: String
        var onExit: (@Sendable (Session) -> Void)?

        var running: Bool {
            lock.lock(); defer { lock.unlock() }
            return _running
        }

        init(ptyID: String, harness: String, hostSlug: String, resumeID: String, cwd: String, branch: String, pid: pid_t, masterFD: Int32, agentID: String) {
            self.ptyID = ptyID
            self.harness = harness
            self.hostSlug = hostSlug
            self.resumeID = resumeID
            self.cwd = cwd
            self.branch = branch
            self.pid = pid
            self.masterFD = masterFD
            self.agentID = agentID

            let fl = fcntl(masterFD, F_GETFL)
            if fl >= 0 { _ = fcntl(masterFD, F_SETFL, fl | O_NONBLOCK) }

            let src = DispatchSource.makeReadSource(fileDescriptor: masterFD, queue: DispatchQueue.global(qos: .utility))
            src.setEventHandler { [weak self] in
                self?.drainReadable()
            }
            src.setCancelHandler { [weak self] in
                guard let self else { return }
                Darwin.close(self.masterFD)
                self.markExited()
            }
            self.readSource = src
            src.resume()
        }

        func markExited() {
            let cb: (@Sendable (Session) -> Void)?
            lock.lock()
            _running = false
            if !_notifiedExit {
                _notifiedExit = true
                cb = onExit
            } else {
                cb = nil
            }
            lock.unlock()
            cb?(self)
        }

        private func drainReadable() {
            var buf = [UInt8](repeating: 0, count: 16384)
            while true {
                let n = Darwin.read(masterFD, &buf, buf.count)
                if n > 0 {
                    let chunk = String(decoding: buf[0..<n], as: UTF8.self)
                    appendOutput(chunk)
                } else if n == 0 {
                    readSource?.cancel()
                    return
                } else {
                    if errno == EAGAIN || errno == EWOULDBLOCK { return }
                    readSource?.cancel()
                    return
                }
            }
        }

        private func appendOutput(_ text: String) {
            let clean = Self.stripANSI(text)
            guard !clean.isEmpty else { return }
            lock.lock()
            let combined = partial + clean
            let parts = combined.components(separatedBy: "\n")
            if parts.count > 1 {
                for p in parts.dropLast() {
                    lines.append(Self.applyCR(p))
                }
                if lines.count > 2000 {
                    lines.removeFirst(lines.count - 2000)
                }
            }
            partial = parts.last ?? ""
            lock.unlock()
        }

        func screenText(maxLines: Int = 80) -> String {
            lock.lock()
            var out = lines
            if !partial.isEmpty { out.append(Self.applyCR(partial)) }
            lock.unlock()
            return out.suffix(max(10, maxLines)).joined(separator: "\n")
        }

        func writeBytes(_ data: Data) {
            guard running else { return }
            data.withUnsafeBytes { raw in
                guard let ptr = raw.baseAddress else { return }
                var offset = 0
                while offset < data.count {
                    let n = Darwin.write(masterFD, ptr.advanced(by: offset), data.count - offset)
                    if n > 0 { offset += n }
                    else if errno == EAGAIN || errno == EWOULDBLOCK { usleep(10_000) }
                    else { break }
                }
            }
        }

        func writeText(_ text: String, pressEnter: Bool = true) {
            if text.contains("\n") {
                var d = Data([0x1b, 0x5b, 0x32, 0x30, 0x30, 0x7e]) // bracketed paste start
                d.append(Data(text.utf8))
                d.append(Data([0x1b, 0x5b, 0x32, 0x30, 0x31, 0x7e]))
                writeBytes(d)
            } else {
                writeBytes(Data(text.utf8))
            }
            if pressEnter {
                usleep(50_000)
                writeBytes(Data([0x0d]))
            }
        }

        func sendKey(_ key: String) {
            let map: [String: [UInt8]] = [
                "escape": [0x1b], "enter": [0x0d], "ctrl+c": [0x03], "ctrl+d": [0x04],
                "y": [0x79], "n": [0x6e], "tab": [0x09], "shift+tab": [0x1b, 0x5b, 0x5a],
                "up": [0x1b, 0x5b, 0x41], "down": [0x1b, 0x5b, 0x42],
                "right": [0x1b, 0x5b, 0x43], "left": [0x1b, 0x5b, 0x44],
                "1": [0x31], "2": [0x32], "3": [0x33],
            ]
            if let bytes = map[key.lowercased()] { writeBytes(Data(bytes)) }
        }

        func interrupt() { sendKey("escape") }

        func close() {
            if pid > 0 {
                kill(-pid, SIGTERM)
                let p = pid
                DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) {
                    if kill(p, 0) == 0 { kill(-p, SIGKILL) }
                }
            }
            readSource?.cancel()
        }

        private static let ansiRegex = try? NSRegularExpression(
            pattern: "\\x1b\\][^\\x07\\x1b]*(?:\\x07|\\x1b\\\\)|\\x1b\\[[0-?]*[ -/]*[@-~]|\\x1b[@-Z\\\\-_]"
        )
        private static func stripANSI(_ s: String) -> String {
            guard let rx = ansiRegex else { return s }
            return rx.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
        }
        private static func applyCR(_ line: String) -> String {
            guard line.contains("\r") else { return line }
            return line.split(separator: "\r", omittingEmptySubsequences: true).last.map(String.init) ?? ""
        }
    }

    private var sessions: [String: Session] = [:]     // ptyID -> Session
    private var byAgentID: [String: String] = [:]     // agentID -> ptyID

    func session(for agentID: String) -> Session? {
        if let pid = byAgentID[agentID], let s = sessions[pid] { return s }
        for s in sessions.values {
            if s.agentID == agentID || agentID.hasSuffix(":" + s.ptyID) { return s }
            if !s.resumeID.isEmpty && agentID.hasSuffix(":" + s.resumeID) { return s }
        }
        return nil
    }

    func linkAgentID(ptyID: String, agentID: String) {
        guard let s = sessions[ptyID], !agentID.isEmpty else { return }
        s.agentID = agentID
        byAgentID[agentID] = ptyID
    }

    func probeInstalledHarnesses() -> [(id: String, name: String, installed: Bool)] {
        let defs: [(String, String, String)] = [
            ("claude", "Claude Code", "claude"),
            ("codex", "Codex", "codex"),
            ("opencode", "OpenCode", "opencode"),
            ("agy", "Antigravity", "agy"),
        ]
        return defs.map { ($0.0, $0.1, resolveBinary($0.2) != nil) }
    }

    func end(agentID: String) -> Bool {
        guard let s = session(for: agentID) else { return false }
        s.close()
        sessions.removeValue(forKey: s.ptyID)
        byAgentID = byAgentID.filter { $0.value != s.ptyID }
        return true
    }

    private func augmentedPath() -> String {
        let home = NSHomeDirectory()
        let extras = [
            "\(home)/.local/bin", "\(home)/.npm-global/bin", "\(home)/.opencode/bin",
            "\(home)/.claude/local", "\(home)/.cargo/bin", "\(home)/bin",
            "/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "/usr/bin", "/bin",
        ]
        var parts = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for p in extras where !parts.contains(p) && FileManager.default.fileExists(atPath: p) {
            parts.append(p)
        }
        return parts.joined(separator: ":")
    }

    private func resolveBinary(_ name: String) -> String? {
        for dir in augmentedPath().split(separator: ":").map(String.init) {
            let full = (dir as NSString).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: full) { return full }
        }
        return nil
    }

}
