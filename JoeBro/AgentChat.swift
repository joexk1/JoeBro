import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ImageIO

// Coding agents as chats: transcript, composer, approvals. Used by AgentsPanel and the Inbox.

extension APIClient {
    /// Type an instruction into a coding agent (terminal now, or queued for its next turn).
    func codingSend(id: String, text: String, mode: String = "auto", images: [URL] = [], messageID: String = "") async throws -> String {
        var body: [String: Any] = ["text": text, "sender": "app", "mode": mode, "message_id": messageID]
        // Images go as data (each harness's native image input, as T3); path kept for terminal agents.
        let imgs: [[String: String]] = images.compactMap { u in
            guard let d = try? Data(contentsOf: u) else { return nil }
            let mime = UTType(filenameExtension: u.pathExtension)?.preferredMIMEType ?? "image/png"
            return ["mime": mime, "data": d.base64EncodedString(), "path": u.path]
        }
        guard imgs.count == images.count else { throw CocoaError(.fileReadUnknown) }
        if !imgs.isEmpty { body["images"] = imgs }
        let out = try await sendJSON("api/coding-agents/\(id)/send", body: body)
        return (out["delivered"] as? String) ?? "queued"
    }

    /// Switch the active model on any coding agent. Uses the dedicated backend route when available,
    /// falling back to `/model <model>` in the agent's terminal on older backends.
    func codingSetModel(id: String, model: String, harness: String = "") async throws -> String {
        do {
            let out = try await sendJSON("api/coding-agents/\(id)/model", body: ["model": model])
            return (out["delivered"] as? String) ?? "terminal"
        } catch {
            let mode = harness == "opencode" ? "queue" : "terminal"
            return try await codingSend(id: id, text: "/model " + model, mode: mode)
        }
    }

    /// The agent's terminal screen (or its last hook lines when it has no controllable terminal).
    func codingScreen(id: String, lines: Int = 60) async throws -> String {
        let out = try await sendJSON("api/coding-agents/\(id)/screen?lines=\(lines)", method: "GET")
        if let s = out["screen"] as? String { return s }
        if let l = out["lines"] as? [String] { return l.joined(separator: "\n") }
        return ""
    }

    /// Send a control key (escape, ctrl+c, enter, etc.) directly to the agent's PTY / terminal.
    func codingKeys(id: String, keys: String) async throws {
        _ = try await sendJSON("api/coding-agents/\(id)/keys", body: ["keys": keys])
    }

    /// Cleanly terminate a coding agent's PTY / terminal session and mark it ended.
    func codingEnd(id: String) async throws -> String {
        let out = try await sendJSON("api/coding-agents/\(id)/end", body: [:])
        return (out["detail"] as? String) ?? "Session ended"
    }
}

extension APIClient {
    /// Pick an option of the agent's on-screen question/menu (or type free text). Returns the next one, if any.
    func codingAnswer(id: String, key: String?, text: String?) async throws -> AgentPrompt? {
        var body: [String: Any] = [:]
        if let key { body["key"] = key }
        if let text { body["text"] = text }
        let out = try await sendJSON("api/coding-agents/\(id)/answer", body: body)
        guard let p = out["prompt"], !(p is NSNull),
              let data = try? JSONSerialization.data(withJSONObject: p) else { return nil }
        return try? JSONDecoder().decode(AgentPrompt.self, from: data)
    }
}

/// The question a coding agent is asking, as buttons: one per option,
/// plus a text field when it takes a typed answer. Multi-question forms step through in place.
struct AgentPromptCard: View {
    let agentID: String
    let prompt: AgentPrompt
    var onDone: () async -> Void = {}
    @State private var shown: AgentPrompt?
    @State private var typed = ""
    @State private var busy = false
    @State private var note: String?
    @FocusState private var typing: Bool

    private var p: AgentPrompt { shown ?? prompt }

