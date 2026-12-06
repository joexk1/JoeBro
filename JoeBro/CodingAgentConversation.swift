import AppKit
import Darwin
import SwiftUI

/// Which coding agent is open in the chat area, plus the live list the sidebar shows.
/// Coding agents live alongside chats: pick one in the sidebar (or the Agents tab)
/// and its conversation takes the chat area, looking exactly like a JoeBro chat.
@MainActor @Observable
final class AgentNav {
    static let shared = AgentNav()
    var openID: String?
    var runs: [AgentRun] = []          // coding agents worth showing (live or recent)
    private var polling = false
    private var lastReconcile = Date.distantPast
    private var termObserver: NSObjectProtocol?

    private static let terminalBundles: Set<String> = [
        "net.kovidgoyal.kitty", "com.apple.Terminal", "com.googlecode.iterm2",
        "com.github.wez.wezterm", "org.alacritty", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
    ]

    func open(_ id: String) { openID = id }
    func close() { openID = nil }

    func startPolling() {
        guard !polling else { return }
        polling = true
        if termObserver == nil {
            termObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let bid = app?.bundleIdentifier ?? ""
                let name = (app?.localizedName ?? "").lowercased()
                if Self.terminalBundles.contains(bid) || name == "kitty" {
                    Task { @MainActor [weak self] in
                        // Give child processes a brief moment to die on SIGHUP, then reconcile immediately.
                        try? await Task.sleep(for: .milliseconds(600))
                        await self?.reconcileAndRefresh()
                    }
                }
            }
        }
        Task {
            while polling {
                let active = NSApp.isActive
                if active && !runs.isEmpty && Date().timeIntervalSince(lastReconcile) >= 20 {
                    await reconcileAndRefresh()
                } else {
                    await refresh()
                }
                let live = runs.contains { $0.live }
                let delay: Double = active ? (live ? 5 : 12) : (live ? 15 : 45)
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    func reconcileAndRefresh() async {
        lastReconcile = Date()
        _ = try? await APIClient.shared.sendJSON("api/coding-agents/reconcile", body: [:])
        await refresh()
    }

    private func isThisMacHost(_ host: String) -> Bool {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if h.isEmpty || h == "mac" || h == "this-mac" || h == "local" { return true }
        if Flavor.isPersonal && !Flavor.deviceName.isEmpty && h == Flavor.deviceName.lowercased() { return true }
        return false
    }

    private func isLocalProcessDead(_ pid: Int) -> Bool {
        guard pid > 1 else { return false }
        return kill(pid_t(pid), 0) != 0 && errno == ESRCH
    }

    func refresh() async {
        guard let env = try? await APIClient.shared.agents(kind: "coding") else { return }
        // Exactly the backend's rule, so the sidebar, the iPhone's Chats and both Agents pages agree:
        // top-level coding agents still open in their terminal (subagents live inside their parent).
        let openRuns = env.agents.filter { $0.kind == "coding" && $0.parentID.isEmpty && ($0.open || $0.live || $0.status == "waiting") }
        var alive: [AgentRun] = []
        var dead: [AgentRun] = []
        for r in openRuns {
            if isThisMacHost(r.host) && isLocalProcessDead(r.pid) {
                dead.append(r)
            } else {
                alive.append(r)
            }
        }
        if !dead.isEmpty {
            for r in dead {
                let sid = r.id.split(separator: ":", maxSplits: 3).last.map(String.init) ?? r.id
                Task {
                    _ = try? await APIClient.shared.sendJSON("api/coding-agents/event", body: [
                        "source": r.harness.isEmpty ? "claude" : r.harness,
                        "host": r.host.isEmpty ? "mac" : r.host,
                        "session_id": sid,
                        "event": "end",
                    ])
                }
            }
        }
        if alive != runs { runs = alive }
    }
}

/// The chat-area view of one coding agent.
struct CodingAgentConversation: View {
    let agentID: String
    @Binding var sidebarVisible: Bool
    @State private var run: AgentRun?
    @State private var stopping = false
    @State private var ending = false
    @State private var showScreen = false
    @State private var showHandoff = false
    @State private var actionError: String?
    @State private var loadMisses = 0

    var body: some View {
        VStack(spacing: 12) {
            header
            if let actionError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.jb(11))
                    Text(actionError).font(.jb(12)).lineLimit(2)
                    Spacer()
                    Button { self.actionError = nil } label: { Image(systemName: "xmark").font(.jb(10)) }
                        .buttonStyle(.plain)
                }
                .foregroundStyle(JB.danger)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .jbSurface(.raised, radius: JB.rControl)
            }
            if let run {
                AgentChatThread(run: run, externalShowScreen: $showScreen) { await load() }
                    .id(run.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if loadMisses >= 2 {
                Spacer()
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.circle").font(.jb(22)).foregroundStyle(JB.ink3)
                    Text("Session unavailable").font(.jb(14, .semibold)).foregroundStyle(JB.ink)
                    Text("This coding agent session may have ended or moved.")
                        .font(.jb(12)).foregroundStyle(JB.ink2)
                    HStack(spacing: 8) {
                        Button("Retry") { loadMisses = 0; Task { await load() } }.buttonStyle(.jbSecondary)
                        Button("Close") { AgentNav.shared.close() }.buttonStyle(.jbGhost)
                    }
                }
                Spacer()
            } else {
                Spacer()
                JBSpinner()
                Spacer()
            }
        }
        .task(id: agentID) {
            run = nil
            actionError = nil
            loadMisses = 0
            while !Task.isCancelled {
                await load()
                let active = NSApp.isActive
                let live = run?.live == true
                try? await Task.sleep(for: .seconds(active ? (live ? 2.5 : 10) : (live ? 8 : 30)))
            }
        }
    }

