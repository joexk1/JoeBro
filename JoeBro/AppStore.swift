import EventKit
import SwiftUI
import Observation

@MainActor
@Observable
final class AppStore {
    // Sessions
    var sessions: [ChatSessionInfo] = []
    var selectedSessionID: String?
    var sessionSearch = ""

    // Conversation
    var messages: [Message] = []
    var isStreaming = false
    private var stopPending = false
    var workingSessions: Set<String> = []   // sessions generating in the background (sidebar spinner)
    var loadError: String?

    // Models
    var models: [ModelChoice] = []
    var selectedModel: ModelChoice?
    private var serverDefaultModelID: String?

    // Workspace
    var activeTab: WorkspaceTab = .chat {
        didSet {
            if activeTab == .email {
                // Opening the workspace acknowledges everything currently unread:
                // the dot stays while unread > 0, but it stops bouncing.
                emailSeenUnread = emailUnread
                emailBounce = false
            }
            if activeTab == .research { researchDot = false }
        }
    }

    // Email prefetch cache — Email tab renders instantly from this
    var emailCache: [EmailSummary]?
    var emailFoldersCache: [String]?

    // Deep-link targets from chat anchors (research / calendar event)
    var pendingResearchID: String?
    var pendingEventID: String?

    // Deep Research run lives HERE (not on the panel view) so leaving the tab
    // never stops or restarts it — the poll continues regardless of what's shown.
    var researchRun: ResearchRun?
    private var researchPollTask: Task<Void, Never>?

    // Status / notifications
    var researchDot = false
    var inboxUnread = 0
    // Email badge: dot shows while unread > 0; bounces while there are emails
    // unread that arrived since the Email workspace was last opened.
    var emailUnread = 0
    var emailSeenUnread = 0
    var emailDot: Bool { emailUnread > 0 }
    var emailBounce = false

    /// Single source of truth for the sidebar badge. Dot shows while unread > 0;
    /// it bounces only when unread grew since the Email workspace was last open.
    func applyEmailUnread(_ unread: Int) {
        emailUnread = unread
        if activeTab == .email {
            emailSeenUnread = unread   // looking at the inbox — pin the baseline
            emailBounce = false
        } else {
            emailBounce = unread > emailSeenUnread
        }
    }

    /// Re-pull the unread count now (after the user reads/marks mail) so the
    /// sidebar badge reacts immediately instead of waiting for the poll.
    func refreshEmailUnread() async {
        if let unread = await api.emailUnreadTotal() { applyEmailUnread(unread) }
    }

    // MARK: Custom API tools

    func loadAPITools() async {
        if let tools = try? await api.apiTools() { apiTools = tools }
    }

    func createAPITool(name: String, baseURL: String, apiKey: String,
                       method: String, description: String) async {
        try? await api.createAPITool(name: name, baseURL: baseURL, apiKey: apiKey,
                                     method: method, description: description)
        await loadAPITools()
    }

    func updateAPITool(id: String, fields: [String: String]) async {
        try? await api.updateAPITool(id: id, fields: fields)
        await loadAPITools()
    }

    func toggleAPITool(_ tool: APITool, enabled: Bool) async {
        try? await api.updateAPITool(id: tool.id, fields: ["is_enabled": enabled ? "true" : "false"])
        await loadAPITools()
    }

    func deleteAPITool(id: String) async {
        try? await api.deleteAPITool(id: id)
        await loadAPITools()
    }

    func loadPlugins() async {
        if let p = try? await api.plugins() { plugins = p }
    }
    func createPlugin(name: String, kind: String, repoPath: String, description: String = "") {
        Task {
            do { try await api.createPlugin(name: name, kind: kind, repoPath: repoPath, description: description); await loadPlugins() }
            catch { loadError = "Add plugin: " + error.localizedDescription }
        }
    }
    func togglePlugin(_ p: Plugin, enabled: Bool) {
        Task {
            do { try await api.updatePlugin(id: p.id, fields: ["is_enabled": enabled ? "true" : "false"]); await loadPlugins() }
            catch { loadError = "Plugin: " + error.localizedDescription }
        }
    }
    func deletePlugin(id: String) {
        Task {
            do { try await api.deletePlugin(id: id); await loadPlugins() }
            catch { loadError = "Delete plugin: " + error.localizedDescription }
        }
    }
    func updatePlugin(id: String, fields: [String: String]) {
        Task {
            do { try await api.updatePlugin(id: id, fields: fields); await loadPlugins() }
            catch { loadError = "Plugin: " + error.localizedDescription }
        }
    }

    // MARK: MCP servers (Model Context Protocol)

    func loadMCPServers() async {
        if let servers = try? await api.mcpServers() { mcpServers = servers }
    }

    /// Add an MCP server. The backend runs discovery (spawn → tools/list) before
    /// returning, which can be slow the first time (npx may download the package),
    /// so this is marked busy and any discovery error is surfaced to the UI.
    func createMCPServer(name: String, command: String, args: String, permission: String = "sandbox") async {
        mcpBusy = true
        mcpError = nil
        defer { mcpBusy = false }
        do {
            let server = try await api.createMCPServer(name: name, command: command, args: args, permission: permission)
            if let err = server?.error, !err.isEmpty { mcpError = err }
        } catch {
            mcpError = "Couldn't add the server."
        }
        await loadMCPServers()
    }

    func updateMCPServer(id: String, fields: [String: String]) async {
        mcpBusy = true
        mcpError = nil
        defer { mcpBusy = false }
        let server = try? await api.updateMCPServer(id: id, fields: fields)
        if let err = server?.error, !err.isEmpty { mcpError = err }
        await loadMCPServers()
    }

    func toggleMCPServer(_ server: MCPServer, enabled: Bool) async {
        await updateMCPServer(id: server.id, fields: ["enabled": enabled ? "true" : "false"])
    }

    func deleteMCPServer(id: String) async {
        try? await api.deleteMCPServer(id: id)
        await loadMCPServers()
    }

    enum BackendStatus { case up, slow, down, checking }

    // Composer options
    var agentMode = false
    var useWeb = true          // web search on by default; the composer toggle gates it
    var thinkingOn = true          // Think vs Fast
    var allowBash = false          // >_ terminal toggle
    var permissionMode = "sandbox" { // lock menu: bound folder / readonly / full
        didSet { UserDefaults.standard.set(permissionMode, forKey: "jbChatPermissionMode") } // for /permissions' checkmark
    }
    var askBeforeCommands: Bool = UserDefaults.standard.bool(forKey: "askBeforeCommands") {
        didSet { UserDefaults.standard.set(askBeforeCommands, forKey: "askBeforeCommands") }
    }
    var pendingPermission: PendingPermission?   // active command-approval prompt
    var pendingAttachments: [UploadedFile] = []

    // Editor pane (co-editing with the AI)
    var openDocs: [EditorDoc] = []
    var activeDocID: String?
    var editorVisible = false
    var editorDetached = false     // editor lives in its own window
    // Per-session editor state, so returning to a chat restores its open docs
    // exactly as you left them (no matter where you went meanwhile).
    private var editorStateBySession: [String: EditorSnapshot] = [:]
    // AI doc edits that arrived while you were on another chat — surfaced as a
    // bouncing dot on that chat, then opened with the approval prompt on return.
    private var deferredDocEdits: [String: DeferredDocEdit] = [:]
    var docAlertSessions: Set<String> = []
    var quickLookURL: URL?            // binary files (PDF/images) from the bound folder
    var requireDocApproval: Bool = UserDefaults.standard.object(forKey: "requireDocApproval") == nil
        ? true : UserDefaults.standard.bool(forKey: "requireDocApproval") {
        didSet { UserDefaults.standard.set(requireDocApproval, forKey: "requireDocApproval") }
    }
    // Hard cap on tool calls per agent turn. 0 = unlimited.
    var maxToolCalls: Int = UserDefaults.standard.integer(forKey: "maxToolCalls") {
        didSet { UserDefaults.standard.set(maxToolCalls, forKey: "maxToolCalls") }
    }
    private var autosaveTask: Task<Void, Never>?

    // Bound folder (workdir) file tree — shown in the sidebar
    var workdirPath: String? { didSet { if workdirPath != oldValue { rewatchWorkdir() } } }
    @ObservationIgnored private var workdirWatcher: WorkdirWatcher?
    var workdirRemote = false   // bound folder lives on the Pi/another host (list via backend)
    var treeEntries: [String: [WorkdirEntry]] = [:]   // sub-path → entries
    var expandedDirs: Set<String> = []

    // Appearance
    var wallpaperURL: URL? {
        didSet { UserDefaults.standard.set(wallpaperURL?.path, forKey: "wallpaperPath") }
    }

    // Custom API tools (registered in the Tools workspace tab)
    var apiTools: [APITool] = []
    var plugins: [Plugin] = []

    // MCP servers (registered in the Tools workspace tab)
    var mcpServers: [MCPServer] = []
    var mcpBusy = false           // discovery/connect in progress (npx may download)
    var mcpError: String?         // last discovery/connection error, surfaced in the UI

    private let api = APIClient.shared
    private var streamTask: Task<Void, Never>?

    init() {
        if let p = UserDefaults.standard.string(forKey: "wallpaperPath"),
           FileManager.default.fileExists(atPath: p) {
            wallpaperURL = URL(fileURLWithPath: p)
        }
    }

    // MARK: Bootstrap

    func bootstrap() async {
        startStatusPoller()
        startActiveChatPoller()
        await waitForBackend()
        await loadAll()
    }

    // Live-refresh the open chat when messages are added server-side (a
    // background task, or an AI edit while you were away). Polls a tiny "tip"
    // (last message id) every few seconds and reloads history only when it
    // changes — so externally-added turns appear without reopening the chat.
    private var activeChatPoller: Task<Void, Never>?
    private var pollSid: String?
    private var pollTipID = 0
    private var lastLocalControl = Date.distantPast   // user just changed mode/model — don't fight it

    private func startActiveChatPoller() {
        activeChatPoller?.cancel()
        activeChatPoller = Task {
            while !Task.isCancelled {
                let waitSeconds = NSApp?.isActive == false ? 15 : 4
                try? await Task.sleep(for: .seconds(waitSeconds))
                if Task.isCancelled { break }
                // Keep the sidebar live: new/renamed chats (e.g. ones the Telegram
                // bot creates) show up within a tick instead of on next launch.
                await loadSessions()
                guard let sid = selectedSessionID, !isStreaming else { continue }
                guard let tip = try? await api.sessionTip(sid) else { continue }
                guard selectedSessionID == sid, !isStreaming else { continue }
                // Reflect mode/model changes made elsewhere (e.g. the Telegram
                // bot) in the composer — unless the user just changed them here.
                if Date().timeIntervalSince(lastLocalControl) > 6 {
                    if !tip.mode.isEmpty, (tip.mode == "agent") != agentMode {
                        agentMode = (tip.mode == "agent")
                    }
                    if !tip.model.isEmpty, tip.model != selectedModel?.modelID,
                       let m = models.first(where: { $0.modelID == tip.model }) {
                        selectedModel = m
                        if let i = sessions.firstIndex(where: { $0.id == sid }) { sessions[i].model = tip.model }
                    }
                }
                if sid != pollSid {
                    pollSid = sid; pollTipID = tip.lastID   // first sight — baseline, don't reload
                } else if tip.lastID != pollTipID {
                    pollTipID = tip.lastID
                    await loadHistory(for: sid)
                }
            }
        }
    }

    /// Re-baseline the poller to the current tip — call after our own turn so it
    /// doesn't redundantly reload the history we just streamed locally.
    private func resyncChatTip(_ sid: String) async {
        if let tip = try? await api.sessionTip(sid) {
            pollSid = sid; pollTipID = tip.lastID
        }
    }