    var body: some View {
        VStack(alignment: .leading, spacing: JB.s2) {
            if !p.header.isEmpty { Text(p.header).jbEyebrow() }
            if !p.question.isEmpty { Text(p.question).font(.jb(13, .medium)).foregroundStyle(JB.ink).fixedSize(horizontal: false, vertical: true) }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(p.options.filter { !$0.freeform }.enumerated()), id: \.element) { i, o in
                    Button { Task { await answer(key: o.key.isEmpty ? o.label : o.key, text: nil) } } label: {
                        HStack(alignment: .firstTextBaseline, spacing: JB.s2) {
                            Text(o.key.isEmpty ? "\(i + 1)" : o.key).font(.jbMono(10.5)).foregroundStyle(JB.ink3).frame(width: 14)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(o.label).font(.jb(12.5)).foregroundStyle(JB.ink).lineLimit(3)
                                if !o.description.isEmpty && o.description != o.label {
                                    Text(o.description).font(.jb(11)).foregroundStyle(JB.ink3).lineLimit(4)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, JB.s2).padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(JBMenuRowStyle())
                }
            }
            if p.options.contains(where: \.freeform) {
                HStack(spacing: JB.s2) {
                    TextField("Type your own answer", text: $typed)
                        .textFieldStyle(.plain).font(.jb(12.5)).focused($typing)
                        .onSubmit { send() }
                        .padding(.horizontal, JB.s2).padding(.vertical, 6)
                        .jbField(focused: typing)
                    Button("Send") { send() }.buttonStyle(.jbSecondary)
                        .disabled(typed.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            HStack(spacing: 6) {
                if busy { JBSpinner() }
                if let note { Text(note).font(.jb(10.5)).foregroundStyle(JB.ink3).lineLimit(2) }
            }
        }
        .disabled(busy)
        .onChange(of: prompt) { _, _ in shown = nil }
    }

    private func send() {
        let t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        Task { await answer(key: nil, text: t) }
    }

    private func answer(key: String?, text: String?) async {
        busy = true; note = nil
        defer { busy = false }
        do {
            let next = try await APIClient.shared.codingAnswer(id: agentID, key: key, text: text)
            typed = ""
            if let next { shown = next } else { note = "Answered"; await onDone() }
        } catch { note = error.localizedDescription }
    }
}

/// Approve / deny a coding agent's pending permission prompt. Reports the outcome in place.
struct AgentApprovalButtons: View {
    let agentID: String
    var onDone: () async -> Void = {}
    @State private var busy = false
    @State private var note: String?

    var body: some View {
        HStack(spacing: JB.s2) {
            Button("Approve") { Task { await decide(true) } }.buttonStyle(.jbPrimary)
            Button("Deny") { Task { await decide(false) } }.buttonStyle(.jbDanger)
            if busy { JBSpinner() }
            if let note { Text(note).font(.jb(10.5)).foregroundStyle(JB.ink3).lineLimit(1) }
        }
        .disabled(busy)
    }

    private func decide(_ approve: Bool) async {
        busy = true
        defer { busy = false }
        do {
            let out = try await APIClient.shared.decideCoding(id: agentID, approve: approve)
            note = (out["applied"] as? Bool) == true ? (approve ? "approved" : "denied")
                : ((out["detail"] as? String) ?? "pending")
            await onDone()
        } catch { note = error.localizedDescription }
    }
}

/// Chat-style view of a coding agent: user prompts as raised cards, replies as plain text,
/// tool calls as one mono line, and a composer that talks to the agent.
struct AgentChatThread: View {
    let run: AgentRun
    var readOnly = false        // a finished session's overview: read it, then Resume
    var externalShowScreen: Binding<Bool>? = nil
    var onChanged: () async -> Void = {}
    /// Typing writes here without redrawing the thread: the body reads only the derived flags, which change
    /// rarely (empty, blank, slash query) and `revision`, which code bumps when it sets the text itself.
    @State private var box = ComposerDraft()
    private var draft: String {
        get { box.text }
        nonmutating set { box.set(newValue) }
    }
    @State private var mic = MicRecorder()
    @State private var slashIndex = 0
    private let slash = ChatSlashSource.shared

    /// Harness slash commands (typed into the agent like any message) plus your skills.
    private var agentCommands: [ChatSlashItem] {
        var out = harnessCommands
        let ui: [ChatSlashItem] = [.init(name: "model", label: "switch model"),
                                   .init(name: "effort", label: "set reasoning effort"),
                                   .init(name: "permissions", label: "change permission mode"),
                                   .init(name: "usage", label: "plan usage & limits")]
        for c in ui.reversed() where !out.contains(where: { $0.name == c.name }) { out.insert(c, at: 0) }
        return out
    }
    private var harnessCommands: [ChatSlashItem] {
        // The harness's own live command list (Claude init / agy available_commands), else presets.
        let live = run.slashCommands.map { $0.hasPrefix("/") ? String($0.dropFirst()) : $0 }.filter { !$0.isEmpty }
        if !live.isEmpty {
            let known = Dictionary(presetCommands.map { ($0.name, $0.label) }, uniquingKeysWith: { a, _ in a })
            return live.map { ChatSlashItem(name: $0, label: known[$0] ?? "") }
        }
        return presetCommands
    }
    private var presetCommands: [ChatSlashItem] {
        switch run.harness {
        case "agy":
            return [
                .init(name: "model", label: "switch model"),
                .init(name: "effort", label: "set reasoning effort (low|medium|high|xhigh)"),
                .init(name: "compact", label: "summarise the conversation so far"),
                .init(name: "plan", label: "draft an implementation plan"),
                .init(name: "diff", label: "view current changes"),
                .init(name: "learn", label: "capture rules or skills from this session"),
                .init(name: "usage", label: "display model quota usage"),
            ]
        case "codex":
            return [
                .init(name: "model", label: "switch model"),
                .init(name: "compact", label: "summarise the conversation so far"),
                .init(name: "review", label: "review the current changes"),
                .init(name: "diff", label: "view current diff"),
                .init(name: "new", label: "start a new session"),
            ]
        case "opencode":
            return [
                .init(name: "models", label: "choose model"),
                .init(name: "compact", label: "summarise the conversation so far"),
                .init(name: "new", label: "start a new session"),
            ]
        default:
            return [
                .init(name: "compact", label: "summarise the conversation so far"),
                .init(name: "clear", label: "start fresh"),
                .init(name: "model", label: "switch model"),
                .init(name: "review", label: "review the current changes"),
                .init(name: "cost", label: "token usage"),
                .init(name: "memory", label: "edit memory files"),
                .init(name: "init", label: "write a CLAUDE.md for this repo"),
            ]
        }
    }
    private var slashItems: [ChatSlashItem] {
        guard let q = box.slash else { return [] }
        let cmds = agentCommands.filter { q.isEmpty || $0.name.hasPrefix(q) }
        return cmds + slash.matches(q).filter { $0.kind == .skill }
    }
    @State private var sending = false
    @State private var switchingModel = false
    @State private var pickedModel: String?
    @State private var customModelOpen = false
    @State private var customModelText = ""
    private struct Echo: Identifiable {
        var id = UUID().uuidString
        let text: String
        let images: [String]
        var via = "sending"
    }
    @State private var echoes: [Echo] = []
    @State private var atEnd = true
    @State private var shown = 40          // rows rendered from the end; "earlier" reveals more (opens fast, no wall)
    @State private var sendChain: Task<Void, Never>?
    @State private var steering = false
    private var canSteer: Bool {
        // JoeBro-run harnesses steer natively; a terminal Claude gets its own "ctrl+enter to send now".
        (run.structured ? ["claude", "codex", "agy"].contains(run.harness) : run.harness == "claude")
            && (!run.queued.isEmpty || echoes.contains { $0.via == "queued" })
    }
    private func received(_ echo: Echo) -> Bool {
        messages.contains { message in
            message.messageID == echo.id || (!run.structured && message.role == "user" && sameMessage(message.content, echo.text))
        }
    }
    @State private var error: String?
    @State private var localShowScreen = false
    @State private var screen = ""
    @State private var attachments: [URL] = []
    @State private var dropTargeted = false
    @State private var inputFocused = false
    @State private var inputHeight: CGFloat = 22
    private var showScreen: Bool { externalShowScreen?.wrappedValue ?? localShowScreen }
    private func toggleScreen() {
        if let ext = externalShowScreen { ext.wrappedValue.toggle() } else { localShowScreen.toggle() }
    }
    private var focused: Bool { inputFocused }

    private var messages: [AgentMessage] { run.messages ?? [] }

    private struct ThreadItem: Identifiable {
        let id: String
        let payload: Payload
        enum Payload { case message(AgentMessage), tools([AgentMessage]) }
    }
    /// Consecutive tool lines fold into one row with stable identity.
    private var items: [ThreadItem] {
        var out: [ThreadItem] = []
        var tools: [AgentMessage] = []
        var toolID = ""
        var occurrences: [String: Int] = [:]
        func flushTools() {
            guard !tools.isEmpty else { return }
            out.append(ThreadItem(id: toolID, payload: .tools(tools)))
            tools = []
        }
        for m in messages {
            let isTool = !["user", "assistant", "approval", "notice", "event"].contains(m.role)
            if isTool && !tools.isEmpty { tools.append(m); continue }
            let key = m.messageID.flatMap { $0.isEmpty ? nil : $0 } ?? "\(m.role)-\(m.content.hashValue)"
            let occurrence = occurrences[key, default: 0]
            occurrences[key] = occurrence + 1
            let id = "\(key)-\(occurrence)"
            if isTool {
                toolID = id
                tools.append(m)
            } else {
                flushTools()
                out.append(ThreadItem(id: id, payload: .message(m)))
            }
        }
        flushTools()
        return out
    }
    /// T3: a stopped thread keeps its composer; sending resumes the provider session (backend coding_send).
    private var canSend: Bool { !readOnly && run.kind == "coding" && (run.status != "ended" || !run.providerSessionID.isEmpty) }
    private var working: Bool { run.live && run.status != "waiting" }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    // Measure the visible tail before anchoring it. Lazy row estimates caused jumps on open.
                    VStack(alignment: .leading, spacing: 2) {
                        let all = items
                        let list = Array(all.suffix(shown))
                        let hidden = all.count - list.count + max(0, run.messagesTotal - messages.count)
                        if hidden > 0 {
                            Button {
                                if all.count <= shown { AgentNav.shared.fullHistory.insert(run.id); Task { await onChanged() } }
                                shown += 60
                            } label: {
                                HStack(spacing: 10) {
                                    Rectangle().fill(JB.line).frame(height: 1)
                                    Text("↑ \(hidden) earlier").font(.jbMono(11)).foregroundStyle(JB.ink3).fixedSize()
                                    Rectangle().fill(JB.line).frame(height: 1)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .padding(.bottom, 10)
                        }
                        ForEach(Array(list.enumerated()), id: \.element.id) { i, item in
                            switch item.payload {
                            case .message(let m): bubble(m, last: i == list.count - 1).padding(.vertical, 7)
                            case .tools(let calls): AgentToolGroup(calls: calls, running: working && i == list.count - 1)
                            }
                        }
                        // Sent (taken or being taken) messages belong to the transcript, before the work they start.
                        ForEach(echoes.filter { $0.via != "queued" && !received($0) }) { echo in
                            userCard(echo.text, tag: echo.via, images: echo.images).padding(.vertical, 7)
                        }
                        if run.live, let liveChunk = AgentNav.shared.streamingText[run.id], !liveChunk.isEmpty {
                            AgentReplyText(text: liveChunk).equatable().padding(.vertical, 7)
                        }
                        if working {     // always the last thing in the transcript: the agent's current work
                            JBThinkingLine(width: 44, height: 14).padding(.vertical, 6)
                        }
                        if run.status == "waiting" && !messages.contains(where: { $0.role == "approval" }) {
                            approvalCard("needs your approval")
                        }
                        if showScreen { screenView }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.horizontal, 24).padding(.vertical, 16)
                    .frame(maxWidth: 860, alignment: .leading)   // same column as a JoeBro chat
                    .frame(maxWidth: .infinity)
                }
                .jbJumpToBottom(atEnd: $atEnd) { withAnimation(JB.smooth) { proxy.scrollTo("end", anchor: .bottom) } }
                .onChange(of: messages) {
                    echoes = echoes.filter { !received($0) }
                }
                .onChange(of: echoes.count) { old, new in
                    if new > old { atEnd = true; withAnimation(JB.snap) { proxy.scrollTo("end", anchor: .bottom) } }
                }
                .onChange(of: run.model) { _, _ in pickedModel = nil }
                .onAppear {
                    if draft.isEmpty { draft = AgentNav.shared.drafts[run.id] ?? "" }
                }
                .onDisappear { AgentNav.shared.drafts[run.id] = draft.isEmpty ? nil : draft }
            }
            // Queued messages wait above the composer (T3: a queue, not transcript), in send order.
            // The backend's queue is the truth (it survives leaving this view); local echoes cover the moment
            // before the next poll.
            let held = run.queued.map { q in Echo(id: q.id.isEmpty ? q.text : q.id,
                                                   text: ([q.text] + Array(repeating: "🖼 image", count: q.images)).filter { !$0.isEmpty }.joined(separator: "\n"),
                                                   images: [], via: "queued") }
            let queued = held + echoes.filter { e in e.via == "queued" && !received(e) && !held.contains { $0.id == e.id || sameMessage($0.text, e.text) } }   // terminal-held copies carry no id
            if !queued.isEmpty {
                VStack(alignment: .trailing, spacing: 4) {
                    ForEach(queued) { echo in userCard(echo.text, tag: echo.via, images: echo.images) }
                }
                .padding(.horizontal, 24).padding(.bottom, 6)
                .frame(maxWidth: 860).frame(maxWidth: .infinity)
            }
            if canSend { composer }
        }
        .task(id: "\(showScreen)|\(run.id)") {
            guard showScreen else { return }
            while !Task.isCancelled {
                if let local = LocalPtyManager.shared.session(for: run.id) {
                    screen = local.screenText(maxLines: 80)
                } else {
                    screen = (try? await APIClient.shared.codingScreen(id: run.id, lines: 80)) ?? screen
                }
                try? await Task.sleep(for: .seconds(1.2))
            }
        }
    }

    @ViewBuilder private func bubble(_ m: AgentMessage, last: Bool) -> some View {
        switch m.role {
        case "user": userCard(handoverStripped(m.content), tag: nil, images: m.images ?? [])
        case "assistant":
            // Same as a JoeBro reply: plain text, a readable card over photos/scenes.
            AgentReplyText(text: m.content).equatable()
        case "approval": approvalCard(m.content, active: last && run.status == "waiting")
        case "notice":   // usage limit / API error, in the harness's own words: the agent stopped and why
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").font(.jb(11)).foregroundStyle(JB.warn)
                Text(m.content).font(.jb(12.5, .medium)).foregroundStyle(JB.ink).textSelection(.enabled)
                Spacer(minLength: 8)
                if last && !run.live {
                    Button("Hand over…") { NotificationCenter.default.post(name: .jbHandover, object: run.id) }
                        .buttonStyle(.jbSecondary)
                        .help("Continue this work with another harness in a new tab")
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: JB.rControl, style: .continuous).fill(JB.warn.opacity(0.12)))
            .overlay(RoundedRectangle(cornerRadius: JB.rControl, style: .continuous).strokeBorder(JB.warn.opacity(0.35), lineWidth: 1))
            .frame(maxWidth: .infinity, alignment: .leading)
        case "event":    // harness happenings (background task done, /command, compacted): a quiet centred line
            HStack(spacing: 8) {
                Rectangle().fill(JB.line).frame(minWidth: 12, maxWidth: .infinity, maxHeight: 1)
                Text(m.content).font(.jb(11.5)).foregroundStyle(JB.ink3).lineLimit(1).truncationMode(.tail)
                    .layoutPriority(1).help(m.content)
                Rectangle().fill(JB.line).frame(minWidth: 12, maxWidth: .infinity, maxHeight: 1)
            }
            .frame(maxWidth: .infinity)
        default:
            HStack(spacing: 6) {
                JBStatusDot(color: JB.ink3, size: 5)
                Text(m.content).font(.jb(11)).foregroundStyle(JB.ink2).lineLimit(2)
            }
        }
    }

