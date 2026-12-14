import AppKit
import Darwin
import SwiftUI

/// Which coding agent is open in the chat area, plus the live list the sidebar shows.
/// Uses real-time Server-Sent Events (/api/events/stream) for instant (<20ms) updates,
/// with lightweight fallback polling and automatic local-terminal / Kitty cleanup.
@MainActor @Observable
final class AgentNav {
    static let shared = AgentNav()
    /// Agents on screen, terminal-style: 1 to 4 panes. `openID` is the focused one, so single-agent code is unchanged.
    var panes: [String] = []
    var focus = 0
    var openID: String? {
        get { panes.indices.contains(focus) ? panes[focus] : nil }
        set {
            guard let id = newValue else { panes = []; focus = 0; return }
            if let i = panes.firstIndex(of: id) { focus = i }
            else if panes.isEmpty { panes = [id]; focus = 0 }
            else { panes[focus] = id }
        }
    }
    static let maxPanes = 4
    var runs: [AgentRun] = []          // coding agents worth showing (pinned, live, or recent)
    var subagents: [AgentRun] = []     // every agent's subagents (parentID = the agent), for the subagents panel
    var drafts: [String: String] = [:]       // half-typed message per thread, kept across switching away
    var fullHistory: Set<String> = []        // threads whose earlier messages you asked to see (else the recent 200)
    var clearedSubagents: Set<String> = []   // cleared here; kept out even if a refresh lands before the backend hides them
    var streamingText: [String: String] = [:]   // live token deltas by agentID
    @ObservationIgnored private var finishedStreamSegments: Set<String> = []
    private(set) var hasCurrentActivity = false
    @ObservationIgnored private var lastRefresh = Date.distantPast
    private var polling = false
    private var refreshGeneration = 0
    private var listRefreshPending = false
    private var listRefreshTask: Task<Void, Never>?
    private var sseTask: Task<Void, Never>?
    private var lastReconcile = Date.distantPast
    private var termObserver: NSObjectProtocol?
    private var activationObserver: NSObjectProtocol?

    private static let terminalBundles: Set<String> = [
        "net.kovidgoyal.kitty", "com.apple.Terminal", "com.googlecode.iterm2",
        "com.github.wez.wezterm", "org.alacritty", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
    ]

    func open(_ id: String) {
        openID = id
        markRead(id)
    }
    func close() { openID = nil }

    /// Show `id` in a new pane beside the others (focused). Already on screen: just focus it.
    func split(_ id: String) {
        if let i = panes.firstIndex(of: id) { focus = i; return }
        guard panes.count < Self.maxPanes else { openID = id; return }
        panes.append(id); focus = panes.count - 1
        markRead(id)
    }
    /// Split in the most recent agent not already on screen (⌘D).
    func splitNext() {
        if let next = runs.first(where: { !panes.contains($0.id) }) { split(next.id) }
    }
    func closePane(_ id: String) {
        guard let i = panes.firstIndex(of: id) else { return }
        panes.remove(at: i)
        focus = min(focus, max(panes.count - 1, 0))
    }

    func markRead(_ id: String) {
        if let idx = runs.firstIndex(where: { $0.id == id }) {
            runs[idx].unread = false
            runs[idx].sidebarKept = true
        }
        Task {
            _ = try? await APIClient.shared.sendJSON("api/coding-agents/\(id)/read", body: [:])
        }
    }

    var pinnedCount: Int { runs.lazy.filter(\.pinned).count }