    private func waitForBackend() async {
        for _ in 0..<40 {
            if await api.ping() != nil { return }
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    private func startStatusPoller() {
        Task {
            var tick = 0
            var wasUp = false
            while !Task.isCancelled {
                tick += 1
                let up = (await api.ping()) != nil
                // Self-heal: if the backend was still spawning at launch the model
                // & session lists come back empty and never retry. When it comes
                // up, reload what's missing so the model picker fills in without a
                // manual "Refresh models".
                if up, !wasUp || models.isEmpty || sessions.isEmpty {
                    if models.isEmpty { await loadModels() }
                    if sessions.isEmpty { await loadSessions() }
                }
                wasUp = up
                if activeTab != .research,
                   let active = try? await api.researchActive(), !active.isEmpty {
                    researchDot = true
                }
                if up, activeTab != .inbox, let items = try? await api.inbox() {
                    inboxUnread = items.filter { !$0.read }.count
                }
                // IMAP is the expensive one — every 3rd tick is plenty.
                if tick % 3 == 1, let unread = await api.emailUnreadTotal() {
                    applyEmailUnread(unread)
                }
                try? await Task.sleep(for: .seconds(45))
            }
        }
    }

    private func loadAll() async {
        async let s: () = loadSessions()
        async let m: () = loadModels()
        _ = await (s, m)
        prefetchEmail()
    }

    /// Warms the inbox in the background so the Email tab opens instantly.
    func prefetchEmail() {
        Task.detached(priority: .utility) { [api] in
            let list = try? await api.emailList(folder: "INBOX", filter: "all")
            let folders = try? await api.emailFolders()
            await MainActor.run { [weak self] in
                if let emails = list?.emails, list?.error == nil { self?.emailCache = emails }
                if let folders { self?.emailFoldersCache = folders }
            }
        }
    }

    // MARK: Sessions

    func loadSessions() async {
        do {
            let next = try await api.sessions().filter { $0.archived != true }
            if next != sessions { sessions = next }
        } catch {
            if isCancellation(error) { return }
            // Sleep/wake and network re-handshakes kill in-flight refreshes with
            // "timed out" — retry once, and only surface the failure when
            // there's no list on screen (background refresh noise otherwise).
            try? await Task.sleep(for: .seconds(2))
            if let list = try? await api.sessions() {
                let next = list.filter { $0.archived != true }
                if next != sessions { sessions = next }
                return
            }
            if sessions.isEmpty {
                loadError = "Sessions: " + error.localizedDescription
            }
        }
    }

    private func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    var filteredSessions: [ChatSessionInfo] {
        let base = sessionSearch.isEmpty
            ? sessions
            : sessions.filter { $0.name.localizedCaseInsensitiveContains(sessionSearch) }
        // Pinned chats float to the top, preserving order within each group.
        return base.filter { $0.isImportant == true } + base.filter { $0.isImportant != true }
    }

    func togglePin(_ id: String) {
        guard let i = sessions.firstIndex(where: { $0.id == id }) else { return }
        let newValue = !(sessions[i].isImportant == true)
        sessions[i].isImportant = newValue
        Task {
            do { try await api.setSessionImportant(id, important: newValue) }
            catch {
                loadError = "Pin: " + error.localizedDescription
                if let j = sessions.firstIndex(where: { $0.id == id }) {
                    sessions[j].isImportant = !newValue
                }
            }
        }
    }

    func select(_ id: String?) {
        activeTab = .chat
        guard id != selectedSessionID else { return }
        // Don't cancel an in-flight generation — let it finish in the background
        // (the sidebar shows a spinner). Only the Stop button cancels.
        // Snapshot the chat we're leaving so its editor comes back intact.
        if let cur = selectedSessionID {
            editorStateBySession[cur] = EditorSnapshot(
                openDocs: openDocs, activeDocID: activeDocID, editorVisible: editorVisible)
            if editorStateBySession.count > 12 {
                for k in editorStateBySession.keys where k != cur && k != id {
                    editorStateBySession.removeValue(forKey: k)
                    if editorStateBySession.count <= 12 { break }
                }
            }
        }
        selectedSessionID = id
        isStreaming = id.map { workingSessions.contains($0) } ?? false
        messages = []
        // Clear the bound-folder tree synchronously so we never show the chat
        // you just left's files while the new one's tree loads.
        workdirPath = nil; workdirRemote = false; treeEntries = [:]; expandedDirs = []
        // Restore this chat's editor exactly as it was left (or empty for a
        // chat we haven't opened this session).
        let snap = id.flatMap { editorStateBySession[$0] }
        openDocs = snap?.openDocs ?? []
        activeDocID = snap?.activeDocID
        editorVisible = snap?.editorVisible ?? false
        Task { await loadWorkdir() }
        guard let id else { return }
        // The composer switch mirrors the session's saved mode — the
        // sidebar hammer and the switch always agree.
        agentMode = sessions.first(where: { $0.id == id })?.mode == "agent"
        // A doc the AI edited while you were away — open it with the approval prompt.
        applyDeferredDocEdit(for: id)
        Task { await loadHistory(for: id) }
    }

    private func loadHistory(for id: String) async {
        do {
            let h = try await api.history(id)
            guard selectedSessionID == id else { return }
            applyHistory(h)
        } catch {
            if isCancellation(error) { return }
            loadError = "History: " + error.localizedDescription
        }
    }

    private func applyHistory(_ h: HistoryResponse) {
        // Picker reflects the model this chat last used
        if let m = h.model, !m.isEmpty {
            if m == appleIntelligenceID, AppleIntelligence.isAvailable {
                selectedModel = .appleIntelligence
            } else if let match = models.first(where: { $0.modelID == m }) {
                selectedModel = match
            }
        }
        var loaded: [Message] = []
        for hm in h.history {
            let atts: [Attachment] = (hm.metadata?["attachments"]?.arrayValue ?? []).compactMap { a in
                guard let aid = a["id"]?.stringValue else { return nil }
                return Attachment(
                    id: aid,
                    name: a["name"]?.stringValue ?? "file",
                    mime: a["mime"]?.stringValue ?? ""
                )
            }
            if hm.role == "assistant" {
                // Metadata is the source of truth for agent runs: the
                // backend stores tool_events + thinking there and keeps
                // content clean. Content parsing is the fallback for
                // models that narrate calls inline (DSML etc.).
                var segments: [Message] = []
                for ev in hm.metadata?["tool_events"]?.arrayValue ?? [] {
                    let tool = ev["tool"]?.stringValue ?? "tool"
                    if isObsoleteBackendTool(tool) { continue }
                    // Prose the model wrote before this tool ran — replayed in
                    // place so a reloaded chat reads in the same order it
                    // streamed, instead of every tool row then all the text.
                    if let said = ev["narration"]?.stringValue, !said.isEmpty {
                        var pre = Message(role: "assistant", kind: .text, content: said)
                        pre.isIntermediate = true
                        segments.append(pre)
                    }
                    var row = Message(role: "tool", kind: .tool, content: "")
                    row.toolName = tool
                    row.command = ev["command"]?.stringValue
                    row.toolOutput = ev["output"]?.stringValue
                    row.exitCode = ev["exit_code"]?.intValue
                    row.toolDone = true
                    segments.append(row)
                }
                segments += splitHistorySegments(hm.content)
                segments = segments.filter { $0.kind == .tool || !isDebrisContent($0.content) }
                let histModel = hm.metadata?["model"]?.stringValue ?? h.model
                for i in segments.indices where segments[i].kind == .text {
                    segments[i].modelName = histModel
                }
                // Agent-round narration (text before the final segment,
                // when tools ran) collapses like thinking.
                if segments.contains(where: { $0.kind == .tool }),
                   let lastText = segments.lastIndex(where: { $0.kind == .text }) {
                    for i in segments.indices
                    where segments[i].kind == .text && i != lastText {
                        segments[i].isIntermediate = true
                    }
                }
                if let ctx = hm.metadata?["context_percent"]?.doubleValue,
                   let last = segments.lastIndex(where: { $0.kind == .text }) {
                    segments[last].contextPercent = ctx
                    var parts: [String] = []
                    if let t = hm.metadata?["response_time"]?.doubleValue, t > 0 {
                        parts.append(String(format: "%.1fs", t))
                    }
                    if let tok = hm.metadata?["tokens_per_second"]?.doubleValue, tok > 0 {
                        parts.append(String(format: "%.0f tok/s", tok))
                    }
                    if !parts.isEmpty { segments[last].metrics = parts.joined(separator: " · ") }
                }
                if let think = hm.metadata?["thinking"]?.stringValue, !think.isEmpty,
                   let first = segments.firstIndex(where: { $0.kind == .text }) {
                    segments[first].thinking = think
                    segments[first].thinkingTime = hm.metadata?["thinking_time"]?.doubleValue
                }
                let mems = (hm.metadata?["memories_used"]?.arrayValue ?? []).compactMap {
                    $0.stringValue ?? $0["text"]?.stringValue ?? $0["content"]?.stringValue
                }
                if !mems.isEmpty, let last = segments.lastIndex(where: { $0.kind == .text }) {
                    segments[last].memoriesUsed = dedupeMemories(mems)
                }
                let plugs = (hm.metadata?["plugins_used"]?.arrayValue ?? []).compactMap { $0.stringValue }
                if !plugs.isEmpty, let last = segments.lastIndex(where: { $0.kind == .text }) {
                    segments[last].pluginsUsed = plugs
                }
                let skls = (hm.metadata?["skills_used"]?.arrayValue ?? []).compactMap { $0.stringValue }
                if !skls.isEmpty, let last = segments.lastIndex(where: { $0.kind == .text }) {
                    segments[last].skillsUsed = skls
                }
                if !atts.isEmpty {
                    if let last = segments.indices.last, segments[last].kind == .text {
                        segments[last].attachments = atts
                    } else {
                        segments.append({
                            var m = Message(role: "assistant", content: "")
                            m.attachments = atts
                            return m
                        }())
                    }
                }
                loaded += segments
            } else {
                // Compaction marker: older turns were collapsed server-side.
                // Render a pill, keep the summary text out of the chat.
                if hm.role == "system",
                   hm.metadata?["compacted"]?.boolValue == true
                    || hm.content.hasPrefix("[Conversation summary") {
                    loaded.append(Message(role: "system", kind: .compacted, content: ""))
                    continue
                }
                var msg = Message(role: hm.role, content: hm.content)
                msg.dbID = hm.metadata?["_db_id"]?.stringValue
                    ?? hm.metadata?["_db_id"]?.intValue.map(String.init)
                msg.attachments = atts
                if !msg.content.isEmpty || !atts.isEmpty { loaded.append(msg) }
            }
        }
        messages = loaded
    }

    private func dedupeMemories(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for item in items {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted { out.append(trimmed) }
        }
        return out
    }

    private func appendMemoriesUsed(_ items: [String], to index: Int) {
        messages[index].memoriesUsed = dedupeMemories(messages[index].memoriesUsed + items)
    }

    private func appendPluginsUsed(_ items: [String], to index: Int) {
        var seen = Set(messages[index].pluginsUsed)
        for it in items where !seen.contains(it) {
            messages[index].pluginsUsed.append(it); seen.insert(it)
        }
    }

    private func appendSkillsUsed(_ items: [String], to index: Int) {
        var seen = Set(messages[index].skillsUsed)
        for it in items where !seen.contains(it) {
            messages[index].skillsUsed.append(it); seen.insert(it)
        }
    }

    func newChat() {
        stopStreaming()
        AgentNav.shared.close()   // a new chat always leaves an open coding agent (selectedSessionID may already be nil)
        activeTab = .chat
        selectedSessionID = nil
        if let id = serverDefaultModelID, let choice = models.first(where: { $0.id == id }) {
            selectedModel = choice
        }
        Task { await refreshDefaultForNewChat() }
        messages = []
        openDocs = []
        activeDocID = nil
        editorVisible = false
        workdirPath = nil
        treeEntries = [:]
        expandedDirs = []
    }

    func deleteSession(_ id: String) {
        Task {
            // Removing the row before the server confirms just makes it reappear
            // on the next poll, looking like the delete was ignored.
            do { try await api.deleteSession(id) }
            catch { loadError = "Delete: " + error.localizedDescription; return }
            sessions.removeAll { $0.id == id }
            editorStateBySession.removeValue(forKey: id)
            if selectedSessionID == id { newChat() }
        }
    }

    func archiveSession(_ id: String) {
        Task {
            do { try await api.archiveSession(id) }
            catch { loadError = "Archive: " + error.localizedDescription; return }
            sessions.removeAll { $0.id == id }
            editorStateBySession.removeValue(forKey: id)
            if selectedSessionID == id { newChat() }
        }
    }

    func renameSession(_ id: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        Task {
            do {
                try await api.renameSession(id, name: trimmed)
                if let i = sessions.firstIndex(where: { $0.id == id }) {
                    sessions[i].name = trimmed
                }
            } catch {
                loadError = "Rename: " + error.localizedDescription
            }
        }
    }

    /// Existing project-folder names (for the context menu), sorted.
    var folderNames: [String] {
        Set(sessions.compactMap { name in
            name.folder.map { $0.trimmingCharacters(in: .whitespaces) }
        }.filter { !$0.isEmpty }).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Move a chat into a project folder, or out of one (empty string).
    func setFolder(_ id: String, folder: String) {
        let trimmed = folder.trimmingCharacters(in: .whitespaces)
        guard let i = sessions.firstIndex(where: { $0.id == id }) else { return }
        let previous = sessions[i].folder
        sessions[i].folder = trimmed.isEmpty ? nil : trimmed
        Task {
            do { try await api.setSessionFolder(id, folder: trimmed) }
            catch {
                loadError = "Folder: " + error.localizedDescription
                if let j = sessions.firstIndex(where: { $0.id == id }) {
                    sessions[j].folder = previous
                }
            }
        }
    }

    /// Drag-to-reorder a chat and/or move it into / out of a project folder.
    /// Optimistic: update locally and re-sort by sort_order, then persist.
    /// Pinning is applied on top in `filteredSessions`, so reordering never
    /// overrides which chats float to the top.
    func moveSession(_ id: String, toFolder folder: String?, sortOrder: Double) {
        guard let i = sessions.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = folder?.trimmingCharacters(in: .whitespaces)
        sessions[i].folder = (trimmed?.isEmpty ?? true) ? nil : trimmed
        sessions[i].sortOrder = sortOrder
        sessions.sort { ($0.sortOrder ?? 0) < ($1.sortOrder ?? 0) }
        Task {
            do { try await api.moveSession(id, folder: trimmed ?? "", sortOrder: sortOrder) }
            catch {
                loadError = "Move: " + error.localizedDescription
                await loadSessions()
            }
        }
    }

    /// Rename a project folder: re-tag every chat under the old name, then persist.
    func renameFolder(_ old: String, to new: String) {
        let n = new.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, n != old else { return }
        for i in sessions.indices where (sessions[i].folder?.trimmingCharacters(in: .whitespaces) ?? "") == old {
            sessions[i].folder = n
        }
        Task {
            do { try await api.renameFolder(old: old, new: n) }
            catch {
                loadError = "Rename folder: " + error.localizedDescription
                await loadSessions()
            }
        }
    }

    // MARK: Chat actions (title dropdown)

    var compacting = false

    /// Server-side compaction: summarizes older messages into one entry,
    /// keeps a recent tail verbatim — same endpoint the web UI uses.
    func compactChat() {
        guard let sid = selectedSessionID, !compacting else { return }
        compacting = true
        Task {
            defer { compacting = false }
            do {
                // The server answers 200 even when it declines, so the body is
                // the only signal — without this the menu item looked inert.
                let res = try await api.compactSession(sid)
                guard selectedSessionID == sid else { return }
                if res["ok"] as? Bool == false {
                    loadError = "Compact: " + ((res["error"] as? String) ?? "failed")
                    return
                }
                if res["compacted"] as? Bool == false {
                    loadError = "Nothing to compact — this chat is still short."
                    return
                }
                await loadHistory(for: sid)
                await loadSessions()
            } catch {
                loadError = "Compact: " + error.localizedDescription
            }
        }
    }

    /// Keep the server's idea of the session mode in sync with the
    /// composer switch, so the sidebar hammer is trustworthy.
    func persistChatMode() {
        lastLocalControl = Date()   // your toggle wins over the live poller
        guard let sid = selectedSessionID else { return }
        let mode = agentMode ? "agent" : "chat"
        if let i = sessions.firstIndex(where: { $0.id == sid }) {
            sessions[i].mode = mode
        }
        Task { try? await api.setSessionMode(sid, mode: mode) }
    }

    var chatTranscript: String {
        var out: [String] = []
        if let s = sessions.first(where: { $0.id == selectedSessionID }) {
            out.append("# \(s.name)\n")
        }
        for m in messages {
            switch m.kind {
            case .tool:
                out.append("> 🔧 \(m.toolName ?? "tool"): `\((m.command ?? "").prefix(200))`")
            case .text:
                out.append((m.isUser ? "**You:**" : "**JoeBro:**") + "\n\n" + m.content)
            case .compacted:
                out.append("> — earlier conversation compacted —")
            }
        }
        return out.joined(separator: "\n\n")
    }

    func copyChat() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(chatTranscript, forType: .string)
    }

    func saveChatToDocuments() {
        let name = sessions.first(where: { $0.id == selectedSessionID })?.name ?? "Chat"
        let text = chatTranscript
        Task {
            do {
                try await api.createDocument(title: name, content: text, language: "markdown")
            } catch {
                loadError = "Save: " + error.localizedDescription
            }
        }
    }

    /// Export the chat as PDF via a throwaway server document.
    func exportChatPDF() async -> URL? {
        let name = sessions.first(where: { $0.id == selectedSessionID })?.name ?? "Chat"
        let text = chatTranscript
        do {
            try await api.createDocument(title: "__pdf_export__" + name, content: text, language: "markdown")
            guard let doc = try await api.documentsLibrary(search: "__pdf_export__" + name).first else { return nil }
            let url = try await api.exportDocumentPDF(id: doc.id, title: name)
            await api.deleteDocument(id: doc.id)
            return url
        } catch {
            loadError = "PDF: " + error.localizedDescription
            return nil
        }
    }

    // MARK: Models

    func loadModels() async {
        do {
            var all = try await api.models().filter { !$0.offline }
            // Always listed (unless hidden in Settings) — availability is
            // checked at send time; it reports "not ready" transiently after boot.
            if !UserDefaults.standard.bool(forKey: "hideAppleIntelligence") {
                all.append(.appleIntelligence)
            }
            models = all
            if let prefs = try? await api.getPrefs(),
               let model = prefs["default_model"]?.stringValue,
               let endpoint = prefs["default_endpoint_id"]?.stringValue {
                let id = model + "@" + endpoint
                serverDefaultModelID = all.contains(where: { $0.id == id }) ? id : nil
            } else {
                serverDefaultModelID = nil
            }
            if selectedModel == nil {
                let savedID = UserDefaults.standard.string(forKey: "selectedModelID")
                selectedModel = all.first { $0.id == serverDefaultModelID }
                    ?? all.first { $0.id == savedID }
                    ?? all.first { $0.category == "local" }
                    ?? all.first
            }
        } catch {
            loadError = "Models: " + error.localizedDescription
        }
    }

    private func refreshDefaultForNewChat() async {
        guard let prefs = try? await api.getPrefs() else { return }
        let model = prefs["default_model"]?.stringValue ?? ""
        let endpoint = prefs["default_endpoint_id"]?.stringValue ?? ""
        let id = model + "@" + endpoint
        serverDefaultModelID = models.contains(where: { $0.id == id }) ? id : nil
        if selectedSessionID == nil, let id = serverDefaultModelID,
           let choice = models.first(where: { $0.id == id }) {
            selectedModel = choice
        }
    }

    func pick(_ model: ModelChoice) {
        lastLocalControl = Date()   // your pick wins over the live poller
        selectedModel = model
        UserDefaults.standard.set(model.id, forKey: "selectedModelID")
        // Mid-chat switches must update the SESSION, or the backend keeps
        // streaming from the old model.
        if let sid = selectedSessionID {
            if let i = sessions.firstIndex(where: { $0.id == sid }) {
                sessions[i].model = model.modelID   // sidebar shows last-used
            }
            // Apple Intelligence persists too — replies bypass the backend,
            // but the session remembers it (and the picker restores it).
            let epURL = model.isAppleIntelligence ? "apple://on-device" : model.endpointURL
            Task {
                do {
                    try await api.updateSessionModel(sid, model: model.modelID,
                                                     endpointURL: epURL,
                                                     endpointID: model.endpointID)
                } catch {
                    loadError = "Model switch: " + error.localizedDescription
                }
            }
        }
    }

    // MARK: Attachments

    /// Handles drops anywhere: file URLs and raw images (browser drags etc).
    @discardableResult
    func attachProviders(_ providers: [NSItemProvider]) -> Bool {
        var handled = false
        for p in providers {
            if p.canLoadObject(ofClass: URL.self) {
                handled = true
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let url { Task { @MainActor in self.attach(url) } }
                }
            } else if p.canLoadObject(ofClass: NSImage.self) {
                handled = true
                _ = p.loadObject(ofClass: NSImage.self) { img, _ in
                    guard let img = img as? NSImage,
                          let tiff = img.tiffRepresentation,
                          let rep = NSBitmapImageRep(data: tiff),
                          let png = rep.representation(using: .png, properties: [:]) else { return }
                    let url = FileManager.default.temporaryDirectory
                        .appendingPathComponent("dropped-\(UUID().uuidString.prefix(8)).png")
                    try? png.write(to: url)
                    Task { @MainActor in self.attach(url) }
                }
            }
        }
        return handled
    }

    func attach(_ url: URL) {
        Task {
            do {
                let f = try await api.upload(fileURL: url)
                pendingAttachments.append(f)
            } catch {
                loadError = "Upload failed: \(error.localizedDescription)"
            }
        }
    }

    @discardableResult
    func writeMacCalendarEvent(summary: String, start: Date, end: Date, allDay: Bool,
                               location: String = "", notes: String = "",
                               timeZone: TimeZone? = nil) async throws -> String {
        guard await MacCalendarBridge.shared.requestFullAccess() else {
            throw NSError(domain: "JoeBroCalendar", code: 2, userInfo: [NSLocalizedDescriptionKey: "macOS Calendar permission was not granted."])
        }
        let store = MacCalendarBridge.shared.store
        guard let calendar = store.defaultCalendarForNewEvents
                ?? store.calendars(for: .event).first(where: { $0.allowsContentModifications }) else {
            throw NSError(domain: "JoeBroCalendar", code: 3, userInfo: [NSLocalizedDescriptionKey: "No writable macOS calendar is available."])
        }
        let event = EKEvent(eventStore: store)
        event.calendar = calendar
        event.title = summary
        event.startDate = start
        event.endDate = end
        event.isAllDay = allDay
        // Pin the event's zone explicitly (start/end are absolute instants) instead of
        // inheriting whatever zone this Mac happens to be in. All-day events stay floating.
        if !allDay, let timeZone { event.timeZone = timeZone }
        if !location.isEmpty { event.location = location }
        if !notes.isEmpty { event.notes = notes }
        try store.save(event, span: .thisEvent, commit: true)
        return event.eventIdentifier ?? "macos-event"
    }

    /// Push the Mac's calendar into the backend's mirror table. The backend
    /// can't read EventKit, so without this the agent's manage_events tool only
    /// ever sees events JoeBro itself created — it could never move the rest.
    /// ponytail: fixed ±window rather than paging; ~a few hundred events is a
    /// single small POST. Widen it if you keep a decade of calendar.
    private var drainingCalendar = false

    func syncCalendarMirror() async {
        guard (try? await api.calendarStatus())?.type == "macos",
              MacCalendarBridge.shared.authorizationAllowsEvents() else { return }
        let store = EKEventStore()          // fresh store: the shared one serves stale data
        let now = Date()
        let from = Calendar.current.date(byAdding: .year, value: -1, to: now) ?? now
        let to = Calendar.current.date(byAdding: .year, value: 2, to: now) ?? now
        let df = ISO8601DateFormatter()
        let events = store.events(matching: store.predicateForEvents(withStart: from, end: to, calendars: nil))
            // ponytail: recurring series are skipped. Every occurrence shares one
            // eventIdentifier, so mirroring them would collapse the series to a
            // single row and any edit would silently hit the wrong occurrence.
            // Give occurrences a compound id and resolve them back if the agent
            // ever needs to move a repeating event.
            .filter { !$0.hasRecurrenceRules }
            .map { ev -> [String: Any] in
                ["uid": "macos:" + ev.eventIdentifier,
                 "summary": ev.title ?? "Untitled event",
                 "dtstart": df.string(from: ev.startDate),
                 "dtend": df.string(from: ev.endDate ?? ev.startDate.addingTimeInterval(3600)),
                 "all_day": ev.isAllDay,
                 "location": ev.location ?? "",
                 "description": ev.notes ?? ""]
            }
        try? await api.syncCalendarMirror(events)
    }

    /// Apply the agent's queued calendar writes (create / update / delete) to the
    /// real macOS Calendar. The backend can't touch EventKit and the agent may
    /// have run from any client (iPhone, Telegram, a task), so it queues each
    /// write at /api/calendar/pending; this drains that queue, acks what landed,
    /// and re-mirrors. Runs at launch, on a timer, and after any create_event /
    /// manage_events tool result in a Mac chat.
    func drainCalendarOps() async {
        guard !drainingCalendar else { return }
        drainingCalendar = true
        defer { drainingCalendar = false }
        guard (try? await api.calendarStatus())?.type == "macos",
              let ops = try? await api.calendarPending(ack: []), !ops.isEmpty else { return }
        guard await ensureCalendarAccess() else { return }
        let store = MacCalendarBridge.shared.store
        var ids: [String: String] = [:]      // backend placeholder uid -> EventKit id
        var acked: [String] = []
        var problems: [String] = []
        for op in ops {
            let opID = (op["id"] as? String) ?? ""
            let kind = (op["op"] as? String) ?? "update"
            let raw = (op["uid"] as? String) ?? ""
            do {
                if kind == "create" {
                    let tzName = (op["tz"] as? String) ?? ""
                    let zone: TimeZone? = tzName.isEmpty ? nil : TimeZone(identifier: tzName)
                    if !tzName.isEmpty && zone == nil {
                        // Unknown zone id: don't guess, leave it queued and tell the user.
                        problems.append("create: unknown timezone \(tzName)"); continue
                    }
                    let allDayOp = (op["all_day"] as? Bool) ?? false
                    // A time with an explicit offset is absolute. A legacy naive time is
                    // read in the op's zone, never in this Mac's current zone.
                    guard let start = parseISO((op["dtstart"] as? String) ?? "", in: zone) else {
                        problems.append("create: unreadable start time"); acked.append(opID); continue
                    }
                    if zone == nil && !allDayOp && !hasExplicitOffset((op["dtstart"] as? String) ?? "") {
                        // Naive time and no zone: ambiguous. Refuse rather than guess.
                        problems.append("create: \"\((op["summary"] as? String) ?? "event")\" has no timezone; not applied"); continue
                    }
                    let end = parseISO((op["dtend"] as? String) ?? "", in: zone) ?? start.addingTimeInterval(3600)
                    let id = try await writeMacCalendarEvent(
                        summary: (op["summary"] as? String) ?? "New event", start: start,
                        end: max(end, start), allDay: allDayOp,
                        location: (op["location"] as? String) ?? "", notes: (op["description"] as? String) ?? "",
                        timeZone: zone)
                    ids[raw] = id
                    acked.append(opID)
                    continue
                }
                let uid = ids[raw] ?? raw.replacingOccurrences(of: "macos:", with: "")
                guard let event = store.event(withIdentifier: uid) else {
                    // Stale mirror: report it, and drop the op so it can't loop forever.
                    problems.append("\(kind): event not found in macOS Calendar"); acked.append(opID); continue
                }
                if kind == "delete" {
                    try store.remove(event, span: .thisEvent, commit: true)
                } else {
                    if let s = op["summary"] as? String, !s.isEmpty { event.title = s }
                    let upZone: TimeZone? = (op["tz"] as? String).flatMap { TimeZone(identifier: $0) }
                    if let upZone, !(event.isAllDay) { event.timeZone = upZone }
                    if let d = parseISO((op["dtstart"] as? String) ?? "", in: upZone ?? event.timeZone) { event.startDate = d }
                    if let d = parseISO((op["dtend"] as? String) ?? "", in: upZone ?? event.timeZone) {
                        event.endDate = max(d, event.startDate.addingTimeInterval(60))
                    }
                    if let a = op["all_day"] as? Bool { event.isAllDay = a }
                    if let l = op["location"] as? String { event.location = l.isEmpty ? nil : l }
                    if let n = op["description"] as? String { event.notes = n.isEmpty ? nil : n }
                    try store.save(event, span: .thisEvent, commit: true)
                }
                acked.append(opID)
            } catch {
                // Leave it queued; the next drain retries.
                problems.append("\(kind) failed: \(error.localizedDescription)")
            }
        }
        if !acked.isEmpty { _ = try? await api.calendarPending(ack: acked) }
        if !problems.isEmpty { loadError = "Calendar: " + problems.joined(separator: "; ") }
        await syncCalendarMirror()
    }

    /// Show the real macOS permission prompt when access is undetermined. Only
    /// if it was previously denied (the OS won't re-prompt) do we point at
    /// System Settings.
    @discardableResult
    func ensureCalendarAccess() async -> Bool {
        if await MacCalendarBridge.shared.requestFullAccess() { return true }
        if MacCalendarBridge.shared.isDeniedOrRestricted {
            loadError = "Calendar access is turned off for JoeBro. Enable it in System Settings > Privacy & Security > Calendars."
        }
        return false
    }

    // MARK: Send / stream

    /// Run a scheduled task as a chat: creates a new session titled
    /// `[TASK] <name>` (so the sidebar shows it as such) and sends the task's
    /// prompt as the first normal user message. The explicit name means
    /// `ensureSession` won't auto-derive a title from the prompt.
    func runTask(_ task: TaskItem) {
        newChat()
        let model = selectedModel
        Task {
            do {
                let created = try await api.createSession(
                    name: "[TASK] \(task.name ?? "Task")",
                    model: model?.modelID ?? "",
                    endpointURL: model?.endpointURL ?? "",
                    endpointID: model?.endpointID ?? ""
                )
                selectedSessionID = created.id
                sessions.insert(created, at: 0)
                // selectedSessionID is set, so send() reuses this session and
                // never overwrites its `[TASK] <name>` title. Tasks ALWAYS run as
                // an agent, at the task's own permission level — never the
                // composer's current chat/permission state (which made the task's
                // permission setting pointless).
                send(task.prompt ?? "", forceAgent: true,
                     permissionOverride: task.permissionMode ?? "sandbox")
            } catch {
                loadError = "Run task: " + error.localizedDescription
            }
        }
    }

    // MARK: Deep Research (owned by the store, not the panel)

    /// Kick off a new deep-research run and watch it to completion regardless of
    /// which tab is showing.
    func startResearch(query: String, endpointID: String?, model: String?) {
        Task {
            do {
                let id = try await api.researchStart(query: query, endpointID: endpointID, model: model)
                adoptResearch(id: id, query: query)
            } catch {
                loadError = "Research start failed: \(error.localizedDescription)"
            }
        }
    }

    /// Begin watching a run (new or one the agent started) — idempotent.
    func adoptResearch(id: String, query: String) {
        guard researchRun?.id != id else { return }
        let run = ResearchRun(id: id, query: query)
        researchRun = run
        startResearchPolling(run)
    }

    func cancelResearch() {
        if let id = researchRun?.id { Task { await api.researchCancel(id: id) } }
        researchPollTask?.cancel(); researchPollTask = nil
        researchRun = nil
    }

    /// The poll lives on the store, so tab switches never touch it.
    private func startResearchPolling(_ run: ResearchRun) {
        researchPollTask?.cancel()
        let started = Date()
        researchPollTask = Task { [weak self] in
            while !Task.isCancelled {
                run.elapsed = Date().timeIntervalSince(started)
                if let status = try? await APIClient.shared.researchStatus(id: run.id) {
                    if let avg = status["avg_duration"]?.doubleValue { run.avgDuration = avg }
                    if let p = status["progress"] {
                        run.phase = p["phase"]?.stringValue ?? run.phase
                        run.message = p["message"]?.stringValue ?? run.message
                    }
                    let s = status["status"]?.stringValue ?? ""
                    if ["completed", "done", "complete", "error", "failed", "cancelled", "canceled"].contains(s) {
                        await MainActor.run {
                            self?.researchDot = true
                            self?.researchRun = nil           // clears the progress card; report now in the library
                            self?.researchPollTask = nil
                        }
                        return
                    }
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// Answer the active command-permission prompt and let the agent continue.
    func respondPermission(_ decision: String) {
        guard let p = pendingPermission else { return }
        pendingPermission = nil
        Task { await api.respondPermission(p.id, decision: decision) }
    }

    /// A doc-edit permission prompt whose target is open NOW — the tab may have
    /// been opened after the message was sent, so the backend's open_docs
    /// snapshot missed it. Answer "allow" ourselves; the edit then lands as the
    /// in-editor Apply/Reject banner. Returns true when handled.
    private func autoApproveOpenDocEdit(id: String, tool: String, command: String) -> Bool {
        guard tool.contains("document") else { return false }
        var sub = command.hasPrefix("/") ? String(command.dropFirst()) : command
        if sub.hasPrefix("./") { sub = String(sub.dropFirst(2)) }
        let base = (sub as NSString).lastPathComponent
        let lower = base.lowercased()
        if lower.hasSuffix(".doc") || lower.hasSuffix(".docx") { return false }  // rich docs keep the popup
        guard openDocs.contains(where: { $0.id != streamingDocID && !$0.richDoc &&
            ($0.id == "local-" + sub || $0.title == base) }) else { return false }
        Task { await api.respondPermission(id, decision: "allow") }
        return true
    }

    func send(_ text: String, forceAgent: Bool = false, permissionOverride: String? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !pendingAttachments.isEmpty, !isStreaming else { return }

        let atts = pendingAttachments
        pendingAttachments = []

        // Terminal access only exists in agent mode — flip the switch so the
        // toggle visibly does something instead of silently no-oping. Only for
        // interactive sends; a forced run (e.g. a task) must not mutate the
        // composer's own mode/permission.
        if permissionOverride == nil, !forceAgent,
           (allowBash || permissionMode == "full"), !agentMode { agentMode = true }
        // Effective values for THIS send: a task run forces agent + its own
        // permission; an interactive send uses the composer's current state.
        let effPermission = permissionOverride ?? permissionMode
        let effAgent = forceAgent || agentMode || allowBash || effPermission == "full"

        var userMsg = Message(role: "user", content: trimmed)
        userMsg.attachments = atts.map { Attachment(id: $0.id, name: $0.name, mime: $0.mime) }
        messages.append(userMsg)
        let turnStart = messages.count   // everything from here is this turn's output
        messages.append(Message(role: "assistant", content: "", isStreaming: true))
        isStreaming = true

        if selectedModel?.isAppleIntelligence == true {
            sendViaAppleIntelligence(trimmed)
            return
        }

        streamTask = Task {
            // Session creation is the one thing a mid-stream Stop must never
            // kill — losing it orphaned the whole chat. Shield it.
            let sid: String
            do {
                sid = try await Task { try await self.ensureSession(firstMessage: trimmed) }.value
            } catch {
                if let i = messages.indices.last, !messages[i].isUser {
                    messages[i].content = "> ⚠️ Couldn't create session: \(error.localizedDescription)"
                    messages[i].isStreaming = false
                }
                isStreaming = false
                return
            }
            var currentModel: String?
            // Keep this session's saved mode in step with how it's actually being
            // sent. A brand-new chat is created server-side as "chat", so without
            // this the sidebar hammer wouldn't appear until a mode toggle or a
            // restart reloaded the agent mode the backend set mid-stream.
            let sentMode = effAgent ? "agent" : "chat"
            if let i = sessions.firstIndex(where: { $0.id == sid }), sessions[i].mode != sentMode {
                sessions[i].mode = sentMode
                Task { try? await api.setSessionMode(sid, mode: sentMode) }
            }
            // Track this session as working so the sidebar shows a spinner, and
            // let it keep generating if the user switches to another chat.
            workingSessions.insert(sid)
            var detached = false

            // The transcript is segmented like the web UI: text → tool rows →
            // text… Each tool_start finalizes the current text segment
            // (stripping narrated tool-call JSON) and appends a tool row.
            @MainActor func currentTextIndex() -> Int {
                if let i = messages.indices.last,
                   messages[i].role == "assistant", messages[i].kind == .text {
                    return i
                }
                var m = Message(role: "assistant", content: "", isStreaming: true)
                m.modelName = currentModel
                messages.append(m)
                return messages.count - 1
            }

            var buffer = ""
            var thinkBuffer = ""
            var lastFlush = Date()
            @MainActor func flush() {
                if !thinkBuffer.isEmpty {
                    let i = currentTextIndex()
                    messages[i].thinking = (messages[i].thinking ?? "") + thinkBuffer
                    thinkBuffer = ""
                }
                if !buffer.isEmpty {
                    messages[currentTextIndex()].content += buffer
                    buffer = ""
                }
                lastFlush = Date()
            }

            @MainActor func finalizeTextSegment() {
                flush()
                guard let i = messages.indices.last,
                      messages[i].role == "assistant", messages[i].kind == .text else { return }
                messages[i].content = stripToolArtifacts(messages[i].content)
                messages[i].isStreaming = false
                if isDebrisContent(messages[i].content)
                    && (messages[i].thinking ?? "").isEmpty
                    && messages[i].webSources.isEmpty
                    && messages[i].attachments.isEmpty {
                    messages.remove(at: i)
                }
            }

            do {
                let stream = api.chatStream(
                    message: trimmed,
                    sessionID: sid,
                    agentMode: effAgent,
                    useWeb: useWeb,
                    thinking: thinkingOn ? nil : false,
                    attachmentIDs: atts.map(\.id),
                    allowBash: allowBash,
                    permissionMode: effPermission,
                    askPermission: askBeforeCommands,
                    // Send the open doc's id whenever one is genuinely open — even
                    // if the editor pane is collapsed — so the agent edits it in
                    // place instead of asking "which document?". Never send the
                    // transient "_streaming_" placeholder (the backend can't
                    // resolve it).
                    activeDocID: (activeDocID != nil && activeDocID != streamingDocID) ? activeDocID : nil,
                    // Open tabs (ids + titles) so the backend routes edits to
                    // them through the editor's Apply/Reject banner instead of
                    // the blocking permission prompt.
                    openDocIDs: openDocs.filter { $0.id != streamingDocID }
                        .flatMap { [$0.id, $0.title] },
                    model: selectedModel?.modelID,
                    endpointID: selectedModel?.endpointID,
                    endpointURL: selectedModel?.endpointURL,
                    effort: effortFor(selectedModel),
                    maxToolCalls: effAgent ? maxToolCalls : 0
                )

                for try await event in stream {
                    // If the user has switched to another chat, go headless:
                    // keep draining (so the backend finishes + persists) but stop
                    // mutating the UI, which now belongs to a different session.
                    if selectedSessionID != sid { detached = true }
                    if detached {
                        // Headless: keep draining so the backend finishes, but
                        // don't mutate another session's UI. Capture doc edits so
                        // they aren't silently applied behind your back — surface
                        // them on the origin chat for approval when you return.
                        if case .docUpdate(let id, let title, let language, let content, let version) = event {
                            queueDeferredDocEdit(session: sid, id: id, title: title,
                                                 language: language, content: content, version: version)
                        } else if case .permissionRequest(let id, let tool, let command) = event {
                            // The backend is blocking on approval (e.g. a doc edit
                            // it won't write until you say yes). Surface it even
                            // though you're on another chat — otherwise it sits
                            // unanswered and times out as a denial.
                            pendingPermission = PendingPermission(id: id, tool: tool, command: command)
                        }
                        continue
                    }
                    switch event {
                    case .delta(let d):
                        buffer += d
                        if Date().timeIntervalSince(lastFlush) > 0.15 { flush() }
                    case .thinkingDelta(let d):
                        thinkBuffer += d
                        if Date().timeIntervalSince(lastFlush) > 0.15 { flush() }
                    case .toolStart(let tool, let command):
                        if isObsoleteBackendTool(tool) { break }
                        // Round narration before a tool call is agent
                        // reasoning — collapse it like thinking.
                        if let i = messages.indices.last,
                           messages[i].role == "assistant", messages[i].kind == .text {
                            flush()
                            messages[i].isIntermediate = true
                        }
                        finalizeTextSegment()
                        var row = Message(role: "tool", kind: .tool, content: "")
                        row.toolName = tool
                        row.command = command
                        messages.append(row)
                    case .toolOutput(let tool, let output, let exitCode):
                        if isObsoleteBackendTool(tool) { break }
                        if let i = messages.lastIndex(where: { $0.kind == .tool && !$0.toolDone && $0.toolName == tool })
                            ?? messages.lastIndex(where: { $0.kind == .tool && !$0.toolDone }) {
                            messages[i].toolOutput = output
                            messages[i].exitCode = exitCode
                            messages[i].toolDone = true
                        }
                        if workdirRemote { refreshTree() }   // files the tool made show up straight away
                        // The AI's create_event tool resolves the date/time and
                        // returns the event JSON; write it into the real macOS
                        // Calendar via EventKit (backend only stores it locally).
                        if tool == "create_event", exitCode == 0 {
                            await drainCalendarOps()
                        }
                        // manage_events edits the backend's mirror and returns
                        // the changes to make for real in EventKit.
                        if tool == "manage_events", exitCode == 0 {
                            await drainCalendarOps()
                        }
                    case .permissionRequest(let id, let tool, let command):
                        if !autoApproveOpenDocEdit(id: id, tool: tool, command: command) {
                            pendingPermission = PendingPermission(id: id, tool: tool, command: command)
                        }
                    case .agentStep:
                        break
                    case .modelInfo(let m):
                        currentModel = m
                        messages[currentTextIndex()].modelName = m
                    case .metrics(let m, let ctx):
                        if let i = messages.lastIndex(where: { $0.role == "assistant" && $0.kind == .text }) {
                            messages[i].metrics = m
                            messages[i].contextPercent = ctx
                        }
                    case .webSources(let sources):
                        messages[currentTextIndex()].webSources += sources
                    case .researchStarted(let id):
                        researchDot = true
                        if !id.isEmpty { pendingResearchID = id }
                    case .memoriesUsed(let items):
                        appendMemoriesUsed(items, to: currentTextIndex())
                    case .pluginsUsed(let items):
                        appendPluginsUsed(items, to: currentTextIndex())
                    case .skillsUsed(let items):
                        appendSkillsUsed(items, to: currentTextIndex())
                    case .docStreamOpen(let title, let language):
                        handleDocStreamOpen(title: title, language: language)
                    case .docStreamDelta(let content):
                        if let i = docIndex(streamingDocID) ?? docIndex(activeDocID) {
                            openDocs[i].content = content
                        }
                    case .docUpdate(let id, let title, let language, let content, let version):
                        handleDocUpdate(id: id, title: title, language: language, content: content, version: version)
                        refreshTree()   // AI may have created/renamed files on disk
                    case .docSuggestions(let docID, let suggestions):
                        if let i = docIndex(docID) ?? docIndex(activeDocID) {
                            openDocs[i].suggestions = suggestions
                            editorVisible = true
                        }
                    case .error(let e):
                        flush()
                        messages[currentTextIndex()].content += "\n\n> ⚠️ \(e)"
                    case .done:
                        break
                    }
                }
                if !detached { finalizeTextSegment() }
            } catch is CancellationError {
                if !detached { finalizeTextSegment() }
            } catch {
                if !detached {
                    flush()
                    messages[currentTextIndex()].content += "\n\n> ⚠️ \(error.localizedDescription)"
                }
            }
            workingSessions.remove(sid)
            if !detached {
                // Close out any rows still marked streaming/running
                for i in messages.indices {
                    messages[i].isStreaming = false
                    if messages[i].kind == .tool { messages[i].toolDone = true }
                }
                for i in openDocs.indices { openDocs[i].aiWriting = false }
                // Consolidate the turn into the exact shape a history reload
                // produces (tool rows first, one text block) — otherwise what
                // you see live differs from what you see when you come back.
                normalizeTurn(from: turnStart)
                isStreaming = false
            } else if selectedSessionID == sid {
                // Came back to this chat after it finished headless — load the result.
                isStreaming = false
                await loadHistory(for: sid)
            }
            // Unstructured task: refresh survives even if this task was
            // cancelled by Stop — a cancelled refresh was how new chats
            // vanished from the sidebar.
            Task { await self.loadSessions() }
            Task { await self.resyncChatTip(sid) }   // baseline the live poller to our own turn
        }
    }

    /// Rebuild this turn's messages into canonical (reload-identical) form.
    private func normalizeTurn(from start: Int) {
        guard start < messages.count else { return }
        let turn = Array(messages[start...])
        let tools = turn.filter { $0.kind == .tool }
        let texts = turn.filter { $0.kind == .text && !$0.content.isEmpty }
        guard !texts.isEmpty || !tools.isEmpty else { return }

        // Keep stream order — prose stays where the model wrote it, between the
        // tool rows it triggered (the backend persists that narration, so a
        // reload rebuilds the same shape). Only drop empty/debris placeholders.
        var rebuilt = turn.filter { $0.kind == .tool || !isDebrisContent($0.content) }
        guard let lastText = rebuilt.lastIndex(where: { $0.kind == .text }) else {
            messages.replaceSubrange(start..., with: rebuilt)
            return
        }
        rebuilt[lastText].content = stripToolArtifacts(rebuilt[lastText].content)
        rebuilt[lastText].isIntermediate = false
        for i in rebuilt.indices where rebuilt[i].kind == .text && i != lastText {
            rebuilt[i].isIntermediate = true   // round narration collapses, like thinking
        }
        // Turn-level readouts belong on the closing message. Gather from the
        // WHOLE turn, not just the surviving text rows: the memories/plugins
        // events fire at the start and land on the first text placeholder,
        // which is empty (and dropped above) when tools come before any prose.
        rebuilt[lastText].thinking = rebuilt[lastText].thinking ?? texts.compactMap(\.thinking).first
        rebuilt[lastText].thinkingTime = rebuilt[lastText].thinkingTime ?? texts.compactMap(\.thinkingTime).first
        rebuilt[lastText].modelName = rebuilt[lastText].modelName ?? selectedModel?.modelID
        rebuilt[lastText].metrics = texts.compactMap(\.metrics).last
        rebuilt[lastText].contextPercent = texts.compactMap(\.contextPercent).last
        rebuilt[lastText].memoriesUsed = dedupeMemories(turn.flatMap(\.memoriesUsed))
        var seenPlugins = Set<String>()
        rebuilt[lastText].pluginsUsed = turn.flatMap(\.pluginsUsed).filter { seenPlugins.insert($0).inserted }
        var seenSkills = Set<String>()
        rebuilt[lastText].skillsUsed = turn.flatMap(\.skillsUsed).filter { seenSkills.insert($0).inserted }
        messages.replaceSubrange(start..., with: rebuilt)
    }

    // Reasoning-effort support — frontier models only
    var effort: String = UserDefaults.standard.string(forKey: "effort") ?? "medium"

    func supportsEffort(_ model: ModelChoice?) -> Bool {
        guard let m = model?.modelID.lowercased() else { return false }
        return ["gpt-5", "o1", "o3", "o4", "gpt-oss"].contains { m.contains($0) }
    }

    private func effortFor(_ model: ModelChoice?) -> String? {
        supportsEffort(model) ? effort : nil
    }

    private func sendViaAppleIntelligence(_ text: String) {
        streamTask = Task {
            let chatKey = selectedSessionID ?? "new"
            guard AppleIntelligence.isAvailable else {
                if let i = messages.indices.last, !messages[i].isUser {
                    messages[i].content = "> ⚠️ Apple Intelligence isn't ready (still loading after boot, or disabled in System Settings → Apple Intelligence & Siri). Try again shortly."
                    messages[i].isStreaming = false
                }
                isStreaming = false
                return
            }
            do {
                let sid = try await ensureSession(firstMessage: text)
                var buffer = ""
                var lastFlush = Date()
                for try await cumulative in AppleIntelligence.stream(chatID: chatKey, prompt: text, history: messages) {
                    buffer = cumulative
                    if Date().timeIntervalSince(lastFlush) > 0.08 {
                        if let i = messages.indices.last, !messages[i].isUser {
                            messages[i].content = buffer
                            messages[i].modelName = "Apple Intelligence"
                        }
                        lastFlush = Date()
                    }
                }
                if let i = messages.indices.last, !messages[i].isUser {
                    messages[i].content = buffer
                    messages[i].modelName = "Apple Intelligence"
                    messages[i].isStreaming = false
                }
                // Persist both turns locally so the transcript stays unified
                await api.appendMessage(sessionID: sid, role: "user", content: text)
                await api.appendMessage(sessionID: sid, role: "assistant", content: buffer,
                                        metadata: ["model": "Apple Intelligence (on-device)"])
            } catch {
                if let i = messages.indices.last, !messages[i].isUser {
                    messages[i].content += "\n\n> ⚠️ Apple Intelligence: \(error.localizedDescription)"
                    messages[i].isStreaming = false
                }
            }
            isStreaming = false
        }
    }

    func resend(_ message: Message) {
        guard !isStreaming else { return }
        send(message.content)
    }

    /// Remove a sent message from the conversation (server + local).
    func unsend(_ message: Message) {
        // Remove from the UI immediately — the server delete reconciles after.
        messages.removeAll { $0.id == message.id }
        guard let sid = selectedSessionID else { return }
        Task {
            var dbID = message.dbID
            if dbID == nil {
                // Freshly-sent messages don't know their server id yet —
                // look it up by matching the latest history row.
                if let h = try? await api.history(sid) {
                    dbID = h.history.last(where: {
                        $0.role == message.role && $0.content == message.content
                    })?.metadata?["_db_id"]?.stringValue
                }
            }
            if let dbID {
                try? await api.deleteMessages(sessionID: sid, ids: [dbID])
            }
        }
    }

    func stopStreaming() {
        guard isStreaming, !stopPending else { return }
        if selectedModel?.isAppleIntelligence == true {
            streamTask?.cancel()
            mutateLast { $0.isStreaming = false }
            isStreaming = false
            return
        }
        guard let sid = selectedSessionID else { return }
        stopPending = true
        Task {
            defer { stopPending = false }
            do {
                // Keep consuming the partial reply until the server closes the
                // cancelled turn. Disconnecting first can lose its final state.
                try await api.stopStream(sessionID: sid)
                await self.loadSessions()
            } catch { loadError = "Could not stop JoeBro: " + error.localizedDescription }
        }
    }

    private func ensureSession(firstMessage: String) async throws -> String {
        if let sid = selectedSessionID { return sid }
        let model = selectedModel
        let name = String(firstMessage.prefix(48))
        let created = try await api.createSession(
            name: name.isEmpty ? "New Chat" : name,
            model: model?.modelID ?? "",
            endpointURL: model?.endpointURL ?? "",
            endpointID: model?.endpointID ?? ""
        )
        selectedSessionID = created.id
        sessions.insert(created, at: 0)
        return created.id
    }

    private func mutateLast(_ change: (inout Message) -> Void) {
        guard let i = messages.indices.last, !messages[i].isUser else { return }
        change(&messages[i])
    }

    // MARK: Editor pane (co-editing)

    private let streamingDocID = "_streaming_"

    struct EditorSnapshot { var openDocs: [EditorDoc]; var activeDocID: String?; var editorVisible: Bool }
    struct DeferredDocEdit { var id: String; var title: String; var language: String; var content: String; var version: Int? }

    /// A doc the AI edited while you were on another chat. Don't touch the live
    /// (now different) session's UI — queue it and flag a dot on the origin chat.
    private func queueDeferredDocEdit(session: String, id: String, title: String,
                                      language: String?, content: String, version: Int?) {
        // With approval off the server's saved copy is authoritative and the doc
        // just reloads fresh on open; only the approval-gated case needs deferring.
        guard requireDocApproval else { return }
        deferredDocEdits[session] = DeferredDocEdit(
            id: id, title: title, language: language ?? "markdown", content: content, version: version)
        docAlertSessions.insert(session)
    }

    /// On returning to a chat, show the doc the AI edited while you were away.
    /// If the tab is still open, handleDocUpdate re-applies the approval rule —
    /// with approval on it lands as the pending Apply/Reject diff banner.
    private func applyDeferredDocEdit(for session: String) {
        docAlertSessions.remove(session)
        guard let edit = deferredDocEdits.removeValue(forKey: session) else { return }
        openDocs.removeAll { $0.id == streamingDocID }   // drop any stale placeholder
        if matchOpenDoc(id: edit.id, title: edit.title) != nil {
            // Still open from when you left — update it in place.
            handleDocUpdate(id: edit.id, title: edit.title, language: edit.language,
                            content: edit.content, version: edit.version)
        } else {
            // Closed — open the saved version so you can see what changed.
            Task {
                do {
                    let d: DocDetail = try await api.getJSON("api/document/\(edit.id)")
                    guard selectedSessionID == session else { return }
                    openDoc(d)
                    activeDocID = edit.id
                    editorVisible = true
                } catch { loadError = "Open document: " + error.localizedDescription }
            }
        }
    }

    func docIndex(_ id: String?) -> Int? {
        guard let id else { return nil }
        return openDocs.firstIndex { $0.id == id }
    }

    func openDoc(_ d: DocDetail) {
        if let i = docIndex(d.id) {
            // Re-clicking an open file focuses its tab; never clobber
            // unsaved local edits with the server copy.
            if !openDocs[i].dirty, let fresh = d.currentContent {
                openDocs[i].content = fresh
            }
        } else {
            openDocs.append(EditorDoc(
                id: d.id,
                title: d.title ?? "Untitled",
                language: d.language ?? Self.languageFromTitle(d.title) ?? "markdown",
                content: d.currentContent ?? "",
                version: d.versionCount ?? 1))
        }
        activeDocID = d.id
        editorVisible = true
    }

    /// Filename-extension → language, for docs the server didn't classify.
    /// Image types that open in the editor pane (like PDFs) rather than Quick Look.
    static let imageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "bmp", "tiff", "tif"]

    static func languageFromTitle(_ title: String?) -> String? {
        guard let ext = (title as NSString?)?.pathExtension.lowercased(), !ext.isEmpty else { return nil }
        let map: [String: String] = [
            "svg": "svg", "py": "python", "js": "javascript", "ts": "typescript",
            "swift": "swift", "html": "html", "htm": "html", "css": "css",
            "json": "json", "sh": "shell", "zsh": "shell", "yaml": "yaml",
            "yml": "yaml", "xml": "xml", "md": "markdown", "markdown": "markdown",
            "txt": "text", "eml": "email", "csv": "csv", "toml": "toml",
            "rs": "rust", "go": "go", "c": "c", "cpp": "cpp", "h": "c",
        ]
        return map[ext]
    }

    func closeDoc(_ id: String) {
        if let i = docIndex(id), openDocs[i].dirty, openDocs[i].id != streamingDocID,
           openDocs[i].localFileURL == nil {
            // Auto-save dirty docs on close — never silently drop edits.
            // saveDoc routes .docx through the converter and .md to disk.
            saveDoc(id)
        }
        openDocs.removeAll { $0.id == id }
        if activeDocID == id { activeDocID = openDocs.last?.id }
        if openDocs.isEmpty { editorVisible = false }
    }

    func saveDoc(_ id: String) {
        guard let i = docIndex(id), openDocs[i].id != streamingDocID else { return }
        let doc = openDocs[i]
        // Rich .doc/.docx tabs persist themselves from the NSTextView (preserving
        // formatting); the String content path would clobber that.
        if doc.richDoc { return }
        if let apkgURL = doc.apkgURL {
            // .apkg-backed deck: content is Q/A text — convert and write the deck.
            Task {
                do {
                    let name = (doc.title as NSString).deletingPathExtension
                    let data = try await api.textToAPKG(doc.content, deckName: name)
                    try data.write(to: apkgURL)
                    if let j = docIndex(id) { openDocs[j].dirty = false }
                } catch {
                    loadError = "Save \(doc.title): " + error.localizedDescription
                }
            }
            return
        }
        if let xlsxURL = doc.xlsxURL {
            // .xlsx-backed grid: content is CSV — convert and write the workbook
            // to the local file. (Must precede the local-/remote save branches.)
            Task {
                do {
                    let data = try await api.csvToXLSX(doc.content)
                    try data.write(to: xlsxURL)
                    if let j = docIndex(id) { openDocs[j].dirty = false }
                } catch {
                    loadError = "Save \(doc.title): " + error.localizedDescription
                }
            }
            return
        }
        if let sub = doc.remoteSub, let sid = doc.remoteSession {
            // File on a remote (Pi) bound folder — save through the backend.
            Task {
                do {
                    try await api.saveWorkdirFile(sid: sid, sub: sub, content: doc.content)
                    if let j = docIndex(id) { openDocs[j].dirty = false }
                } catch {
                    loadError = "Save \(doc.title): " + error.localizedDescription
                }
            }
            return
        }
        // A bound-folder file whose remote linkage was dropped — e.g. the AI
        // created/edited it, so it arrived via handleDocUpdate (id "local-<sub>")
        // without remoteSub. Save it back through the workdir bridge, NOT the
        // documents table (which 404s "doc not found").
        if doc.localPath == nil, doc.id.hasPrefix("local-"),
           let sid = doc.remoteSession ?? selectedSessionID {
            let sub = String(doc.id.dropFirst("local-".count))
            Task {
                do {
                    try await api.saveWorkdirFile(sid: sid, sub: sub, content: doc.content)
                    if let j = docIndex(id) { openDocs[j].dirty = false }
                } catch {
                    loadError = "Save \(doc.title): " + error.localizedDescription
                }
            }
            return
        }
        if let path = doc.localPath {
            // Bound-folder file: write straight to disk, no backend hop.
            do {
                try doc.content.write(toFile: path, atomically: true, encoding: .utf8)
                openDocs[i].dirty = false
            } catch {
                loadError = "Save \(doc.title): " + error.localizedDescription
            }
            return
        }
        Task {
            do {
                try await api.updateDocument(id: doc.id, content: doc.content)
                if let j = docIndex(id) { openDocs[j].dirty = false }
            } catch {
                loadError = "Save: " + error.localizedDescription
            }
        }
    }

    /// Push a natively-edited remote .doc/.docx back to its Pi bound folder.
    /// The rich editor saves to a local temp file; without this round-trip the
    /// re-serialized bytes would never reach the Pi (work-loss).
    func pushRemoteDocxBody(docID: String) {
        guard let i = docIndex(docID), openDocs[i].richDoc,
              let sub = openDocs[i].remoteSub, let sid = openDocs[i].remoteSession,
              let url = openDocs[i].localFileURL,
              let data = try? Data(contentsOf: url) else { return }
        let title = openDocs[i].title
        Task {
            do {
                try await api.saveWorkdirRaw(sid: sid, sub: sub, data: data)
                if let j = docIndex(docID) { openDocs[j].dirty = false }
            } catch {
                loadError = "Save \(title): " + error.localizedDescription
            }
        }
    }

    func saveDocxExtra(docID: String, region: String, content: String) {
        guard let i = docIndex(docID),
              let sid = selectedSessionID,
              openDocs[i].richDoc,
              openDocs[i].title.lowercased().hasSuffix(".docx"),
              docID.hasPrefix("local-") else { return }
        let sub = String(docID.dropFirst("local-".count))
        Task {
            do {
                try await api.updateDocxExtra(sid: sid, sub: sub, region: region, content: content)
                if let j = docIndex(docID) {
                    if region == "header" {
                        openDocs[j].docHeader = content
                    } else if region == "footer" {
                        openDocs[j].docFooter = content
                    } else if region == "footnotes" {
                        openDocs[j].docFootnotes = content
                    }
                    openDocs[j].dirty = false
                }
            } catch {
                loadError = "Save \(region): " + error.localizedDescription
            }
        }
    }

    /// Debounced autosave — fires ~1.2s after the last keystroke.
    /// Never fires while the agent is streaming: the AI edits the doc
    /// server-side mid-run, and an autosave of our tab's copy would
    /// overwrite those edits with stale content (proven work-loss).
    func scheduleAutosave(_ id: String) {
        autosaveTask?.cancel()
        autosaveTask = Task {
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            guard let i = docIndex(id), openDocs[i].dirty else { return }
            if openDocs[i].aiWriting || isStreaming {
                // Busy (AI writing / turn streaming): retry rather than drop, or
                // the doc stays dirty with "Saving…" stuck until the next keystroke.
                scheduleAutosave(id)
                return
            }
            saveDoc(id)
        }
    }

    /// Approve or reject a pending AI rewrite of an open document.
    func resolvePendingAIEdit(docID: String, accept: Bool) {
        guard let i = docIndex(docID), let pending = openDocs[i].pendingAIContent else { return }
        if accept {
            openDocs[i].content = pending
            openDocs[i].dirty = false       // server already has this version
        } else {
            openDocs[i].dirty = true
            saveDoc(docID)                  // push our version back over the AI's
        }
        openDocs[i].pendingAIContent = nil
    }

    /// Accept applies find→replace and saves; dismiss just drops the chip.
    func resolveSuggestion(docID: String, suggestion: DocSuggestion, accept: Bool) {
        guard let i = docIndex(docID) else { return }
        if accept {
            openDocs[i].content = openDocs[i].content.replacingOccurrences(
                of: suggestion.find, with: suggestion.replace)
            openDocs[i].dirty = true
            saveDoc(docID)
        }
        openDocs[i].suggestions.removeAll { $0.id == suggestion.id }
    }

    private func handleDocStreamOpen(title: String, language: String) {
        if let i = docIndex(streamingDocID) {
            openDocs[i].title = title.isEmpty ? openDocs[i].title : title
            openDocs[i].language = language.isEmpty ? openDocs[i].language : language
            openDocs[i].content = ""
            openDocs[i].aiWriting = true
        } else {
            var d = EditorDoc(id: streamingDocID,
                              title: title.isEmpty ? "Writing…" : title,
                              language: language.isEmpty ? "markdown" : language,
                              content: "")
            d.aiWriting = true
            openDocs.append(d)
        }
        activeDocID = streamingDocID
        editorVisible = true
    }

    /// Find the open tab an AI doc edit refers to. Match by exact id, then exact
    /// title, then FILENAME (so a path-prefix or id-scheme difference between the
    /// tool call and how the tab was opened still updates the right doc instead
    /// of silently appending a hidden duplicate).
    private func matchOpenDoc(id: String, title: String) -> Int? {
        if let i = docIndex(id) { return i }
        if !title.isEmpty, let i = openDocs.firstIndex(where: { $0.title == title }) { return i }
        let base = ((id.hasPrefix("local-") ? String(id.dropFirst(6)) : id) as NSString).lastPathComponent
        let titleBase = (title as NSString).lastPathComponent
        return openDocs.firstIndex(where: { d in
            let db = (d.title as NSString).lastPathComponent
            return !db.isEmpty && (db == base || (!titleBase.isEmpty && db == titleBase))
        })
    }

    private func handleDocUpdate(id: String, title: String, language: String?, content: String, version: Int?) {
        // Migrate the streaming temp tab to its real identity, or update an
        // already-open tab (the AI edited the doc you're looking at).
        if let i = docIndex(streamingDocID) {
            openDocs[i].id = id
            if !title.isEmpty { openDocs[i].title = title }
            if let language { openDocs[i].language = language }
            // The streaming placeholder was a plain text tab — adopt the real
            // file type or an AI-created deck/sheet renders as raw text.
            let lower = openDocs[i].title.lowercased()
            openDocs[i].flashcards = lower.hasSuffix(".apkg")
            openDocs[i].spreadsheet = lower.hasSuffix(".csv") || lower.hasSuffix(".xlsx")
            openDocs[i].content = content
            openDocs[i].version = version ?? openDocs[i].version
            openDocs[i].aiWriting = false
            openDocs[i].dirty = false
            if activeDocID == streamingDocID { activeDocID = id }
        } else if let i = matchOpenDoc(id: id, title: title) {
            openDocs[i].id = id
            if openDocs[i].richDoc {
                // The rich .doc/.docx editor reads from disk; the server already
                // wrote the file (popup-gated when approval is on), so force it
                // to re-read and show the AI's edit.
                openDocs[i].reloadNonce += 1
            } else if requireDocApproval, openDocs[i].content != content {
                // Approval on: hold the AI's version as pending — the editor
                // shows the Apply/Reject diff banner. Apply adopts the server's
                // write; Reject saves your buffer back over it.
                openDocs[i].pendingAIContent = content
            } else {
                // Approval off (or no change): apply straight to the doc's
                // content (re-renders in edit OR preview mode, so the agent can
                // update a doc you're only viewing).
                openDocs[i].content = content
                openDocs[i].pendingAIContent = nil
                openDocs[i].dirty = false
            }
            openDocs[i].version = version ?? openDocs[i].version
            openDocs[i].aiWriting = false
        } else {
            var d = EditorDoc(
                id: id, title: title.isEmpty ? "Untitled" : title,
                language: language ?? "markdown", content: content,
                version: version ?? 1)
            let lower = d.title.lowercased()
            d.spreadsheet = lower.hasSuffix(".csv") || lower.hasSuffix(".xlsx")
            d.flashcards = lower.hasSuffix(".apkg")
            openDocs.append(d)
        }
        activeDocID = id
        editorVisible = true
    }

    // MARK: Bound folder (workdir) tree — native FileManager.
    //
    // Folder binding is still explicit even though the production app is not
    // app-sandboxed: the picker chooses the workdir and the agent permission
    // mode controls whether file tools stay inside it.

    private var workdirAccessURL: URL?   // held open while a folder is bound

    /// New files show in the sidebar straight away: FSEvents for local folders;
    /// remote folders refresh after each tool call (see toolOutput).
    private func rewatchWorkdir() {
        workdirWatcher = nil
        guard let path = workdirPath else { return }
        workdirWatcher = WorkdirWatcher(path: path) { [weak self] in
            MainActor.assumeIsolated { if self?.workdirRemote == false { self?.refreshTree() } }
        }
    }

    /// Persist a security-scoped bookmark so access survives relaunches.
    func saveWorkdirBookmark(for url: URL) {
        var bookmarks = UserDefaults.standard.dictionary(forKey: "workdirBookmarks") as? [String: Data] ?? [:]
        bookmarks[url.path] = try? url.bookmarkData(options: .withSecurityScope)
        UserDefaults.standard.set(bookmarks, forKey: "workdirBookmarks")
    }

    private func startWorkdirAccess(_ path: String) {
        stopWorkdirAccess()
        var bookmarks = UserDefaults.standard.dictionary(forKey: "workdirBookmarks") as? [String: Data] ?? [:]
        guard let data = bookmarks[path] else { return }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope,
                                 relativeTo: nil, bookmarkDataIsStale: &stale),
              url.startAccessingSecurityScopedResource() else { return }
        workdirAccessURL = url
        if stale, let fresh = try? url.bookmarkData(options: .withSecurityScope) {
            bookmarks[path] = fresh
            UserDefaults.standard.set(bookmarks, forKey: "workdirBookmarks")
        }
    }

    private func stopWorkdirAccess() {
        workdirAccessURL?.stopAccessingSecurityScopedResource()
        workdirAccessURL = nil
    }

    /// Jailed URL inside the bound folder — nil if sub escapes it.
    private func workdirURL(_ sub: String = "") -> URL? {
        guard let root = workdirPath else { return nil }
        let rootURL = URL(fileURLWithPath: root)
        guard !sub.isEmpty else { return rootURL }
        let target = rootURL.appendingPathComponent(sub).standardizedFileURL
        guard target.path == rootURL.path || target.path.hasPrefix(rootURL.path + "/") else { return nil }
        return target
    }

    private func listEntries(_ sub: String) -> [WorkdirEntry] {
        guard let dir = workdirURL(sub) else { return [] }
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: [.skipsHiddenFiles])) ?? []
        return urls.map { u in
            let vals = try? u.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            return WorkdirEntry(name: u.lastPathComponent,
                                type: vals?.isDirectory == true ? "dir" : "file",
                                size: vals?.fileSize)
        }
    }

    func loadWorkdir() async {
        stopWorkdirAccess()
        workdirPath = nil
        workdirRemote = false
        treeEntries = [:]
        expandedDirs = []
        guard let sid = selectedSessionID else { return }
        let path = try? await api.sessionWorkdir(sid: sid)
        // The session may have changed while we awaited — never apply a stale
        // chat's folder over the one now selected (last-write-wins was showing
        // the previous chat's files).
        guard selectedSessionID == sid else { return }
        workdirPath = path
        if let path {
            // If the bound folder isn't on this Mac (e.g. a Pi/Nextcloud path),
            // list it through the backend instead of local FileManager.
            workdirRemote = !FileManager.default.fileExists(atPath: path)
            if workdirRemote {
                let entries = (try? await api.workdirList(sid: sid, sub: "")) ?? []
                guard selectedSessionID == sid else { return }
                treeEntries[""] = entries
            } else {
                startWorkdirAccess(path)
                treeEntries[""] = listEntries("")
            }
        }
    }

    /// Entries for a sub-path — backend for remote folders, local FS otherwise.
    private func fetchEntries(_ sub: String) async -> [WorkdirEntry] {
        if workdirRemote {
            guard let sid = selectedSessionID else { return [] }
            return (try? await api.workdirList(sid: sid, sub: sub)) ?? []
        }
        return listEntries(sub)
    }

    func bindWorkdir(_ path: String, device: String? = nil) async throws {
        // Fresh chat: create the session now so there's something to bind.
        let sid: String
        if let existing = selectedSessionID {
            sid = existing
        } else {
            sid = try await ensureSession(firstMessage: "New Chat")
            Task { await self.loadSessions() }
        }
        try await api.bindWorkdir(sid: sid, path: path, device: device)
        await loadWorkdir()
    }

    func toggleDir(_ sub: String) {
        if expandedDirs.contains(sub) {
            expandedDirs.remove(sub)
            return
        }
        expandedDirs.insert(sub)
        if treeEntries[sub] == nil {
            if workdirRemote {
                Task { treeEntries[sub] = await fetchEntries(sub) }
            } else {
                treeEntries[sub] = listEntries(sub)
            }
        }
    }

    func refreshTree() {
        if workdirRemote {
            let subs = [""] + Array(expandedDirs)
            Task { for sub in subs { treeEntries[sub] = await fetchEntries(sub) } }
        } else {
            treeEntries[""] = listEntries("")
            for sub in expandedDirs {
                treeEntries[sub] = listEntries(sub)
            }
        }
    }

    /// Open a file from the bound folder in the editor pane. Text files
    /// keep their on-disk path so saves write straight back to the file.
    func openWorkdirFile(sub: String) {
        if workdirRemote { openRemoteWorkdirFile(sub: sub); return }
        guard let url = workdirURL(sub) else { return }
        let ext = url.pathExtension.lowercased()
        let name = url.lastPathComponent
        // Word files open in the native rich-text editor — rendered, edited,
        // and saved as real .doc/.docx (NSAttributedString does the I/O).
        if ext == "doc" || ext == "docx" {
            let id = "local-" + sub
            if let i = docIndex(id) {
                activeDocID = id
                editorVisible = true
                _ = i
                loadDocxExtrasIfNeeded(id: id, sub: sub, ext: ext)
                return
            }
            var d = EditorDoc(id: id, title: name, language: ext, content: "")
            d.localFileURL = url
            d.richDoc = true
            openDocs.append(d)
            activeDocID = id
            editorVisible = true
            loadDocxExtrasIfNeeded(id: id, sub: sub, ext: ext)
            return
        }
        // Spreadsheets open in the grid editor. CSV is text (saves to disk
        // directly); .xlsx round-trips through the backend converter, with
        // content held as CSV either way.
        if ext == "csv" || ext == "xlsx" {
            let id = "local-" + sub
            if docIndex(id) != nil {
                activeDocID = id
                editorVisible = true
                return
            }
            guard let data = FileManager.default.contents(atPath: url.path) else {
                loadError = "Open \(name): file could not be read"
                return
            }
            if ext == "csv" {
                var d = EditorDoc(id: id, title: name, language: "csv",
                                  content: String(decoding: data, as: UTF8.self))
                d.localPath = url.path
                d.spreadsheet = true
                openDocs.append(d)
                activeDocID = id
                editorVisible = true
            } else {
                Task {
                    do {
                        let csv = try await api.xlsxToCSV(data)
                        guard docIndex(id) == nil else { activeDocID = id; editorVisible = true; return }
                        var d = EditorDoc(id: id, title: name, language: "csv", content: csv)
                        d.xlsxURL = url
                        d.spreadsheet = true
                        openDocs.append(d)
                        activeDocID = id
                        editorVisible = true
                    } catch {
                        loadError = "Open \(name): " + error.localizedDescription
                    }
                }
            }
            return
        }
        if ext == "apkg" {
            // Flashcard decks round-trip through the backend converter, with
            // content held as Q/A text.
            let id = "local-" + sub
            if docIndex(id) != nil {
                activeDocID = id
                editorVisible = true
                return
            }
            guard let data = FileManager.default.contents(atPath: url.path) else {
                loadError = "Open \(name): file could not be read"
                return
            }
            Task {
                do {
                    let text = try await api.apkgToText(data)
                    guard docIndex(id) == nil else { activeDocID = id; editorVisible = true; return }
                    var d = EditorDoc(id: id, title: name, language: "flashcards", content: text)
                    d.apkgURL = url
                    d.flashcards = true
                    openDocs.append(d)
                    activeDocID = id
                    editorVisible = true
                } catch {
                    loadError = "Open \(name): " + error.localizedDescription
                }
            }
            return
        }
        let binary = ["mp4", "mov", "zip", "pptx", "key", "numbers", "pages"].contains(ext)
        if ext == "pdf" {
            // PDFs live in the editor pane next to the chat, like docs
            let id = "pdf-" + sub
            if docIndex(id) == nil {
                var d = EditorDoc(id: id, title: name, language: "pdf", content: "")
                d.localFileURL = url
                openDocs.append(d)
            }
            activeDocID = id
            editorVisible = true
            return
        }
        if Self.imageExts.contains(ext) {
            // Images open in the editor pane too, same as PDFs.
            let id = "img-" + sub
            if docIndex(id) == nil {
                var d = EditorDoc(id: id, title: name, language: "image", content: "")
                d.localFileURL = url
                openDocs.append(d)
            }
            activeDocID = id
            editorVisible = true
            return
        }
        if binary {
            quickLookURL = url
            return
        }
        guard let data = FileManager.default.contents(atPath: url.path) else {
            loadError = "Open \(name): file could not be read"
            return
        }
        if data.count > 2_000_000 || data.prefix(8192).contains(0) {
            quickLookURL = url   // too large / binary for the editor
            return
        }
        let id = "local-" + sub
        if let i = docIndex(id) {
            // Re-clicking focuses the tab; never clobber unsaved edits.
            if !openDocs[i].dirty {
                openDocs[i].content = String(decoding: data, as: UTF8.self)
            }
        } else {
            var d = EditorDoc(id: id, title: name,
                              language: Self.languageFromTitle(name) ?? "markdown",
                              content: String(decoding: data, as: UTF8.self))
            d.localPath = url.path
            openDocs.append(d)
        }
        activeDocID = id
        editorVisible = true
    }

    /// Open a file from a remote (Pi) bound folder via the backend. Text files
    /// open editable (saves round-trip through the backend); PDFs/images/Word
    /// download to a temp file and open there.
    private func openRemoteWorkdirFile(sub: String) {
        guard let sid = selectedSessionID else { return }
        let name = (sub as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension.lowercased()
        let id = "local-" + sub
        // Re-clicking any already-open tab (text, pdf or image) just focuses it.
        for existing in [id, "img-" + sub, "pdf-" + sub] where docIndex(existing) != nil {
            activeDocID = existing; editorVisible = true; return
        }

        let binary = ["png", "jpg", "jpeg", "webp", "gif", "heic", "mp4", "mov",
                      "zip", "xlsx", "pptx", "key", "numbers", "pages", "pdf", "doc", "docx"].contains(ext)
        Task {
            if binary {
                // Pull the bytes down and open the local copy (PDF/image/Word).
                guard let tmp = try? await api.downloadWorkdirFile(sid: sid, sub: sub, filename: name) else {
                    loadError = "Open \(name): could not download from the Pi"; return
                }
                if ext == "pdf" || ext == "doc" || ext == "docx" {
                    var d = EditorDoc(id: id, title: name, language: ext == "pdf" ? "pdf" : ext, content: "")
                    d.localFileURL = tmp
                    d.richDoc = (ext == "doc" || ext == "docx")
                    // Word docs edit in a local temp; remember the Pi origin so the
                    // re-serialized bytes get pushed back (see pushRemoteDocxBody).
                    if d.richDoc { d.remoteSub = sub; d.remoteSession = sid }
                    openDocs.append(d); activeDocID = id; editorVisible = true
                    if d.richDoc { loadDocxExtrasIfNeeded(id: id, sub: sub, ext: ext) }
                } else if Self.imageExts.contains(ext) {
                    // Images open in the editor pane, same as PDFs.
                    let imgID = "img-" + sub
                    var d = EditorDoc(id: imgID, title: name, language: "image", content: "")
                    d.localFileURL = tmp
                    openDocs.append(d); activeDocID = imgID; editorVisible = true
                } else {
                    quickLookURL = tmp
                }
                return
            }
            do {
                let doc = try await api.openWorkdirFile(sid: sid, sub: sub)
                var d = EditorDoc(id: id, title: name,
                                  language: Self.languageFromTitle(name) ?? "markdown",
                                  content: doc.currentContent ?? "")
                d.remoteSub = sub
                d.remoteSession = sid
                d.flashcards = ext == "apkg"   // saves round-trip via write_doc_text
                openDocs.append(d); activeDocID = id; editorVisible = true
            } catch {
                loadError = "Open \(name): " + error.localizedDescription
            }
        }
    }

    private func loadDocxExtrasIfNeeded(id: String, sub: String, ext: String) {
        guard ext == "docx", let sid = selectedSessionID else { return }
        Task {
            if let extras = try? await api.docxExtras(sid: sid, sub: sub),
               let j = docIndex(id) {
                openDocs[j].docHeader = extras.header.isEmpty ? nil : extras.header
                openDocs[j].docFooter = extras.footer.isEmpty ? nil : extras.footer
                openDocs[j].docFootnotes = extras.footnotes.isEmpty ? nil : extras.footnotes
            }
        }
    }

    /// Delete a file in the bound folder (right-click in Files).
    func deleteWorkdirFile(sub: String) {
        let name = (sub as NSString).lastPathComponent
        // Close any editor tab mirroring the dead file.
        let closeTab = {
            if let i = self.openDocs.firstIndex(where: { $0.title == name }) {
                let id = self.openDocs[i].id
                self.openDocs.remove(at: i)
                if self.activeDocID == id { self.activeDocID = self.openDocs.last?.id }
                if self.openDocs.isEmpty { self.editorVisible = false }
            }
        }
        if workdirRemote {
            // File on the Pi/another host — delete via the backend.
            guard let sid = selectedSessionID else { return }
            Task {
                do {
                    try await api.deleteWorkdirFile(sid: sid, sub: sub)
                    closeTab()
                    refreshTree()
                } catch {
                    loadError = "Delete \(name): " + error.localizedDescription
                }
            }
            return
        }
        guard let url = workdirURL(sub) else { return }
        do {
            try FileManager.default.removeItem(at: url)
            closeTab()
            refreshTree()
        } catch {
            loadError = "Delete \(name): " + error.localizedDescription
        }
    }

    /// Rename a file or folder in the bound folder (right-click in Files).
    func renameWorkdirFile(sub: String, newName: String) {
        let oldName = (sub as NSString).lastPathComponent
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != oldName, !trimmed.contains("/") else { return }
        // Close any editor tab mirroring the renamed file so a later save can't
        // write to the stale path (reopen it under the new name).
        let closeTab = {
            if let i = self.openDocs.firstIndex(where: { $0.title == oldName }) {
                let id = self.openDocs[i].id
                self.openDocs.remove(at: i)
                if self.activeDocID == id { self.activeDocID = self.openDocs.last?.id }
                if self.openDocs.isEmpty { self.editorVisible = false }
            }
        }
        if workdirRemote {
            guard let sid = selectedSessionID else { return }
            Task {
                do {
                    try await api.renameWorkdirFile(sid: sid, sub: sub, newName: trimmed)
                    closeTab(); refreshTree()
                } catch {
                    loadError = "Rename \(oldName): " + error.localizedDescription
                }
            }
            return
        }
        guard let url = workdirURL(sub) else { return }
        let dst = url.deletingLastPathComponent().appendingPathComponent(trimmed)
        do {
            try FileManager.default.moveItem(at: url, to: dst)
            closeTab(); refreshTree()
        } catch {
            loadError = "Rename \(oldName): " + error.localizedDescription
        }
    }

    /// Open a library document from a [title](#document-<id>) chat anchor.
    func openDocumentByID(_ id: String) {
        Task {
            do {
                let d: DocDetail = try await api.getJSON("api/document/\(id)")
                openDoc(d)
            } catch {
                loadError = "Open document: " + error.localizedDescription
            }
        }
    }

    // MARK: Wallpaper

    func setWallpaper(from source: URL) {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("JoeBro", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Timestamped name: rewriting one fixed path meant the image cache
        // never busted and a new wallpaper only showed after relaunch.
        if let old = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for f in old where f.lastPathComponent.hasPrefix("wallpaper") {
                try? FileManager.default.removeItem(at: f)
            }
        }
        let dest = dir.appendingPathComponent(
            "wallpaper-\(Int(Date().timeIntervalSince1970))."
            + (source.pathExtension.isEmpty ? "jpg" : source.pathExtension))
        do {
            try FileManager.default.copyItem(at: source, to: dest)
            wallpaperURL = dest
        } catch {
            loadError = "Couldn't set wallpaper: \(error.localizedDescription)"
        }
    }

    func clearWallpaper() {
        if let url = wallpaperURL { try? FileManager.default.removeItem(at: url) }
        wallpaperURL = nil
    }
}