    /// Same bubble as your messages in a JoeBro chat (right-aligned), with "Queued" under it until delivered.
    private func userCard(_ raw: String, tag: String?, images: [String] = []) -> some View {
        // A terminal harness gets attached images as "@/path.png" refs: show those as the thumbnails they are.
        let (text, refs) = splitImageRefs(raw)
        var seen = Set<String>()
        let available = (images + refs).filter { FileManager.default.fileExists(atPath: $0) && seen.insert($0).inserted }
        let visibleText = available.isEmpty ? text : text.replacingOccurrences(of: "🖼 image", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Terminal-style: your prompt is a full-width line with a › glyph and an accent rule, not a chat bubble.
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("›").font(.jbMono(14, .semibold)).foregroundStyle(JB.ink3)
            VStack(alignment: .leading, spacing: 6) {
                if !visibleText.isEmpty {
                    Text(visibleText)
                        .font(.jbProse(14)).foregroundStyle(JB.ink).lineSpacing(3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !available.isEmpty { ViewedImagesStrip(paths: available).fixedSize(horizontal: true, vertical: false) }
            }
            if let tag {
                Text(tag == "queued" && canSteer ? "queued · ↩ send now" : tag.lowercased())
                    .font(.jbMono(10.5)).foregroundStyle(JB.ink3).fixedSize()
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(Rectangle().fill(JB.raised))
        .overlay(alignment: .leading) { Rectangle().fill(JB.ink3).frame(width: 2) }
    }

    private func approvalCard(_ text: String, active: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: JB.s2) {
            HStack(spacing: 6) { JBStatusDot(color: JB.warn, live: active, size: 6); Text("Needs you").jbEyebrow() }
            if active, let prompt = run.prompt, !prompt.options.isEmpty {
                AgentPromptCard(agentID: run.id, prompt: prompt, onDone: onChanged)
            } else {
                Text(text.replacingOccurrences(of: "Question: ", with: "")).font(.jb(11.5)).foregroundStyle(JB.ink)
                if active { AgentApprovalButtons(agentID: run.id, onDone: onChanged) }
            }
        }
        .padding(JB.s3)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Waiting on you: always solid, so the options read over any wallpaper.
        .background(RoundedRectangle(cornerRadius: JB.rCard, style: .continuous).fill(JB.surface.opacity(active ? 0.96 : 0)))
        .jbSurface(.raised, radius: JB.rCard)
        .overlay(RoundedRectangle(cornerRadius: JB.rCard, style: .continuous).strokeBorder(JB.warn.opacity(active ? 0.5 : 0), lineWidth: 1))
    }

    private var screenView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "terminal").font(.jb(11)).foregroundStyle(JB.accent)
                Text("Live Terminal").font(.jb(11.5, .semibold)).foregroundStyle(JB.ink2)
                Spacer()
                ForEach([("Esc", "escape"), ("Ctrl+C", "ctrl+c"), ("Tab", "tab"), ("⇧Tab", "shift+tab"), ("↑", "up"), ("↓", "down"), ("Enter", "enter")], id: \.1) { label, key in
                    Button(label) {
                        Task {
                            if let local = LocalPtyManager.shared.session(for: run.id) {
                                local.sendKey(key)
                            } else {
                                try? await APIClient.shared.codingKeys(id: run.id, keys: key)
                            }
                            try? await Task.sleep(for: .milliseconds(200))
                            if let local = LocalPtyManager.shared.session(for: run.id) {
                                screen = local.screenText(maxLines: 80)
                            } else {
                                screen = (try? await APIClient.shared.codingScreen(id: run.id, lines: 80)) ?? screen
                            }
                        }
                    }
                    .font(.jbMono(10.5))
                    .buttonStyle(.jbGhost)
                }
            }
            ScrollView {
                Text(screen.isEmpty ? "Waiting for terminal output…" : screen)
                    .font(.jbMono(10.5)).foregroundStyle(JB.ink2).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 260)
        }
        .padding(JB.s3).jbSurface(.raised, radius: JB.rCard)
        .overlay(RoundedRectangle(cornerRadius: JB.rCard, style: .continuous).strokeBorder(JB.line, lineWidth: 1))
    }

    private var activeModel: String { pickedModel ?? run.model }

    private var modelOptions: [CodingModelOption] {
        CodingAgentModelPresets.options(for: run.harness, current: activeModel, server: run.availableModels)
    }

    private func isCurrentModel(_ id: String) -> Bool {
        let cur = activeModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cur.isEmpty else { return false }
        return cur == id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func switchModel(to model: String) async {
        switchingModel = true
        defer { switchingModel = false }
        if let local = LocalPtyManager.shared.session(for: run.id) {
            local.writeText("/model " + model, pressEnter: true)
            pickedModel = model
            error = nil
            await onChanged()
            return
        }
        do {
            _ = try await APIClient.shared.codingSetModel(id: run.id, model: model, harness: run.harness)
            pickedModel = model
            error = nil
            await onChanged()
        } catch {
            self.error = "Model change needs the agent in a controllable terminal: " + error.localizedDescription
        }
    }

    /// Model picker for every linked coding agent (Claude Code, Antigravity, Codex, OpenCode).
    private var agentModelMenu: some View {
        JBMenu(openOn: AgentCommandUI.model, openFor: run.id) {
            ForEach(modelOptions) { m in
                Button { Task { await switchModel(to: m.id) } } label: {
                    HStack {
                        Text(m.label)
                        Spacer(minLength: 16)
                        if isCurrentModel(m.id) { Image(systemName: "checkmark").font(.jb(11, .semibold)).foregroundStyle(JB.accent) }
                    }
                }
            }
            Divider()
            Button("Custom model…") {
                customModelText = activeModel
                customModelOpen = true
            }
        } label: {
            HStack(spacing: 5) {
                ProviderLogoView(model: activeModel.isEmpty ? run.harness : activeModel, size: 11)
                if switchingModel { JBSpinner() }
                Text(CodingAgentModelPresets.displayLabel(activeModel, in: modelOptions))
                    .font(.jb(11.5)).foregroundStyle(JB.ink2).lineLimit(1)
                Image(systemName: "chevron.down").font(.jb(8, .semibold)).foregroundStyle(JB.ink3)
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
        }
        .disabled(switchingModel)
        .overlay(alignment: .leading) {
            // In-app field instead of a system alert: ↩ switches, esc cancels.
            if customModelOpen {
                InlineModelField(text: $customModelText, placeholder: "model id") { m in
                    customModelOpen = false
                    if let m, !m.isEmpty { Task { await switchModel(to: m) } }
                }
            }
        }
    }

    /// Same look as the JoeBro composer.
    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 4) {
                if !attachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(attachments, id: \.self) { url in
                                HStack(spacing: 5) {
                                    Image(systemName: isImageFile(url) ? "photo" : "doc").font(.jb(10.5)).foregroundStyle(JB.accent)
                                    Text(url.lastPathComponent).font(.jb(11.5)).foregroundStyle(JB.ink).lineLimit(1)
                                    Button { attachments.removeAll { $0 == url } } label: {
                                        Image(systemName: "xmark").font(.jb(9, .semibold)).foregroundStyle(JB.ink3)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(RoundedRectangle(cornerRadius: JB.rControl, style: .continuous).fill(JB.raised))
                                .overlay(RoundedRectangle(cornerRadius: JB.rControl, style: .continuous).strokeBorder(JB.line, lineWidth: 1))
                            }
                        }
                    }
                }
                // The JoeBro composer's own text view: ⇧↩ new line, ↑ recalls your last message, slash keys.
                ZStack(alignment: .topLeading) {
                    if box.isEmpty {
                        Text(dropTargeted ? "Drop image or file to attach…" : "Message \(run.title.components(separatedBy: " · ").first.flatMap { $0.isEmpty ? nil : $0 } ?? "agent")")
                            .font(.jb(14)).foregroundStyle(dropTargeted ? JB.accent : JB.ink3)
                            .padding(.top, 2).padding(.leading, 7)
                            .allowsHitTesting(false)
                    }
                    ChatInputTextView(text: Binding(get: { box.text }, set: { box.typed($0) }), revision: box.revision,
                                      height: $inputHeight, focused: $inputFocused,
                                      onKey: agentKey,
                                      onFiles: { urls in for u in urls where !attachments.contains(u) { attachments.append(u) } },
                                      onSend: submit)
                        .frame(height: inputHeight)
                }
                HStack(spacing: 6) {
                    Button { pickAttachment() } label: { Image(systemName: "paperclip") }
                        .buttonStyle(JBIconButtonStyle(size: 26))
                        .help("Attach image or file (or drag & drop)")
                    if !run.harness.isEmpty {
                        agentModelMenu
                        // Narrow pane: the same controls without their labels (numbers stay in the usage popover).
                        ViewThatFits(in: .horizontal) {
                            AgentComposerMeta(run: run, onChanged: onChanged)
                            AgentComposerMeta(run: run, onChanged: onChanged, compact: true)
                        }
                    }
                    Spacer()
                    Button {
                        mic.toggle { t in draft = draft.isEmpty ? t : draft + " " + t }
                    } label: {
                        if mic.isTranscribing {
                            JBSpinner()
                        } else {
                            Image(systemName: mic.isRecording ? "mic.fill" : "mic")
                                .foregroundStyle(mic.isRecording ? JB.danger : JB.ink2)
                                .symbolEffect(.pulse, isActive: mic.isRecording)
                        }
                    }
                    .buttonStyle(JBIconButtonStyle(size: 26))
                    .help(mic.isRecording ? "Stop recording" : "Voice input")
                    Button { submit() } label: { Image(systemName: "arrow.up") }
                        .buttonStyle(JBIconButtonStyle(size: 30, active: !box.isEmpty || !attachments.isEmpty))
                        .disabled((box.isBlank && attachments.isEmpty && !canSteer) || steering)
                        // Split panes each have a composer: only the focused one owns ⌘↩.
                        .keyboardShortcut(AgentNav.shared.openID == run.id ? KeyboardShortcut(.return, modifiers: .command) : nil)
                }
            }
            .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 7)
            .background {
                RoundedRectangle(cornerRadius: JB.rPanel, style: .continuous).fill(JB.readFill)
                    .overlay(RoundedRectangle(cornerRadius: JB.rPanel, style: .continuous)
                        .strokeBorder(dropTargeted ? JB.accent : (focused ? JB.accent.opacity(0.7) : JB.line), lineWidth: dropTargeted ? 1.5 : 1))
            }
            .onDrop(of: [.fileURL, .image], isTargeted: $dropTargeted) { providers in
                handleDrop(providers)
            }
            .animation(JB.fade, value: focused)
            .overlay(alignment: .topLeading) {
                let items = slashItems
                if !items.isEmpty {
                    ChatSlashPopover(items: items, selected: min(slashIndex, items.count - 1),
                                     onHover: { slashIndex = $0 }, onPick: { if !openCommandUI("/" + $0.name) { draft = "/" + $0.name + " " } })
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(height: 0, alignment: .bottom)
                        .offset(y: -8)
                }
            }
            .onChange(of: box.slash) { slashIndex = 0; if box.slash != nil { slash.refresh() } }
            if let error { Text(error).font(.jb(11)).foregroundStyle(JB.danger) }
        }
        .frame(maxWidth: 860)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24).padding(.bottom, 12)
    }

    private func agentKey(_ key: ChatKey) -> Bool {
        let items = slashItems
        if !items.isEmpty {
            let i = min(slashIndex, items.count - 1)
            switch key {
            case .up: slashIndex = (i - 1 + items.count) % items.count; return true
            case .down: slashIndex = (i + 1) % items.count; return true
            case .enter, .tab: if !openCommandUI("/" + items[i].name) { draft = "/" + items[i].name + " " }; return true
            case .escape: draft = ""; return true
            }
        }
        if key == .up, draft.isEmpty {
            // Recall the last thing you sent this agent.
            let last = echoes.last?.text ?? messages.last(where: { $0.role == "user" }).map { handoverStripped($0.content) }
            if let last { draft = last; return true }
        }
        return false
    }

    private func isImageFile(_ url: URL) -> Bool {
        ["png", "jpg", "jpeg", "webp", "gif", "heic", "tiff"].contains(url.pathExtension.lowercased())
    }

    private func pickAttachment() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Attach"
        if panel.runModal() == .OK {
            for u in panel.urls where !attachments.contains(u) { attachments.append(u) }
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for p in providers {
            if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                accepted = true
                p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let url: URL? = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                    // Copy into our own drops folder: screenshot thumbnails live in a sandboxed temp dir
                    // the harness can't read, so passing the original path loses the image.
                    if let url {
                        let use = ChatFocusTextView.stage(url)
                        Task { @MainActor in
                            if !attachments.contains(use) { attachments.append(use) }
                        }
                    }
                }
            } else if p.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                accepted = true
                p.loadDataRepresentation(forTypeIdentifier: UTType.png.identifier) { data, _ in
                    guard let data else { return }
                    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("joebro-drops", isDirectory: true)
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let file = dir.appendingPathComponent("drop-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(6)).png")
                    if (try? data.write(to: file)) != nil {
                        Task { @MainActor in attachments.append(file) }
                    }
                }
            }
        }
        return accepted
    }

    /// Clears the box in the same event as Return (no select-all flash), then sends.
    /// Slash commands that have a real UI here open it instead of being typed at the harness.
    private func openCommandUI(_ raw: String) -> Bool {
        let parts = raw.dropFirst().split(separator: " ", maxSplits: 1).map(String.init)
        guard let name = parts.first?.lowercased() else { return false }
        let arg = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        if (name == "model" || name == "models"), !arg.isEmpty {
            draft = ""; Task { await switchModel(to: arg) }; return true
        }
        guard arg.isEmpty, let note = AgentCommandUI.note(for: name) else { return false }
        draft = ""
        NotificationCenter.default.post(name: note, object: run.id)
        return true
    }

    private func submit() {
        var text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = attachments
        guard !steering else { return }
        if text.isEmpty, files.isEmpty {
            guard canSteer else { return }
            steering = true
            Task {
                defer { steering = false }
                do {
                    let result = try await APIClient.shared.sendJSON("api/coding-agents/\(run.id)/steer", body: [:])
                    if result["ok"] as? Bool == false {
                        error = result["detail"] as? String ?? "Couldn’t send queued message"
                    } else if (result["steered"] as? Int ?? 0) > 0,
                              let index = echoes.firstIndex(where: { $0.via == "queued" }) {
                        echoes[index].via = "sent"
                        error = nil
                    }
                    await onChanged()
                } catch {
                    self.error = error.localizedDescription
                }
            }
            return
        }
        if files.isEmpty, text.hasPrefix("/"), openCommandUI(text) { return }
        let images = files.filter { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true }
        let others = files.filter { !images.contains($0) }
        if !others.isEmpty {   // non-image files: mention by path; trailing space closes Claude's @ menu
            let refs = others.map { "@\($0.path)" }.joined(separator: " ") + " "
            text = text.isEmpty ? refs : "\(text)\n\n\(refs)"
        }
        draft = ""
        attachments = []
        Task { await send(text, images: images) }
    }

    private func send(_ text: String, images: [URL] = []) async {
        // Shown the instant Enter is pressed; delivered strictly in order (a quick second message waits its turn,
        // it is never dropped).
        let shown = ([text] + images.map { _ in "🖼 image" }).filter { !$0.isEmpty }.joined(separator: "\n")
        let echo = Echo(text: shown, images: images.map(\.path))
        echoes.append(echo)
        let previous = sendChain
        let mine = Task { @MainActor in
            await previous?.value
            await deliver(echo, text: text, images: images)
        }
        sendChain = mine
        await mine.value
    }

    private func deliver(_ echo: Echo, text: String, images: [URL]) async {
        sending = true
        defer { sending = false }
        do {
            let how: String
            if let local = LocalPtyManager.shared.session(for: run.id), local.running {
                let paths = images.map { "@\($0.path)" }.joined(separator: " ")
                local.writeText([text, paths].filter { !$0.isEmpty }.joined(separator: "\n"), pressEnter: true)
                how = working ? "queued" : "terminal"   // a working agent holds it until its next step
            } else {
                how = try await APIClient.shared.codingSend(id: run.id, text: text, images: images, messageID: echo.id)
            }
            if let index = echoes.firstIndex(where: { $0.id == echo.id }) {
                echoes[index].via = how == "queued" ? "queued" : "sent"
            }
            error = nil
            await onChanged()
        } catch {
            echoes.removeAll { $0.id == echo.id }
            draft = text
            attachments = images
            self.error = error.localizedDescription
        }
    }
}