    enum Scope: String, CaseIterable {
        case all = "All", working = "Working", waiting = "Needs you", unread = "Unread"
        var symbol: String {
            switch self {
            case .all: "square.grid.2x2"
            case .working: "waveform"
            case .waiting: "hand.raised.fill"
            case .unread: "circle.fill"
            }
        }
        func matches(_ run: AgentRun) -> Bool {
            let needsInput = run.status == "waiting" || run.status == "needs_approval"
            switch self {
            case .all: return true
            case .working: return run.live && !needsInput
            case .waiting: return needsInput
            case .unread: return run.unread == true
            }
        }
    }
    var scope = Scope.all
    var offline = false
    func visibleRuns(search: String) -> [AgentRun] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return runs.filter { run in
            guard scope.matches(run) else { return false }
            if q.isEmpty { return true }
            return [run.title, run.taskTitle, run.folder, run.cwd, run.harness, run.progress].contains { $0.localizedCaseInsensitiveContains(q) }
        }
    }

    func shortcutRuns(search: String) -> [AgentRun] {
        let matches = visibleRuns(search: search)
        let defaults = UserDefaults.standard
        let pins = (defaults.string(forKey: "sidebarPinnedProjects") ?? "").split(separator: "\n").map(String.init)
        let folded = Set((defaults.string(forKey: "sidebarCollapsedProjects") ?? "").split(separator: "\n").map(String.init))
        let reveal = scope != .all || !search.isEmpty
        let groups = SidebarCodingAgents.projectsFor(matches, pinnedProjects: pins)
        return matches.filter(\.pinned) + groups.filter { reveal || !folded.contains($0.name) }.flatMap(\.runs)
    }

    func togglePin(_ id: String) async {
        guard let current = runs.first(where: { $0.id == id }), current.pinned || pinnedCount < 10 else { return }
        _ = try? await APIClient.shared.sendJSON("api/coding-agents/\(id)/pin", body: ["pinned": !current.pinned])
        await refresh()
    }

    func dropPin(_ id: String, on target: String) -> Bool {
        var pinned = runs.filter(\.pinned)
        guard let from = pinned.firstIndex(where: { $0.id == id }),
              let to = pinned.firstIndex(where: { $0.id == target }), from != to else { return false }
        pinned.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        let ids = pinned.map(\.id)
        refreshGeneration += 1
        runs = pinned + runs.filter { !$0.pinned }
        Task {
            _ = try? await APIClient.shared.sendJSON("api/coding-agents/reorder-pins", body: ["ids": ids])
            await refresh()
        }
        return true
    }

    /// Hide from the sidebar (session kept, resumable). `end: true` also stops a live agent.
    func deleteAgent(_ id: String, end: Bool = false) async {
        if end { _ = LocalPtyManager.shared.end(agentID: id) }
        runs.removeAll { $0.id == id }
        closePane(id)
        _ = try? await APIClient.shared.sendJSON("api/coding-agents/\(id)/delete", body: ["end": end])
        await refresh()
    }

    func startPolling() {
        guard !polling else { refreshOnActivation(); return }
        polling = true
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: NSApp, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshOnActivation() }
        }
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
                        try? await Task.sleep(for: .milliseconds(500))
                        await self?.reconcileAndRefresh()
                    }
                }
            }
        }
        startSSE()
        Task {
            // Read the registry first. Reconcile also checks terminals on linked hosts.
            for attempt in 0..<4 {
                await refresh()
                if hasCurrentActivity { break }
                if attempt < 3 { try? await Task.sleep(for: .milliseconds(500 * (attempt + 1))) }
            }
            while polling {
                let active = NSApp.isActive
                let live = runs.contains { $0.live }
                let delay: Double = active ? (live ? 6 : 15) : (live ? 18 : 45)
                try? await Task.sleep(for: .seconds(delay))
                if NSApp.isActive && !runs.isEmpty && Date().timeIntervalSince(lastReconcile) >= 25 {
                    await reconcileAndRefresh()
                } else {
                    await refresh()
                }
            }
        }
    }

    private func refreshOnActivation() {
        guard Date().timeIntervalSince(lastRefresh) >= 2 else { return }
        hasCurrentActivity = false
        scheduleListRefresh()
        NotificationCenter.default.post(name: .jbAgentActivityRefresh, object: nil)
    }

    /// Real-time Server-Sent Events subscription to `/api/events/stream` for instant UI updates.
    private func startSSE() {
        sseTask?.cancel()
        sseTask = Task {
            while !Task.isCancelled && polling {
                do {
                    let base = (UserDefaults.standard.string(forKey: "serverURL") ?? "http://127.0.0.1:8765")
                        .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    guard let url = URL(string: base + "/api/events/stream") else {
                        try? await Task.sleep(for: .seconds(5))
                        continue
                    }
                    var req = URLRequest(url: url)
                    req.timeoutInterval = 3600
                    BackendToken.authorize(&req)
                    let (bytes, resp) = try await URLSession.shared.bytes(for: req)
                    guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                        try? await Task.sleep(for: .seconds(4))
                        continue
                    }
                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        guard line.hasPrefix("data: ") else { continue }
                        let jsonStr = String(line.dropFirst(6))
                        guard let data = jsonStr.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                              let type = obj["type"] as? String else { continue }
                        let aid = obj["agent_id"] as? String ?? ""
                        if type == "agent.delta", !aid.isEmpty,
                           let payload = obj["data"] as? [String: Any],
                           let chunk = payload["text"] as? String {
                            if finishedStreamSegments.remove(aid) != nil { streamingText[aid] = chunk }
                            else { streamingText[aid, default: ""] += chunk }
                        } else if type == "agents.changed" {
                            if !aid.isEmpty,
                               let payload = obj["data"] as? [String: Any],
                               let ev = payload["event"] as? String,
                               ["stop", "end", "prompt", "tool"].contains(ev) {
                                // Keep the text on screen until the pane can replace it with the saved transcript.
                                if panes.contains(aid), streamingText[aid] != nil { finishedStreamSegments.insert(aid) }
                                else { streamingText[aid] = nil; finishedStreamSegments.remove(aid) }
                            }
                            NotificationCenter.default.post(name: .jbAgentStreamTick, object: aid)
                            scheduleListRefresh()
                        }
                    }
                } catch {
                    try? await Task.sleep(for: .seconds(3))
                }
            }
        }
    }

    func finishedStream(for id: String) -> String? {
        finishedStreamSegments.contains(id) ? streamingText[id] : nil
    }

    func clearFinishedStream(_ text: String, for id: String) {
        guard finishedStream(for: id) == text else { return }
        finishedStreamSegments.remove(id)
        streamingText[id] = nil
    }

    private func scheduleListRefresh() {
        listRefreshPending = true
        guard listRefreshTask == nil else { return }
        listRefreshTask = Task {
            while listRefreshPending {
                listRefreshPending = false
                await refresh()
                try? await Task.sleep(for: .milliseconds(150))
            }
            listRefreshTask = nil
        }
    }

    func reconcileAndRefresh() async {
        lastReconcile = Date()
        _ = try? await APIClient.shared.sendJSON("api/coding-agents/reconcile", body: [:])
        await refresh()
    }

    private static func shown(_ env: AgentsEnvelope) -> [AgentRun] {
        env.agents.filter {
            $0.kind == "coding" && $0.parentID.isEmpty && ($0.sidebarKept || $0.pinned || $0.open || $0.live || $0.status == "waiting")
        }.sorted { left, right in
            if left.pinned != right.pinned { return left.pinned }
            if left.pinned, left.pinOrder != right.pinOrder { return left.pinOrder < right.pinOrder }
            return (left.lastWork, left.createdAt, left.id) > (right.lastWork, right.createdAt, right.id)
        }
    }

    private init() {
        if let env = APIClient.cachedAgents() {   // instant sidebar from disk
            runs = Self.shown(env)
            subagents = env.agents.filter { !$0.parentID.isEmpty }
        }
    }

    func refresh() async {
        refreshGeneration += 1
        let generation = refreshGeneration
        let result = try? await APIClient.shared.agents(kind: "coding")
        guard generation == refreshGeneration, !Task.isCancelled else { return }
        guard let env = result else {
            offline = true
            hasCurrentActivity = false
            return
        }
        if offline { offline = false }
        // The backend is the only authority on liveness (T3: server owns session state). The old local
        // pid probe reported Pi-run agents as dead and ended them within a second.
        var alive = Self.shown(env)
        for selected in panes where !alive.contains(where: { $0.id == selected }) {
            if let previous = runs.first(where: { $0.id == selected }) { alive.append(previous.withoutLiveActivity) }
        }
        let subs = env.agents.filter { !$0.parentID.isEmpty && !clearedSubagents.contains($0.id) }
        if subs != subagents { subagents = subs }
        if alive != runs { runs = alive }
        lastRefresh = Date()
        if !hasCurrentActivity { hasCurrentActivity = true }
    }
}