    private func load() async {
        let target = run?.id ?? agentID
        if let r = try? await APIClient.shared.agentDetail(id: target) {
            loadMisses = 0
            run = r
            if r.id != agentID { AgentNav.shared.open(r.id) }
            return
        }
        // If an adopted pid* or pty* placeholder was replaced (or host slug differed), follow it cleanly.
        await AgentNav.shared.refresh()
        let parts = target.split(separator: ":", maxSplits: 3)
        let wantHost = run?.host.isEmpty == false ? run!.host : (parts.first == "code" && parts.count >= 2 ? String(parts[1]) : "")
        let wantHarness = run?.harness.isEmpty == false ? run!.harness : (parts.first == "code" && parts.count >= 3 ? String(parts[2]) : "")
        let wantSID = parts.first == "code" && parts.count >= 4 ? String(parts[3]) : ""

        // Match by exact session_id suffix first (even if host slug normalized differently, e.g. macbook -> mac).
        if !wantSID.isEmpty,
           let bySID = AgentNav.shared.runs.first(where: { $0.id.hasSuffix(":" + wantSID) }) {
            loadMisses = 0
            AgentNav.shared.open(bySID.id)
            run = (try? await APIClient.shared.agentDetail(id: bySID.id)) ?? bySID
            return
        }

        let candidates = AgentNav.shared.runs.filter { r in
            r.id != target && (wantHarness.isEmpty || r.harness == wantHarness) && (wantHost.isEmpty || r.host.isEmpty || r.host == wantHost)
        }
        let replacement: AgentRun?
        if let cwd = run?.cwd, !cwd.isEmpty {
            let sameDir = candidates.filter { $0.cwd == cwd }
            replacement = sameDir.count == 1 ? sameDir[0] : nil
        } else if let title = run?.title, !title.isEmpty {
            let sameTitle = candidates.filter { $0.title == title }
            replacement = sameTitle.count == 1 ? sameTitle[0] : nil
        } else {
            replacement = nil
        }
        if let replacement {
            loadMisses = 0
            AgentNav.shared.open(replacement.id)
            run = (try? await APIClient.shared.agentDetail(id: replacement.id)) ?? replacement
            return
        }

        // If this session is running in our local PTY right now, render it directly instead of spinning forever.
        if let local = LocalPtyManager.shared.session(for: target), local.running {
            loadMisses = 0
            let folderName = (local.cwd as NSString).lastPathComponent
            let label = ["claude": "Claude Code", "codex": "Codex", "opencode": "OpenCode", "agy": "Antigravity"][local.harness] ?? local.harness
            run = AgentRun(
                id: local.agentID,
                kind: "coding",
                title: "\(label) · \(folderName.isEmpty ? label : folderName)",
                status: "done",
                live: false,
                open: true,
                source: local.harness,
                host: local.hostSlug,
                cwd: local.cwd,
                pid: Int(local.pid),
                progress: "Running in local terminal"
            )
            return
        }

        loadMisses += 1
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button { sidebarVisible.toggle() } label: { Image(systemName: "sidebar.left") }
                .buttonStyle(JBIconButtonStyle(size: 26))
                .help("Toggle sidebar")
            JBIcon(.coding, size: 13).foregroundStyle(JB.ink2)
            Text(run?.title.isEmpty == false ? run!.title : "Coding agent")
                .font(.jb(14, .semibold)).foregroundStyle(JB.ink).lineLimit(1)
            if let run { statusChip(run) }
            Spacer()
            if let run, run.status != "ended" {
                Button { showScreen.toggle() } label: {
                    Image(systemName: showScreen ? "terminal.fill" : "terminal")
                }
                .buttonStyle(JBIconButtonStyle(size: 26, active: showScreen))
                .help(showScreen ? "Hide terminal screen" : "Show live terminal screen")
                if run.live {
                    Button(stopping ? "Stopping…" : "Stop") {
                        stopping = true; actionError = nil
                        Task {
                            defer { stopping = false }
                            if let local = LocalPtyManager.shared.session(for: run.id) {
                                local.interrupt()
                                await load()
                                return
                            }
                            do {
                                _ = try await APIClient.shared.cancelAgent(id: run.id)
                                await load()
                            } catch {
                                actionError = error.localizedDescription
                            }
                        }
                    }
                    .buttonStyle(.jbSecondary)
                    .disabled(stopping || ending)
                    .help("Interrupt the current turn (Esc)")
                }
                Button { showHandoff = true } label: {
                    Image(systemName: "arrow.triangle.swap")
                }
                .buttonStyle(JBIconButtonStyle(size: 26))
                .help("Hand off context to another agent or fresh session")
                Button(ending ? "Ending…" : "End") {
                    ending = true; actionError = nil
                    Task {
                        defer { ending = false }
                        _ = LocalPtyManager.shared.end(agentID: run.id)
                        do {
                            _ = try await APIClient.shared.codingEnd(id: run.id)
                            await AgentNav.shared.refresh()
                            AgentNav.shared.close()
                        } catch {
                            // Even if older remote backend lacks /end, send end event so it closes cleanly.
                            _ = try? await APIClient.shared.sendJSON("api/coding-agents/event", body: [
                                "source": run.harness.isEmpty ? "claude" : run.harness,
                                "host": run.host.isEmpty ? "mac" : run.host,
                                "session_id": run.id.split(separator: ":", maxSplits: 3).last.map(String.init) ?? run.id,
                                "event": "end",
                            ])
                            await AgentNav.shared.refresh()
                            AgentNav.shared.close()
                        }
                    }
                }
                .buttonStyle(.jbGhost)
                .disabled(ending || stopping)
                .help("Terminate the terminal session and close it")
            }
        }
        .padding(.horizontal, 12).frame(height: 46)
        .jbSurface(.chrome, radius: JB.rPanel)
        .sheet(isPresented: $showHandoff) {
            NewCodingAgentSheet(initialRepo: run?.cwd ?? "", initialPrompt: handoffPrompt) { startedID in
                if let startedID { AgentNav.shared.open(startedID) }
            }
        }
    }

    private var handoffPrompt: String {
        guard let run else { return "" }
        let lastReply = (run.messages ?? []).last(where: { $0.role == "assistant" })?.content ?? ""
        let snippet = lastReply.isEmpty ? "" : "\n\nLast context from \(run.title):\n\(String(lastReply.prefix(1200)))"
        return "Continuing work from \(run.title) in \(run.cwd).\(snippet)\n\nNext steps: "
    }

    private func statusChip(_ r: AgentRun) -> some View {
        let waiting = r.status == "waiting"
        let color = waiting || r.status == "limited" ? JB.warn : r.live ? JB.live : JB.ink3
        return HStack(spacing: 5) {
            JBStatusDot(color: color, live: r.live, size: 6)
            Text(waiting ? "Needs you" : r.live ? "Working" : r.status == "limited" ? "Hit usage limit" : r.status.capitalized)
                .font(.jb(12, .medium)).foregroundStyle(color)
        }
    }
}

/// Sidebar section: coding agents as conversations.
struct SidebarCodingAgents: View {
    @Environment(AppStore.self) private var store
    @State private var nav = AgentNav.shared

    var body: some View {
        if !nav.runs.isEmpty {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(nav.runs) { r in
                    let sel = store.activeTab == .chat && nav.openID == r.id
                    Button {
                        nav.open(r.id)
                        store.activeTab = .chat
                    } label: {
                        HStack(spacing: 9) {
                            JBStatusDot(color: r.status == "waiting" ? JB.warn : r.live ? JB.live : JB.ink3,
                                        live: r.live, size: 6)
                                .frame(width: 14)
                            Text(r.title.isEmpty ? "Coding agent" : r.title)
                                .font(.jb(13)).foregroundStyle(JB.ink).lineLimit(1)
                            Spacer(minLength: 4)
                            if r.status == "waiting" {
                                Text("Needs you").font(.jb(11, .medium)).foregroundStyle(JB.warn)
                            }
                        }
                        .padding(.horizontal, 10).frame(height: 30)
                        .jbHoverRow(selected: sel)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}