private struct AgentReplyText: View, Equatable {
    let text: String

    var body: some View {
        MarkdownText(text: text).foregroundStyle(JB.ink)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(AgentReplyCard())
    }
}

/// A JoeBro reply's readable card over a photo or animated scene (none on the plain palette).
struct AgentReplyCard: ViewModifier {
    @State private var look = JBAppearance.shared
    func body(content: Content) -> some View {
        if look.backdrop == .palette {
            content
        } else {
            content
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: JB.rCard, style: .continuous).fill(JB.readFill))
                .overlay(RoundedRectangle(cornerRadius: JB.rCard, style: .continuous).strokeBorder(JB.line, lineWidth: 1))
        }
    }
}


/// Tool calls read like terminal output: a bare line on the plain palette. Over a photo or scene they get a
/// small readable card (same rule as AgentReplyCard) so they stay legible.
struct ToolCard: ViewModifier {
    @State private var look = JBAppearance.shared
    func body(content: Content) -> some View {
        if look.backdrop == .palette {
            content.padding(.vertical, 3)
        } else {
            content
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: JB.rControl + 1, style: .continuous).fill(JB.readFill))
        }
    }
}

/// A run of a coding agent's tool calls, collapsed to one line (the latest). Expanded, every call is a row
/// that opens to its details (T3-level: command, file, pattern, edit diff, output).
struct AgentToolGroup: View {
    let calls: [AgentMessage]
    var running = false
    #if DEBUG
    @State private var expanded = false
    private var startsOpen: Bool { DemoShots.expandTools && !running && calls.contains { $0.tool?.old != nil || $0.tool?.out != nil } }
    #else
    @State private var expanded = false
    #endif
    private var lines: [String] { calls.map(\.content) }
    #if DEBUG
    private var startsOpenFlag: Bool { startsOpen }
    #else
    private var startsOpenFlag: Bool { false }
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { withAnimation(JB.snap) { expanded.toggle() } } label: {
                HStack(spacing: 8) {
                    JBStatusDot(color: running ? JB.live : JB.ink3, live: running, size: 6)
                    Self.toolLine(lines.last ?? "").font(.jbMono(11.5)).lineLimit(1).truncationMode(.tail)
                    if lines.count > 1 { Text("\(lines.count)").font(.jb(11)).foregroundStyle(JB.ink3) }
                    Image(systemName: "chevron.right").font(.jb(7, .bold)).foregroundStyle(JB.ink3)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .frame(minHeight: 22)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded || startsOpenFlag {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(calls.enumerated()), id: \.offset) { _, c in ToolCallRow(call: c) }
                }
                .padding(.leading, 14)
                .transition(.opacity)
            }
        }
        .modifier(ToolCard())
        .frame(maxWidth: .infinity, alignment: .leading)
        if !viewedImages.isEmpty { ViewedImagesStrip(paths: viewedImages) }
    }

    /// "Bash: ls -la" -> tool name a step brighter than its arguments, like a terminal agent's log line.
    static func toolLine(_ raw: String) -> Text {
        let s = jbPrettyTool(raw)
        guard let r = s.range(of: ": "), s.distance(from: s.startIndex, to: r.lowerBound) <= 40 else {
            return Text(s).foregroundStyle(JB.ink2)
        }
        return Text(s[..<r.lowerBound]).foregroundStyle(JB.ink).fontWeight(.medium)
            + Text(" " + s[r.upperBound...]).foregroundStyle(JB.ink3)
    }

    /// Images the agent looked at (T3's "viewed images" row): any image path a tool call touched.
    /// Memoised per tool group: body runs on every scroll frame.
    private var viewedImages: [String] {
        let paths = calls.compactMap { $0.tool?.path }
        var seen = Set<String>()
        return (paths + Self.scanImages(lines)).map { ($0 as NSString).expandingTildeInPath }
            .filter { p in
                UTType(filenameExtension: (p as NSString).pathExtension)?.conforms(to: .image) == true
                    && seen.insert(p).inserted && FileManager.default.fileExists(atPath: p)
            }
    }
    private static func scanImages(_ lines: [String]) -> [String] {
        guard lines.contains(where: { $0.range(of: #"\.(png|jpe?g|gif|webp|heic|bmp|tiff?)"#, options: [.regularExpression, .caseInsensitive]) != nil })
        else { return [] }
        var seen = Set<String>()
        return lines.flatMap { l in
            l.matches(of: #/(~?/[^\s"'`]+?\.(?i:png|jpe?g|gif|webp|heic|bmp|tiff?))(?=$|[\s"'`,)])/#).map { String($0.output.1) }
        }
        .map { ($0 as NSString).expandingTildeInPath }
        .filter { seen.insert($0).inserted && FileManager.default.fileExists(atPath: $0) }
    }
}

/// Inline thumbnails; click one to see it full size in a JoeBro-styled overlay.
struct ViewedImagesStrip: View {
    let paths: [String]
    @State private var open: String?
    @State private var thumbs: [String: NSImage] = [:]
    @MainActor private static var cache: [String: NSImage] = [:]

    /// 264px thumbnails decoded once off the main thread and shared app-wide.
    private func loadThumbs() async {
        for p in paths where thumbs[p] == nil {
            if let hit = Self.cache[p] { thumbs[p] = hit; continue }
            let img: NSImage? = await Task.detached(priority: .utility) {
                guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: p) as CFURL, nil),
                      let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                          kCGImageSourceCreateThumbnailFromImageAlways: true,
                          kCGImageSourceThumbnailMaxPixelSize: 264,
                          kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
                else { return nil }
                return NSImage(cgImage: cg, size: NSSize(width: cg.width / 2, height: cg.height / 2))
            }.value
            if let img { Self.cache[p] = img; thumbs[p] = img }
        }
    }
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(paths, id: \.self) { p in
                    if let img = thumbs[p] {
                        Button { open = p } label: {
                            Image(nsImage: img).resizable().scaledToFill()
                                .frame(width: 132, height: 92).clipped()
                                .clipShape(RoundedRectangle(cornerRadius: JB.rControl, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: JB.rControl, style: .continuous).strokeBorder(JB.line, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .help((p as NSString).lastPathComponent)
                    }
                }
            }
        }
        .task(id: paths) { await loadThumbs() }
        .popover(item: Binding(get: { open.map { IdentifiedPath(path: $0) } }, set: { open = $0?.path })) { item in
            if let img = NSImage(contentsOfFile: item.path) {
                VStack(alignment: .leading, spacing: 6) {
                    Image(nsImage: img).resizable().scaledToFit().frame(maxWidth: 900, maxHeight: 700)
                    Text((item.path as NSString).abbreviatingWithTildeInPath).font(.jbMono(10.5)).foregroundStyle(JB.ink3)
                }
                .padding(10).background(JB.bg)
            }
        }
    }
}
private struct IdentifiedPath: Identifiable { let path: String; var id: String { path } }


/// Default model presets per coding-agent harness, merged with any server-reported options and the active model.
enum CodingAgentModelPresets {
    static let defaults: [String: [CodingModelOption]] = [
        "claude": [
            .init(id: "opus", label: "Opus"),
            .init(id: "sonnet", label: "Sonnet"),
            .init(id: "haiku", label: "Haiku"),
            .init(id: "default", label: "Default"),
        ],
        "agy": [
            .init(id: "gemini-4-neon-high", label: "Gemini 4 Neon (High)"),
            .init(id: "gemini-4-neon-medium", label: "Gemini 4 Neon (Medium)"),
            .init(id: "gemini-4-carbon-high", label: "Gemini 4 Carbon (High)"),
            .init(id: "gemini-4-hydrogen-high", label: "Gemini 4 Hydrogen (High)"),
            .init(id: "gemini-pro-orchestrator-neon", label: "Orchestrator (Neon)"),
            .init(id: "claude-opus-5-5-high", label: "Claude Opus 5.5 (High)"),
            .init(id: "claude-sonnet-5-5-high", label: "Claude Sonnet 5.5 (High)"),
        ],
        "codex": [
            .init(id: "gpt-6.2-sol", label: "GPT-6.2 Sol"),
            .init(id: "gpt-6.2-astra", label: "GPT-6.2 Astra"),
            .init(id: "gpt-6.1-terra", label: "GPT-6.1 Terra"),
            .init(id: "gpt-5-codex", label: "GPT-5 Codex"),
            .init(id: "gpt-5", label: "GPT-5"),
        ],
        "opencode": [
            .init(id: "qwen3-coder:30b", label: "Qwen3 Coder 30B"),
            .init(id: "llama3.3:70b", label: "Llama 3.3 70B"),
            .init(id: "deepseek-v3.2", label: "DeepSeek V3.2"),
        ],
    ]

    static func options(for harness: String, current: String, server: [CodingModelOption]?) -> [CodingModelOption] {
        var seen = Set<String>()
        var out: [CodingModelOption] = []
        func add(_ m: CodingModelOption) {
            let k = m.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !k.isEmpty, seen.insert(k).inserted else { return }
            out.append(m)
        }
        let cur = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cur.isEmpty {
            let preset = (server ?? defaults[harness] ?? []).first { $0.id.lowercased() == cur.lowercased() }
            add(preset ?? CodingModelOption(id: cur))
        }
        for m in server ?? [] { add(m) }
        for m in defaults[harness] ?? [] { add(m) }
        return out
    }

    static func displayLabel(_ model: String, in options: [CodingModelOption]) -> String {
        guard !model.isEmpty else { return "Model" }
        if let hit = options.first(where: { $0.id.lowercased() == model.lowercased() }) { return hit.label }
        return model.components(separatedBy: "/").last ?? model
    }
}

/// "Message from app via JoeBro: hi" / "[from app] hi" -> "hi" (how a delivered message is logged).
func handoverStripped(_ s: String) -> String {
    var t = s.replacingOccurrences(of: "[from app] ", with: "")
    if let r = t.range(of: #"^Message from [^:\n]{1,40}: "#, options: .regularExpression) { t.removeSubrange(r) }
    return t
}


/// Delivered-yet check: the feed collapses whitespace and clips long text, so compare normalised prefixes.
/// "@/path/to/shot.png" image references (how a terminal harness receives attached images), split from the text.
func splitImageRefs(_ text: String) -> (text: String, paths: [String]) {
    guard text.contains("@") else { return (text, []) }
    let rx = #/@(~?/[^\s"'`]+?\.(?i:png|jpe?g|gif|webp|heic|bmp|tiff?))(?=$|\s)/#
    var paths: [String] = []
    let stripped = text.replacing(rx) { m in
        paths.append((String(m.output.1) as NSString).expandingTildeInPath)
        return ""
    }
    return (paths.isEmpty ? text : stripped.trimmingCharacters(in: .whitespacesAndNewlines), paths)
}

func sameMessage(_ feed: String, _ sent: String) -> Bool {
    func norm(_ s: String) -> String {
        splitImageRefs(handoverStripped(s)).text.replacingOccurrences(of: "🖼 image", with: "")
            .replacingOccurrences(of: "[image]", with: "").replacingOccurrences(of: "[Image]", with: "")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }
    let a = norm(feed), b = norm(sent)
    if a.isEmpty && b.isEmpty {   // image-only message: either form of the image marker
        let hasImage = { (x: String) in x.contains("🖼") || !splitImageRefs(x).paths.isEmpty }
        return hasImage(feed) && hasImage(sent)
    }
    guard !a.isEmpty, !b.isEmpty else { return false }
    if a == b { return true }
    let n = min(80, a.count, b.count)
    guard n >= 24 else { return false }
    if a.hasPrefix(b.prefix(n)) || b.hasPrefix(a.prefix(n)) { return true }
    // A terminal agent's input box can already hold half-typed text: what arrives is that text + ours.
    return b.count >= 24 && a.hasSuffix(String(b.suffix(min(b.count, 120))))
}

/// Composer meta row for a coding agent: effort, harness-native permission mode,
/// context-window counter and a 5h/weekly usage ring (click for the numbers).
struct AgentComposerMeta: View {
    let run: AgentRun
    var onChanged: () async -> Void = {}
    var compact = false
    @State private var feedback: String?
    private var shownEffort: String {
        if !run.effort.isEmpty { return run.effort.lowercased() }
        if run.harness == "agy", let variant = run.model.split(separator: "-").last,
           effortLevels.contains(String(variant)) { return String(variant) }
        return "default"
    }

    private var effortLevels: [String] {
        if let options = run.effortOptions { return options }
        switch run.harness {
        case "claude": return ["low", "medium", "high", "xhigh", "max"]
        case "codex": return ["low", "medium", "high", "xhigh"]
        default: return []
        }
    }

    private func effortLabel(_ name: String) -> String {
        name == "xhigh" ? "Extra High" : name.capitalized
    }

    var body: some View {
        HStack(spacing: 6) {
            if !effortLevels.isEmpty {
                JBMenu(openOn: AgentCommandUI.effort, openFor: run.id) {
                    ForEach(effortLevels, id: \.self) { lvl in
                        Button { pickEffort(lvl) } label: { row(effortLabel(lvl), on: shownEffort == lvl) }
                    }
                } label: { chip(icon: "gauge.with.dots.needle.33percent", compact ? "" : effortLabel(shownEffort)) }
                .help(feedback ?? "Reasoning effort")
            }
            if run.context.used > 0, !compact {
                Text(run.context.window > 0 ? "\(tokens(run.context.used)) / \(tokens(run.context.window))" : tokens(run.context.used))
                    .font(.jbMono(10.5)).foregroundStyle(JB.ink3).lineLimit(1).fixedSize()
                    .help("Tokens in context")
            }
            do {
                let five = run.limits["five_hour"]?.used
                JBMenu(openOn: AgentCommandUI.usage, openFor: run.id) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Plan usage").font(.jb(12, .semibold)).foregroundStyle(JB.ink)
                        if run.limits.isEmpty {
                            Text("No plan limits reported by this account.").font(.jb(11)).foregroundStyle(JB.ink3)
                        }
                        if run.context.used > 0 {
                            HStack {
                                Text("Context").font(.jb(12)).foregroundStyle(JB.ink2)
                                Spacer(minLength: 20)
                                Text(run.context.window > 0 ? "\(tokens(run.context.used)) / \(tokens(run.context.window))" : tokens(run.context.used))
                                    .font(.jbMono(11.5)).foregroundStyle(JB.ink)
                            }
                        }
                        ForEach([("five_hour", "5-hour"), ("seven_day", "Weekly"), ("monthly", "Monthly")].filter { $0.0 != "monthly" || run.limits[$0.0] != nil }, id: \.0) { key, name in
                            if let w = run.limits[key], let used = w.used {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text(name).font(.jb(12)).foregroundStyle(JB.ink2)
                                        Spacer(minLength: 20)
                                        Text("\(Int((1 - used) * 100))% left").font(.jbMono(11.5)).foregroundStyle(JB.ink)
                                    }
                                    ProgressView(value: min(max(used, 0), 1)).tint(used >= 0.8 ? JB.danger : JB.accent)
                                    if let r = w.resets {
                                        Text("Resets " + Date(timeIntervalSince1970: r).formatted(.relative(presentation: .named)))
                                            .font(.jb(10.5)).foregroundStyle(JB.ink3)
                                    }
                                }
                            }
                        }
                    }
                    .padding(10).frame(width: 220)
                } label: {
                    // Left half = 5-hour window, right half = weekly; each fills with what's LEFT.
                    let week = run.limits["seven_day"]?.used
                    let gap = 0.04
                    ZStack {
                        ForEach(0..<2, id: \.self) { half in
                            let used = half == 0 ? five : week
                            let start = Double(half) * 0.5 + gap / 2, span = 0.5 - gap
                            let low = (used ?? 0) >= 0.8          // running low: the whole half goes red
                            Circle().trim(from: start, to: start + span)
                                .stroke(low ? JB.danger.opacity(0.35) : JB.line, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                            if let used {
                                let left = 1 - min(max(used, 0), 1)
                                Circle().trim(from: start, to: start + span * left)
                                    .stroke(low ? JB.danger : JB.ink2, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                            }
                        }
                    }
                    .rotationEffect(.degrees(90))      // halves sit left (5h) and right (weekly)
                    .frame(width: 15, height: 15).padding(4)
                }
                .help("Plan usage left — click for details")
            }
        }
    }

    private func row(_ title: String, on: Bool) -> some View {
        HStack {
            Text(title)
            Spacer(minLength: 16)
            if on { Image(systemName: "checkmark").font(.jb(11, .semibold)).foregroundStyle(JB.accent) }
        }
    }

    private func chip(icon: String, _ text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.jb(10.5)).foregroundStyle(JB.ink3)
            if !text.isEmpty { Text(text).font(.jb(11.5)).foregroundStyle(JB.ink2).lineLimit(1).fixedSize() }
            Image(systemName: "chevron.down").font(.jb(8, .semibold)).foregroundStyle(JB.ink3)
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
    }

    private func tokens(_ n: Int) -> String {
        n >= 1_000_000 ? String(format: "%.1fM", Double(n) / 1e6).replacingOccurrences(of: ".0M", with: "M")
            : n >= 1000 ? "\(n / 1000)k" : "\(n)"
    }

    private func pickEffort(_ level: String) {
        Task {
            do {
                let response = try await APIClient.shared.sendJSON("api/coding-agents/\(run.id)/effort", body: ["level": level])
                feedback = response["applies_on_resume"] as? Bool == true ? "Applies when you resume in JoeBro" : nil
                await onChanged()
            } catch {
                feedback = error.localizedDescription
            }
        }
    }

}