extension Notification.Name {
    static let jbAgentStreamTick = Notification.Name("jbAgentStreamTick")
    static let jbAgentActivityRefresh = Notification.Name("jbAgentActivityRefresh")
    /// Object: agent id. Opens the context-handover sheet for that agent.
    static let jbHandover = Notification.Name("jbHandover")
}

/// The chat-area view of one coding agent — clean, zero terminal-drawer bloat.
struct CodingAgentConversation: View {
    let agentID: String
    @Binding var sidebarVisible: Bool
    @State private var run: AgentRun?
    @State private var stopping = false
    @State private var deleting = false
    @State private var showHandoff = false
    @AppStorage(TerminalHandoff.pickKey) private var termPick = ""
    @State private var actionError: String?
    @State private var loadMisses = 0
    @State private var loadingID: String?
    @State private var reloadPending = false
    @State private var lastRefresh = Date.distantPast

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
                let nav = AgentNav.shared
                let subs = nav.subagents.filter { $0.parentID == run.id && (nav.hasCurrentActivity || !$0.live) }
                GeometryReader { geo in
                    let wide = geo.size.width >= 820
                    HStack(alignment: .top, spacing: 12) {
                        VStack(spacing: 8) {
                            if !wide && !subs.isEmpty { SubagentsPanel(subs: subs, compact: true) }
                            AgentChatThread(run: run, externalShowScreen: .constant(false)) { await load() }
                                .id(run.id)
                        }
                        if wide && !subs.isEmpty { SubagentsPanel(subs: subs, compact: false).frame(width: 260) }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if loadMisses >= 2 {
                Spacer()
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.circle").font(.jb(22)).foregroundStyle(JB.ink3)
                    Text("Session unavailable").font(.jb(14, .semibold)).foregroundStyle(JB.ink)
                    Text("This agent session may have ended or been removed.")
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
        .onReceive(NotificationCenter.default.publisher(for: .jbAgentStreamTick)) { note in
            let changedID = note.object as? String ?? ""
            if changedID.isEmpty || changedID == agentID || changedID == run?.id {
                Task { await load() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .jbAgentActivityRefresh)) { _ in
            if Date().timeIntervalSince(lastRefresh) >= 2 { run = run?.withoutLiveActivity }
            Task { await load() }
        }
        .task(id: agentID) {
            // Instant: last full detail from cache, else the sidebar's copy; the network refreshes it below.
            run = (APIClient.cachedDetail(agentID) ?? AgentNav.shared.runs.first { $0.id == agentID })?.withoutLiveActivity
            actionError = nil
            loadMisses = 0
            AgentNav.shared.markRead(agentID)
            while !Task.isCancelled {
                await load()
                let active = NSApp.isActive
                let live = run?.live == true
                try? await Task.sleep(for: .seconds(active ? (live ? 3.0 : 12) : (live ? 10 : 30)))
            }
        }
    }

    private func load() async {
        let target = agentID
        guard AgentNav.shared.panes.contains(target) else { return }
        if loadingID == target {
            reloadPending = true
            return
        }
        loadingID = target
        repeat {
            reloadPending = false
            let nav = AgentNav.shared
            let finishedStream = nav.finishedStream(for: target)
            let detail = try? await APIClient.shared.agentDetail(id: target, tail: nav.fullHistory.contains(target) ? 0 : 200)
            guard !Task.isCancelled, AgentNav.shared.panes.contains(target), loadingID == target else {
                if loadingID == target { loadingID = nil }
                return
            }
            if let detail {
                loadMisses = 0
                lastRefresh = Date()
                if let finishedStream { nav.clearFinishedStream(finishedStream, for: target) }
                if detail.id == target {
                    if run != detail { run = detail }
                } else {
                    // The backend can resolve an explicit terminal PID placeholder.
                    if let i = nav.panes.firstIndex(of: target) { nav.panes[i] = detail.id }
                    break
                }
            } else if run == nil {
                loadMisses += 1
            }
        } while reloadPending
        if loadingID == target { loadingID = nil }
    }

    /// Full header when it fits; a compact one in a narrow window or split pane (host chip hidden,
    /// folder / terminal / pin folded into one menu, hand-over as an icon). SwiftUI picks the first that fits.
    private var header: some View {
        ViewThatFits(in: .horizontal) {
            headerRow(compact: false)
            headerRow(compact: true)
        }
        .padding(.horizontal, 12).frame(height: 46)
        .jbHeaderBar()
        .sheet(isPresented: $showHandoff) {
            NewCodingAgentSheet(handoverFrom: run) { startedID in
                if let startedID { AgentNav.shared.open(startedID) }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .jbHandover)) { n in
            if (n.object as? String) == agentID { showHandoff = true }
        }
    }

    private func headerRow(compact: Bool) -> some View {
        HStack(spacing: compact ? 6 : 10) {
            if AgentNav.shared.panes.first == agentID {   // one sidebar toggle, on the leftmost pane
                Button { sidebarVisible.toggle() } label: { Image(systemName: "sidebar.left") }
                    .buttonStyle(JBIconButtonStyle(size: 26))
                    .help("Toggle sidebar")
            }
            if let run, run.kind == "subagent", !run.parentID.isEmpty {
                Button { AgentNav.shared.open(run.parentID) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left").font(.jb(10, .bold))
                        Text(AgentNav.shared.runs.first { $0.id == run.parentID }?.title ?? "Back")
                            .font(.jb(12, .medium)).lineLimit(1)
                    }
                    .foregroundStyle(JB.ink2)
                }
                .buttonStyle(.plain)
                .help("Back to the agent that started this subagent")
                Text("/").font(.jb(12)).foregroundStyle(JB.ink3)
            }
            if let run {
                ProviderLogoView(model: run.harness.isEmpty ? "claude" : run.harness, size: 15)
            } else {
                JBIcon(.coding, size: 13).foregroundStyle(JB.ink2)
            }
            Text(run.map { $0.taskTitle.isEmpty ? $0.title : $0.taskTitle }.flatMap { $0.isEmpty ? nil : $0 } ?? "Agent")
                .font(.jb(14, .semibold)).foregroundStyle(JB.ink).lineLimit(1)
                .frame(maxWidth: compact ? 150 : 320, alignment: .leading)   // bounds the width ViewThatFits measures
                .fixedSize()                                                  // …but hugs a short title (status sits right after it)
            if let run, !run.status.isEmpty { statusChip(run) }
            if let run, !run.live, run.status == "limited" || run.progress.hasPrefix("⚠") {
                if compact {
                    Button { showHandoff = true } label: { Image(systemName: "arrow.triangle.branch") }
                        .buttonStyle(JBIconButtonStyle(size: 26))
                        .help("Hand over to another harness")
                } else {
                    Button("Hand over…") { showHandoff = true }
                        .buttonStyle(.jbSecondary)
                        .help("Continue this work with another harness in a new tab")
                }
            }
            if !compact, Flavor.isPersonal, let run, !run.host.isEmpty {
                Text(run.host.uppercased())
                    .font(.jbMono(10, .medium))
                    .foregroundStyle(JB.ink3)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(JB.raised))
            }
            Spacer()
            if let run, !run.permissionModes.isEmpty || !run.permission.isEmpty {
                AgentPermissionMenu(run: run, compact: compact) { await load() }
            }
            if let run {
                splitMenu
                if !compact, TerminalHandoff.available(for: run) { terminalButton(run) }
                JBMenu {
                    if compact, TerminalHandoff.available(for: run) {
                        Button(TerminalHandoff.title(for: run)) { continueInTerminal(run) }.disabled(run.structured && run.live)
                    }
                    if !run.cwd.isEmpty && FileManager.default.fileExists(atPath: run.cwd) {
                        Button("Open workspace in Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: run.cwd, isDirectory: true)) }
                    }
                    Button(run.pinned ? "Unpin from sidebar" : "Pin to sidebar") {
                        Task { await AgentNav.shared.togglePin(run.id); await load() }
                    }
                    if TerminalHandoff.App.installed.count > 1 {
                        JBMenu("Resume sessions in") {
                            ForEach(TerminalHandoff.App.installed) { app in
                                Button { termPick = app.rawValue } label: {
                                    HStack {
                                        Text(app.name)
                                        Spacer(minLength: 16)
                                        if TerminalHandoff.preferred == app { Image(systemName: "checkmark").font(.jb(10, .semibold)).foregroundStyle(JB.accent) }
                                    }
                                }
                            }
                        }
                    }
                    if Flavor.isPersonal, !run.host.isEmpty {
                        Divider().padding(.vertical, 3)
                        Text("Runs on \(run.host.uppercased())").font(.jbMono(11)).foregroundStyle(JB.ink3).padding(.horizontal, 8).frame(height: 24)
                    }
                } label: { JBIconLabel(system: "ellipsis") }
                .help("More")

                do {
                    Button {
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
                    } label: {
                        if stopping { JBSpinner() } else { Image(systemName: "stop.circle") }
                    }
                    .buttonStyle(JBIconButtonStyle(size: 26))
                    .disabled(stopping || deleting || !run.live)
                    .opacity(run.live ? 1 : 0.3)          // always there (no jumping), live only while a turn runs
                    .help(run.live ? "Stop the current turn" : "Nothing running")
                }
            }
            if AgentNav.shared.panes.count > 1 {
                Button { AgentNav.shared.closePane(agentID) } label: { Image(systemName: "xmark") }
                    .buttonStyle(JBIconButtonStyle(size: 26))
                    .help("Close this pane (⇧⌘W)")
            }
        }
    }

    /// Split screen, findable: pick an agent to open beside this one. Says how to do it faster next time.
    private var splitMenu: some View {
        let nav = AgentNav.shared
        let others = nav.runs.filter { $0.kind != "subagent" && !nav.panes.contains($0.id) }.prefix(9)
        let full = nav.panes.count >= AgentNav.maxPanes
        return JBMenu {
            Text(full ? "Split view is full" : "Open beside").jbEyebrow().padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 2)
            ForEach(Array(others)) { r in
                Button { nav.split(r.id) } label: {
                    HStack(spacing: 8) {
                        ProviderLogoView(model: r.harness.isEmpty ? "claude" : r.harness, size: 12)
                        Text(r.title.isEmpty ? "Agent" : r.title).frame(maxWidth: 260, alignment: .leading)
                    }
                }
                .disabled(full)
            }
            Divider().padding(.vertical, 3)
            VStack(alignment: .leading, spacing: 3) {
                shortcut("⌘-click", "an agent in the sidebar")
                shortcut("⌘D", "split in the latest agent")
                shortcut("⌘[  ⌘]", "move between panes")
                shortcut("⇧⌘W", "close a pane")
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
        } label: { JBIconLabel(system: "rectangle.split.2x1", active: nav.panes.count > 1) }
        .help("Split view: up to 4 agents side by side (⌘D)")
    }

    private func shortcut(_ keys: String, _ what: String) -> some View {
        HStack(spacing: 8) {
            Text(keys).font(.jbMono(11, .medium)).foregroundStyle(JB.ink2).frame(width: 62, alignment: .leading)
            Text(what).font(.jb(11.5)).foregroundStyle(JB.ink3)
        }
    }

    private func terminalButton(_ run: AgentRun) -> some View {
        _ = termPick                                   // re-evaluate when the terminal pick changes
        let title = TerminalHandoff.title(for: run)
        return Button { continueInTerminal(run) } label: { Image(systemName: "terminal") }
            .buttonStyle(JBIconButtonStyle(size: 26))
            .disabled(run.structured && run.live)
            .help(run.structured && run.live ? "\(title) (when this turn finishes)" : title)
    }

    /// One writer per session: JoeBro lets go of a session it runs before the terminal resumes it.
    private func continueInTerminal(_ run: AgentRun) {
        Task {
            if run.structured { _ = try? await APIClient.shared.sendJSON("api/coding-agents/\(run.id)/end", body: [:]) }
            TerminalHandoff.open(run)
        }
    }

    private func statusChip(_ r: AgentRun) -> some View {
        let waiting = r.status == "waiting"
        return HStack(spacing: 5) {
            if waiting {
                JBStatusDot(color: JB.warn, live: true, size: 6)
                Text("Needs you").font(.jb(12, .medium)).foregroundStyle(JB.warn)
            } else if r.live {
                JBThinkingLine(width: 22, height: 10)
                Text("Working").font(.jb(12, .medium)).foregroundStyle(JB.live)
            } else if r.status == "limited" {
                JBStatusDot(color: JB.warn, live: false, size: 6)
                Text("Hit limit").font(.jb(12, .medium)).foregroundStyle(JB.warn)
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(JB.done)
                Text("Done").font(.jb(12, .medium)).foregroundStyle(JB.ink3)
            }
        }
    }
}

/// Sidebar section: coding agents with clean provider logos, loading spinners,
/// clear done indicators, pin-to-top, and quick delete.
struct SidebarCodingAgents: View {
    var filter: String = ""
    var onNewAgent: () -> Void = {}
    @Environment(AppStore.self) private var store
    @State private var nav = AgentNav.shared
    @State private var hoveredID: String?

    private var filtered: [AgentRun] { nav.visibleRuns(search: filter) }



    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            let matches = filtered
            let pinnedRuns = matches.filter(\.pinned)
            let projects = Self.projectsFor(matches, pinnedProjects: pinnedProjects)
            if !nav.runs.isEmpty || nav.scope != .all { scopeBar }
            if matches.isEmpty {
                Button {
                    if filtering { store.sessionSearch = ""; nav.scope = .all }
                    else { onNewAgent() }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: filtering ? "arrow.uturn.backward" : "plus.circle").font(.jb(12)).foregroundStyle(JB.ink3)
                        Text(filtering ? "No matches · Clear filters" : "Start an agent…")
                            .font(.jb(12.5)).foregroundStyle(JB.ink3)
                        Spacer()
                    }
                    .padding(.horizontal, 10).frame(height: 30)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                if !pinnedRuns.isEmpty {
                    ForEach(pinnedRuns) { r in
                        agentRow(r)
                            .draggable(r.id)
                            .dropDestination(for: String.self) { ids, _ in
                                guard let id = ids.first else { return false }
                                return nav.dropPin(id, on: r.id)
                            }
                    }
                        .transaction { $0.animation = nil }
                    if !projects.isEmpty {
                        Rectangle().fill(JB.line).frame(height: 1)
                            .padding(.horizontal, 10).padding(.vertical, 4)
                    }
                }
                // Grouped by project (most recently active first): the folder is said once, not on every row.
                ForEach(projects, id: \.name) { group in
                    projectHeader(group.name, count: group.runs.count, first: group.name == projects.first?.name && pinnedRuns.isEmpty)
                    if filtering || !collapsed.contains(group.name) {
                        ForEach(group.runs) { r in agentRow(r) }
                    }
                }
                .transaction { $0.animation = nil }     // rows swap instantly: no fade-over-slide overlap
            }
        }
    }

    private var filtering: Bool { nav.scope != .all || !filter.isEmpty }
    private var scopeBar: some View {
        HStack(spacing: 3) {
            ForEach(AgentNav.Scope.allCases, id: \.self) { scope in
                let selected = nav.scope == scope
                let count = nav.runs.lazy.filter(scope.matches).count
                let tint = scope == .waiting && count > 0 ? JB.warn : JB.accent
                Button {
                    nav.scope = scope
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: scope.symbol)
                            .font(.system(size: scope == .unread ? 6 : 11, weight: .medium))
                            .foregroundStyle(count > 0 && scope != .all ? tint : JB.ink3)
                        Text("\(count)").monospacedDigit()
                    }
                    .font(.jb(11, .medium))
                    .foregroundStyle(selected ? JB.ink : JB.ink3)
                    .frame(maxWidth: .infinity, minHeight: 26)
                    .background(selected ? JB.ink.opacity(0.085) : .clear, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(scope.rawValue), \(count)")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help(scope.rawValue)
            }
        }
        .padding(.horizontal, 4).padding(.bottom, 5)
    }

    private static func project(_ r: AgentRun) -> String {
        r.folder.isEmpty ? URL(fileURLWithPath: r.cwd).lastPathComponent : r.folder
    }
    static func projectsFor(_ matches: [AgentRun], pinnedProjects: [String]) -> [(name: String, runs: [AgentRun])] {
        var order: [String] = [], groups: [String: [AgentRun]] = [:]
        for r in matches where !r.pinned {
            let k = Self.project(r)
            if groups[k] == nil { order.append(k) }
            groups[k, default: []].append(r)
        }
        // Pinned folders first (in the order you pinned them), the rest by recency.
        let pins = pinnedProjects.filter { groups[$0] != nil }
        return (pins + order.filter { !pins.contains($0) }).map { ($0, groups[$0] ?? []) }
    }
    @AppStorage("sidebarPinnedProjects") private var pinnedProjectsRaw = ""
    private var pinnedProjects: [String] { pinnedProjectsRaw.split(separator: "\n").map(String.init) }
    private func togglePinProject(_ name: String) {
        var p = pinnedProjects
        if let i = p.firstIndex(of: name) { p.remove(at: i) } else { p.append(name) }
        pinnedProjectsRaw = p.joined(separator: "\n")
    }
    @AppStorage("sidebarCollapsedProjects") private var collapsedRaw = ""
    private var collapsed: Set<String> { Set(collapsedRaw.split(separator: "\n").map(String.init)) }
    /// A project's agents fold away under its name (remembered); a folded project still shows how many.
    private func projectHeader(_ name: String, count: Int, first: Bool) -> some View {
        let folded = !filtering && collapsed.contains(name)
        return Button {
            guard !filtering else { return }
            var c = collapsed
            if folded { c.remove(name) } else { c.insert(name) }
            collapsedRaw = c.sorted().joined(separator: "\n")
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 7.5, weight: .semibold)).foregroundStyle(JB.ink3)
                    .rotationEffect(.degrees(folded ? 0 : 90)).opacity(filtering ? 0 : 1)
                    .frame(width: 10)
                Text(name).font(.jb(11, .medium)).foregroundStyle(JB.ink3).lineLimit(1)
                if pinnedProjects.contains(name) {
                    Image(systemName: "pin.fill").font(.system(size: 7.5)).foregroundStyle(JB.ink3.opacity(0.8))
                }
                Spacer()
                if folded { Text("\(count)").font(.jbMono(10)).foregroundStyle(JB.ink3.opacity(0.7)) }
            }
            .padding(.horizontal, 10).frame(height: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(pinnedProjects.contains(name) ? "Unpin folder" : "Pin folder to top") { togglePinProject(name) }
        }
        .padding(.top, first ? 0 : 4)
        .animation(JB.snap, value: folded)
    }
    /// Only something worth reading: what it's doing, what it needs, or why it stopped.
    private func detailLine(_ r: AgentRun, waiting: Bool) -> String? {
        if waiting || r.live { return activity(r, waiting: waiting) }
        // A limit or error from hours ago has long since cleared: no stale red line.
        if stopped(r) && Date().timeIntervalSince1970 - r.lastWork < 5 * 3600 { return activity(r, waiting: waiting) }
        return nil
    }

    private func agentRow(_ snapshot: AgentRun) -> some View {
        let r = nav.hasCurrentActivity ? snapshot : snapshot.withoutLiveActivity
        let sel = nav.panes.contains(r.id)
        let isHovered = hoveredID == r.id
        let waiting = r.status == "waiting"
        return Button {
            if NSEvent.modifierFlags.contains(.command) { nav.split(r.id) } else { nav.open(r.id) }   // ⌘-click: open beside
            store.activeTab = .chat
        } label: {
            HStack(spacing: 8) {
                ProviderLogoView(model: r.harness.isEmpty ? "claude" : r.harness, size: 13)
                    .frame(width: 15)

                let detail = detailLine(r, waiting: waiting)
                VStack(alignment: .leading, spacing: 1) {
                    Text(shortTitle(r))
                        .font(.jbProse(13, (r.unread || waiting) ? .medium : .regular))
                        .foregroundStyle(r.unread || waiting || sel || r.live ? JB.ink : JB.ink2)
                        .lineLimit(1)
                    if let detail {
                        Text(detail)
                            .font(.jb(10.5))
                            .foregroundStyle(waiting ? JB.warn : stopped(r) ? JB.danger.opacity(0.85) : JB.ink3)
                            .lineLimit(1)
                    }
                }
                .help(Flavor.isPersonal && !r.claudeProfile.isEmpty ? "\(Self.project(r)) · \(r.claudeProfile.capitalized) account" : Self.project(r))

                Spacer(minLength: 4)

                if isHovered {
                    HStack(spacing: 2) {
                        Button {
                            Task { await nav.togglePin(r.id) }
                        } label: {
                            Image(systemName: r.pinned ? "pin.slash" : "pin")
                                .font(.system(size: 10))
                                .foregroundStyle(JB.ink3)
                                .frame(width: 18, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!r.pinned && nav.pinnedCount >= 10)
                        .help(r.pinned ? "Unpin" : nav.pinnedCount >= 10 ? "10 sessions pinned" : "Pin")

                        Button {
                            Task { await nav.deleteAgent(r.id) }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(JB.ink3)
                                .frame(width: 18, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Remove from sidebar")
                    }
                } else {
                    rowStatusIndicator(r, waiting: waiting)
                }
            }
            .padding(.leading, 20).padding(.trailing, 10).frame(height: detailLine(r, waiting: waiting) == nil ? 28 : 38)
            .jbHoverRow(selected: sel)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { over in hoveredID = over ? r.id : (hoveredID == r.id ? nil : hoveredID) }
        .jbContextMenu {
            Button { nav.split(r.id); store.activeTab = .chat } label: {
                Label("Open beside (⌘-click)", systemImage: "rectangle.split.2x1")
            }
            .disabled(nav.panes.contains(r.id) || nav.panes.isEmpty)
            Button { Task { await nav.togglePin(r.id) } } label: {
                Label(r.pinned ? "Unpin" : "Pin to top", systemImage: r.pinned ? "pin.slash" : "pin")
            }
            .disabled(!r.pinned && nav.pinnedCount >= 10)
            Button { Task { await nav.deleteAgent(r.id) } } label: {
                Label("Remove from sidebar", systemImage: "xmark")
            }
        }
    }

    private func activity(_ r: AgentRun, waiting: Bool) -> String {
        var p = Self.clean(r.progress)
        if p.hasPrefix("Needs you — ") { p = String(p.dropFirst("Needs you — ".count)) }
        if waiting { return p.isEmpty ? "Waiting for you" : p }
        if r.live { return p.isEmpty || p == r.host ? "Thinking…" : jbPrettyTool(p) }
        if stopped(r) { return Self.friendlyError(p) }
        var meta = [r.folder.isEmpty ? URL(fileURLWithPath: r.cwd).lastPathComponent : r.folder]
        if Flavor.isPersonal, !r.claudeProfile.isEmpty { meta.append(r.claudeProfile.capitalized) }
        return meta.filter { !$0.isEmpty && $0 != "/" }.joined(separator: " · ")
    }

    private func stopped(_ r: AgentRun) -> Bool { r.status == "limited" || r.progress.hasPrefix("⚠") }

    /// Feed lines carry glyph prefixes (› you, ✓ agent, ⚠ notice) and "Tool: what": show just the words.
    static func clean(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        for g in ["› ", "✓ ", "⚠ ", "⏸ "] where t.hasPrefix(g) { t = String(t.dropFirst(g.count)) }
        return t
    }

    /// Harness errors in plain words.
    static func friendlyError(_ s: String) -> String {
        let l = s.lowercased()
        if l.contains("rate_limit") || l.contains("rate limit") || l.contains("usage limit") || l.contains("hit your") || l.contains("quota") {
            return "Usage limit reached"
        }
        if l.contains("timed out") { return "Timed out" }
        if ["sign in", "signed in", "log in", "logged in", "login", "not authenticated"].contains(where: l.contains) { return "Needs signing in" }
        if l.contains("still open in another codex") { return "Open in a terminal" }
        // Its last line was a message or a reply, not an error: say only that it stopped.
        return s.isEmpty || s.hasPrefix("›") || s.hasPrefix("✓") ? "Stopped" : s
    }

    private func ago(_ t: Double) -> String {
        guard t > 0 else { return "" }
        let s = Date().timeIntervalSince1970 - t
        if s < 60 { return "now" }
        if s < 3600 { return "\(Int(s / 60))m" }
        if s < 86400 { return "\(Int(s / 3600))h" }
        if s < 7 * 86400 { return "\(Int(s / 86400))d" }
        return Date(timeIntervalSince1970: t).formatted(.dateTime.day().month(.abbreviated))
    }

    @ViewBuilder
    private func rowStatusIndicator(_ r: AgentRun, waiting: Bool) -> some View {
        HStack(spacing: 4) {
            if r.pinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(JB.ink3.opacity(0.7))
            }
            if waiting {
                Text("Needs you")
                    .font(.jb(10.5, .medium))
                    .foregroundStyle(JB.warn)
            } else if r.live {
                JBThinkingLine(width: 18, height: 9)
            } else if stopped(r) && (r.unread || Date().timeIntervalSince1970 - r.lastWork < 5 * 3600) {
                Image(systemName: "exclamationmark.circle.fill")       // stopped by a limit or error
                    .font(.system(size: 11)).foregroundStyle(JB.danger.opacity(r.unread ? 1 : 0.5))
                    .help(Self.clean(r.progress))
            } else if r.unread {
                Image(systemName: "checkmark.circle.fill")             // finished, not read yet
                    .font(.system(size: 11)).foregroundStyle(JB.done)
                    .help("New reply")
            } else {
                Text(ago(r.lastWork)).font(.jbMono(10)).foregroundStyle(JB.ink3)   // quiet: when it last worked
            }
        }
    }

    private func shortTitle(_ r: AgentRun) -> String {
        if !r.taskTitle.isEmpty { return r.taskTitle }
        let t = r.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let sep = t.range(of: " · ") {
            let folder = String(t[sep.upperBound...]).trimmingCharacters(in: .whitespaces)
            if !folder.isEmpty { return folder }
        }
        return t.isEmpty ? "Agent" : t
    }
}


/// Subagents of the open agent: harness name + model, time running, latest tool call.
/// Right of the conversation when there's room, a collapsible strip above it when the window is narrow.
struct SubagentsPanel: View {
    let subs: [AgentRun]
    var compact: Bool
    @State private var expanded = false

    private var running: [AgentRun] { subs.filter(\.live) }
    private var finished: [AgentRun] { subs.filter { !$0.live } }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Subagents").jbEyebrow()
                Text("\(running.count) running").font(.jb(11)).foregroundStyle(JB.ink3)
                Spacer()
                if !finished.isEmpty {
                    Button("Clear finished") { clearFinished() }
                        .buttonStyle(.plain).font(.jb(11, .medium)).foregroundStyle(JB.ink2)
                }
                if compact && !finished.isEmpty {
                    Image(systemName: "chevron.down").font(.jb(10, .bold)).foregroundStyle(JB.ink3)
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                        .frame(width: 22, height: 22)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { if compact && !finished.isEmpty { withAnimation(JB.snap) { expanded.toggle() } } }
            if !compact {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(running + finished) { row($0) }
                    }
                }
            } else {
                // Narrow window: every running subagent always shows; finished ones behind the chevron.
                let shown = expanded ? running + finished : running
                if shown.count <= 3 {
                    VStack(alignment: .leading, spacing: 6) { ForEach(shown) { row($0) } }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) { ForEach(shown) { row($0) } }
                    }
                    .frame(height: 220)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        // A plain column beside the thread: one hairline edge, no floating card.
        .overlay(alignment: .leading) { if !compact { Rectangle().fill(JB.line).frame(width: 1) } }
        .overlay(alignment: .bottom) { if compact { Rectangle().fill(JB.line).frame(height: 1) } }
        .frame(maxHeight: compact ? nil : .infinity, alignment: .top)
    }

    /// T3: a subagent is its own thread. Clicking opens its whole conversation (read-only) in the main pane.
    private func row(_ s: AgentRun) -> some View {
        Button { AgentNav.shared.open(s.id) } label: { rowBody(s) }
            .buttonStyle(.plain)
            .help("Open this subagent's conversation")
    }

    private func rowBody(_ s: AgentRun) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if s.live { JBThinkingLine(width: 16, height: 8) }
                else { Image(systemName: "checkmark.circle.fill").font(.system(size: 10)).foregroundStyle(JB.done) }
                Text(s.title.isEmpty ? "subagent" : s.title).font(.jb(12, .medium)).foregroundStyle(JB.ink).lineLimit(1)
                Spacer(minLength: 4)
                if s.live, let start = Self.iso.date(from: s.startedAt) {
                    Text(start, style: .timer).font(.jbMono(10.5)).foregroundStyle(JB.ink3).monospacedDigit()
                }
            }
            if !s.model.isEmpty {
                Text(s.model).font(.jbMono(10)).foregroundStyle(JB.ink3).lineLimit(1)
            }
            let tool = s.progress.split(separator: "\n").first.map(String.init) ?? ""
            if !tool.isEmpty {
                Text(tool).font(.jb(11)).foregroundStyle(JB.ink2).lineLimit(2).truncationMode(.tail)
            }
        }
        .padding(.vertical, 9).padding(.horizontal, 2)
        .contentShape(Rectangle())
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) { Rectangle().fill(JB.line).frame(height: 1) }   // rows split by hairlines, no cards
    }

    private func clearFinished() {
        let ids = finished.map(\.id)
        AgentNav.shared.clearedSubagents.formUnion(ids)
        AgentNav.shared.subagents.removeAll { ids.contains($0.id) }
        Task {
            for id in ids { _ = try? await APIClient.shared.sendJSON("api/coding-agents/\(id)/delete", body: [:]) }
        }
    }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f
    }()
}