/// The agent's permission mode in its top bar: the harness's own modes, switchable live for agents JoeBro runs.
/// A terminal session shows its live mode; only its terminal can switch it (Claude Code: Shift+Tab).
struct AgentPermissionMenu: View {
    let run: AgentRun
    var compact = false
    var onChanged: () async -> Void

    private var current: String {
        run.permissionModes.first { $0.id == run.permission }?.label ?? (run.permission.isEmpty ? "Permissions" : run.permission)
    }
    private var full: Bool { ["bypassPermissions", "full-access", "allow", "yolo"].contains(run.permission) }
    /// JoeBro runs it, or it's a terminal Claude (switched with its own Shift+Tab), or it's dormant (applies on resume).
    private var switchable: Bool { run.structured || run.harness == "claude" || !run.live }

    var body: some View {
        JBMenu(openOn: AgentCommandUI.permissions, openFor: run.id) {
            ForEach(run.permissionModes) { m in
                Button {
                    guard switchable else { return }
                    Task {
                        _ = try? await APIClient.shared.sendJSON("api/coding-agents/\(run.id)/permission", body: ["mode": m.id])
                        await onChanged()
                    }
                } label: {
                    HStack {
                        Text(m.label)
                        Spacer(minLength: 16)
                        if run.permission == m.id { Image(systemName: "checkmark").font(.jb(11, .semibold)).foregroundStyle(JB.accent) }
                    }
                }
                .disabled(!switchable && run.permission != m.id)
            }
            if !switchable {
                Divider()
                Text("Switch it in its terminal").font(.jb(11)).foregroundStyle(JB.ink3)
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: full ? "lock.open" : "lock.shield").font(.jb(11)).foregroundStyle(full ? JB.warn : JB.ink3)
                if !compact {
                    Text(current).font(.jb(12, .medium)).foregroundStyle(full ? JB.warn : JB.ink2).lineLimit(1).fixedSize()
                    Image(systemName: "chevron.down").font(.jb(8, .semibold)).foregroundStyle(JB.ink3)
                }
            }
            .padding(.horizontal, 8).frame(height: 26)
            .background(RoundedRectangle(cornerRadius: JB.rControl, style: .continuous).fill(JB.raised))
        }
        .help("\(run.harness.capitalized) permission mode: \(current)")
    }
}

/// Notifications that open a composer control from a slash command (/model, /effort, /permissions, /usage).
enum AgentCommandUI {
    static let model = Notification.Name("jbAgentOpenModel")
    static let effort = Notification.Name("jbAgentOpenEffort")
    static let permissions = Notification.Name("jbAgentOpenPermissions")
    static let usage = Notification.Name("jbAgentOpenUsage")
    static func note(for name: String) -> Notification.Name? {
        switch name {
        case "model", "models": return model
        case "effort": return effort
        case "permissions", "permission", "approvals", "mode": return permissions
        case "usage", "cost", "status", "limits", "context": return usage
        default: return nil
        }
    }
}

/// Small in-app text field used in place of system alerts (custom model ids).
struct InlineModelField: View {
    @Binding var text: String
    var placeholder = ""
    let done: (String?) -> Void
    @FocusState private var focused: Bool
    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(.jbMono(11.5))
            .padding(.horizontal, 8).frame(width: 190, height: 24)
            .background(RoundedRectangle(cornerRadius: JB.rControl, style: .continuous).fill(JB.surface))
            .overlay(RoundedRectangle(cornerRadius: JB.rControl, style: .continuous).strokeBorder(JB.accent.opacity(0.6), lineWidth: 1))
            .focused($focused)
            .onAppear { focused = true }
            .onSubmit { done(text.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .onExitCommand { done(nil) }
    }
}


/// One tool call: its label, and on click everything it did.
struct ToolCallRow: View {
    let call: AgentMessage
    #if DEBUG
    @State private var open = DemoShots.expandTools
    #else
    @State private var open = false
    #endif
    private var info: ToolInfo? { call.tool }
    private var hasMore: Bool {
        guard let i = info else { return false }
        return [i.cmd, i.old, i.new, i.out, i.prompt, i.pattern, i.query, i.url].contains { !($0 ?? "").isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { if hasMore { withAnimation(JB.snap) { open.toggle() } } } label: {
                HStack(spacing: 6) {
                    Text(call.content).font(.jbMono(11)).foregroundStyle(JB.ink2).lineLimit(1).truncationMode(.middle)
                    if hasMore {
                        Image(systemName: "chevron.right").font(.jb(6.5, .bold)).foregroundStyle(JB.ink3)
                            .rotationEffect(.degrees(open ? 90 : 0))
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open, let i = info {
                VStack(alignment: .leading, spacing: 6) {
                    if let p = i.path, !p.isEmpty {
                        Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: (p as NSString).expandingTildeInPath)]) } label: {
                            Label((p as NSString).abbreviatingWithTildeInPath, systemImage: "doc").font(.jbMono(10.5)).foregroundStyle(JB.ink3)
                        }
                        .buttonStyle(.plain).help("Show in Finder")
                    }
                    if let c = i.cmd, !c.isEmpty { codeBlock("$ " + c) }
                    if let q = i.pattern ?? i.query ?? i.url, !q.isEmpty { codeBlock(q) }
                    if let pr = i.prompt, !pr.isEmpty, i.cmd == nil { codeBlock(pr, limit: 8) }
                    if (i.old ?? "").isEmpty == false || (i.new ?? "").isEmpty == false { diff(i.old ?? "", i.new ?? "") }
                    if let o = i.out, !o.isEmpty { codeBlock(o, dim: true, limit: 14) }
                }
                .padding(.leading, 4).padding(.bottom, 4)
                .transition(.opacity)
            }
        }
    }