/// JoeBro → terminal: continue a session in your own terminal with the harness's own resume command,
/// in the session's folder. kitty if installed, else Terminal.app. (Terminal → JoeBro is the hooks: any
/// session you start in a terminal shows up in the sidebar and can be messaged from here.)
/// Terminal handoff, aware of WHICH terminal: a session still running in one is brought to the front (kitty: its exact
/// window; tmux: its pane); otherwise it's resumed in the terminal you use: the one your sessions report, or your pick.
@MainActor
enum TerminalHandoff {
    enum App: String, CaseIterable, Identifiable {
        case kitty, ghostty, iterm, wezterm, alacritty, warp, terminal
        var id: String { rawValue }
        var name: String {
            switch self {
            case .kitty: "kitty"; case .ghostty: "Ghostty"; case .iterm: "iTerm"; case .wezterm: "WezTerm"
            case .alacritty: "Alacritty"; case .warp: "Warp"; case .terminal: "Terminal"
            }
        }
        var bundleID: String {
            switch self {
            case .kitty: "net.kovidgoyal.kitty"; case .ghostty: "com.mitchellh.ghostty"; case .iterm: "com.googlecode.iterm2"
            case .wezterm: "com.github.wez.wezterm"; case .alacritty: "org.alacritty"; case .warp: "dev.warp.Warp-Stable"
            case .terminal: "com.apple.Terminal"
            }
        }
        var url: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) }
        static var installed: [App] { allCases.filter { $0.url != nil } }
        /// TERM_PROGRAM (and kitty's own variables) → app.
        init?(terminal t: [String: String]) {
            if t["kitty_window_id"] != nil { self = .kitty; return }
            switch (t["term"] ?? "").lowercased() {
            case "ghostty": self = .ghostty
            case "iterm.app": self = .iterm
            case "wezterm": self = .wezterm
            case "alacritty": self = .alacritty
            case "warpterminal": self = .warp
            case "apple_terminal": self = .terminal
            default: return nil
            }
        }
    }

    static let pickKey = "terminalApp"

    /// Your pick, else the terminal most of your sessions run in, else the first one installed.
    static var preferred: App {
        if let p = App(rawValue: UserDefaults.standard.string(forKey: pickKey) ?? ""), p.url != nil { return p }
        let seen = AgentNav.shared.runs.compactMap { App(terminal: $0.terminal) }.filter { $0.url != nil }
        if let top = Dictionary(grouping: seen, by: { $0 }).max(by: { $0.value.count < $1.value.count })?.key { return top }
        return App.installed.first ?? .terminal
    }

    /// Still running in a terminal on this computer (not one JoeBro runs itself).
    static func liveTerminal(_ r: AgentRun) -> App? {
        guard !r.structured, r.open, r.status != "ended", let app = App(terminal: r.terminal), app.url != nil else { return nil }
        if app == .kitty, let sock = r.terminal["kitty_listen_on"], sock.hasPrefix("unix:/"),
           !FileManager.default.fileExists(atPath: String(sock.dropFirst(5))) { return nil }   // another computer's kitty
        return app
    }

    /// What the button does, for its label and tooltip.
    static func title(for r: AgentRun) -> String {
        if let app = liveTerminal(r) { return "Show in \(app.name)" }
        return "Continue in \(preferred.name)"
    }

    static func available(for r: AgentRun) -> Bool { liveTerminal(r) != nil || command(for: r) != nil }

    static func command(for r: AgentRun) -> String? {
        let id = r.providerSessionID
        guard !id.isEmpty, !r.cwd.isEmpty, FileManager.default.fileExists(atPath: r.cwd) else { return nil }
        let q = shellQuote(id)
        switch r.harness.isEmpty ? "claude" : r.harness {
        case "claude":
            #if PERSONAL
            if r.claudeProfile == "bear" { return "CLAUDE_CONFIG_DIR=\"$HOME/.claude-bear\" claude --resume \(q)" }
            #endif
            return "claude --resume \(q)"
        case "codex": return "codex resume \(q)"
        case "opencode": return "opencode --session \(q)"
        default: return nil
        }
    }

    static func open(_ r: AgentRun) {
        if let app = liveTerminal(r) { focus(r, in: app); return }
        guard let cmd = command(for: r) else { return }
        resume(line: "cd \(shellQuote(r.cwd)) && \(cmd); exec \"$SHELL\" -l", cwd: r.cwd, in: preferred)   // land in a shell when it exits
    }

    private static func focus(_ r: AgentRun, in app: App) {
        if app == .kitty, let sock = r.terminal["kitty_listen_on"], let win = r.terminal["kitty_window_id"], let url = app.url {
            run(url.appendingPathComponent("Contents/MacOS/kitty"), ["@", "--to", sock, "focus-window", "--match", "id:\(win)"])
        }
        if let pane = r.terminal["tmux_pane"] {
            run(URL(fileURLWithPath: "/bin/zsh"), ["-lc", "tmux select-window -t \(shellQuote(pane)) && tmux select-pane -t \(shellQuote(pane))"])
        }
        if let url = app.url { NSWorkspace.shared.openApplication(at: url, configuration: .init()) }
    }

    private static func resume(line: String, cwd: String, in app: App) {
        guard let url = app.url else { return }
        let bin = { (name: String) in url.appendingPathComponent("Contents/MacOS/\(name)") }
        switch app {
        case .kitty: run(bin("kitty"), ["--single-instance", "--directory", cwd, "/bin/zsh", "-lic", line])
        case .ghostty: run(URL(fileURLWithPath: "/usr/bin/open"), ["-na", url.path, "--args", "--working-directory=\(cwd)", "-e", "/bin/zsh", "-lic", line])
        case .wezterm: run(bin("wezterm"), ["start", "--cwd", cwd, "--", "/bin/zsh", "-lic", line])
        case .alacritty: run(bin("alacritty"), ["--working-directory", cwd, "-e", "/bin/zsh", "-lic", line])
        case .iterm:
            appleScript("tell application \"iTerm\"\nactivate\ncreate window with default profile command \"/bin/zsh -lic \" & quoted form of \"\(esc(line))\"\nend tell")
        case .terminal:
            appleScript("tell application \"Terminal\"\nactivate\ndo script \"\(esc(line))\"\nend tell")
        case .warp:
            // ponytail: Warp takes no command on launch; open a window at the folder with the command on the clipboard.
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(line, forType: .string)
            var c = URLComponents(string: "warp://action/new_window")!; c.queryItems = [.init(name: "path", value: cwd)]
            if let u = c.url { NSWorkspace.shared.open(u) }
        }
        if app != .warp { NSWorkspace.shared.openApplication(at: url, configuration: .init()) }
    }

    private static func run(_ exe: URL, _ args: [String]) {
        let p = Process(); p.executableURL = exe; p.arguments = args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try? p.run()
    }
    private static func appleScript(_ src: String) { NSAppleScript(source: src)?.executeAndReturnError(nil) }
    private static func esc(_ s: String) -> String { s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
    private static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