    private func codeBlock(_ t: String, dim: Bool = false, limit: Int = 30) -> some View {
        let lines = t.split(separator: "\n", omittingEmptySubsequences: false)
        let shown = lines.prefix(limit).joined(separator: "\n") + (lines.count > limit ? "\n… \(lines.count - limit) more lines" : "")
        return Text(shown)
            .font(.jbMono(10.5)).foregroundStyle(dim ? JB.ink3 : JB.ink2)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(7)
            .background(RoundedRectangle(cornerRadius: JB.rControl, style: .continuous).fill(JB.raised))
    }

    /// Removed lines then added lines, red/green gutters (enough to read an edit at a glance).
    private func diff(_ old: String, _ new: String) -> some View {
        let o = old.isEmpty ? [] : old.split(separator: "\n", omittingEmptySubsequences: false).prefix(20).map(String.init)
        let n = new.isEmpty ? [] : new.split(separator: "\n", omittingEmptySubsequences: false).prefix(30).map(String.init)
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(o.enumerated()), id: \.offset) { _, l in diffLine("-", l, JB.danger) }
            ForEach(Array(n.enumerated()), id: \.offset) { _, l in diffLine("+", l, JB.done) }
        }
        .textSelection(.enabled)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: JB.rControl, style: .continuous).fill(JB.raised))
        .clipShape(RoundedRectangle(cornerRadius: JB.rControl, style: .continuous))
    }

    private func diffLine(_ mark: String, _ l: String, _ c: Color) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(mark).foregroundStyle(c)
            Text(l).foregroundStyle(JB.ink2).frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.jbMono(10.5))
        .padding(.horizontal, 7).padding(.vertical, 0.5)
        .background(c.opacity(0.08))
    }
}

/// A composer's text, kept out of SwiftUI's per-keystroke diffing (a long thread re-laid out on every key was
/// the composer lag). Observers see only flags that change rarely, so typing redraws nothing but the text view.
@Observable final class ComposerDraft {
    @ObservationIgnored private(set) var text = ""
    private(set) var isEmpty = true
    private(set) var isBlank = true
    private(set) var slash: String?        // the query while typing a slash command's name
    private(set) var revision = 0          // bumped when code (not the text view) changes the text

    /// From the text view itself: it already shows this text.
    func typed(_ new: String) { text = new; derive() }
    /// From code (send, recall, slash pick, dictation): the text view must be told.
    func set(_ new: String) { guard new != text else { return }; text = new; derive(); revision += 1 }

    private func derive() {
        let empty = text.isEmpty
        let blank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let q: String? = text.hasPrefix("/") && !text.contains(" ") && !text.contains(where: \.isNewline)
            ? String(text.dropFirst()).lowercased() : nil
        if empty != isEmpty { isEmpty = empty }
        if blank != isBlank { isBlank = blank }
        if q != slash { slash = q }
    }
}

/// "mcp__codex_apps__google_drive__upload_file: x" -> "Google Drive · upload file: x" (MCP tool names in plain words).
func jbPrettyTool(_ s: String) -> String {
    guard s.hasPrefix("mcp__") else { return s }
    let end = s.range(of: ": ")?.lowerBound ?? s.endIndex
    let parts = s[s.index(s.startIndex, offsetBy: 5)..<end].components(separatedBy: "__").filter { !$0.isEmpty }
    guard let tool = parts.last else { return s }
    let human = { (x: String) in x.replacingOccurrences(of: "_", with: " ") }
    let server = parts.count > 1 ? human(parts[parts.count - 2]).capitalized.replacingOccurrences(of: "Joebro", with: "JoeBro") : ""
    let head = server.isEmpty ? human(tool) : server + " · " + human(tool)
    return head + s[end...]
}
