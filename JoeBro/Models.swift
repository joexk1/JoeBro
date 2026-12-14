import Foundation
import SwiftUI

// MARK: - Sessions

struct ChatSessionInfo: Identifiable, Decodable, Hashable {
    let id: String
    var name: String
    var model: String?
    var archived: Bool?
    var folder: String?
    var createdAt: FlexibleString?
    var mode: String?
    var isImportant: Bool?
    var sortOrder: Double?

    enum CodingKeys: String, CodingKey {
        case id, name, model, archived, folder, mode
        case createdAt = "created_at"
        case isImportant = "is_important"
        case sortOrder = "sort_order"
    }
}

// MARK: - Models / endpoints

struct ModelsResponse: Decodable {
    var items: [ModelEndpointItem]
}

struct ModelEndpointItem: Decodable {
    var url: String
    var models: [String]
    var modelsDisplay: [String]?
    var modelsExtra: [String]?
    var modelsExtraDisplay: [String]?
    var endpointId: String?
    var endpointName: String?
    var category: String?
    var offline: Bool?

    enum CodingKeys: String, CodingKey {
        case url, models, category, offline
        case modelsDisplay = "models_display"
        case modelsExtra = "models_extra"
        case modelsExtraDisplay = "models_extra_display"
        case endpointId = "endpoint_id"
        case endpointName = "endpoint_name"
    }
}

/// One pickable model, flattened from the endpoint list.
struct ModelChoice: Identifiable, Hashable {
    var modelID: String
    var display: String
    var endpointName: String
    var endpointURL: String
    var endpointID: String
    var category: String
    var offline: Bool

    var id: String { modelID + "@" + endpointID }

    /// "(mac)" / "(pc)" style tag matching the web picker's _localTag().
    var localTag: String {
        let n = endpointName.lowercased()
        if n.contains("macbook") || n.contains(" m1") || n.contains(" m2") || n.contains(" m3") || n.contains(" m4") { return "mac" }
        if n.contains(" pc") || n.contains("rtx") || n.contains("gtx") { return "pc" }
        return ""
    }

    var displayWithTag: String {
        let tag = localTag
        return tag.isEmpty ? display : "\(display) (\(tag))"
    }
}

// MARK: - History

struct HistoryResponse: Decodable {
    var history: [HistoryMessage]
    var model: String?
    var name: String?
}

struct HistoryMessage: Decodable {
    var role: String
    var content: String
    var metadata: JSONValue?

    enum CodingKeys: String, CodingKey { case role, content, metadata }

    init(from decoder: Decoder) throws {
        // NEVER throw — one odd history entry must not blank the whole chat.
        guard let c = try? decoder.container(keyedBy: CodingKeys.self) else {
            role = "assistant"
            content = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
            metadata = nil
            return
        }
        role = (try? c.decode(String.self, forKey: .role)) ?? "assistant"
        metadata = try? c.decode(JSONValue.self, forKey: .metadata)
        // content is usually a string, but vision turns hold a LIST of
        // content blocks ([{type: text|image_url, ...}]) — a strict String
        // decode here used to 86 the whole conversation.
        if let s = try? c.decode(String.self, forKey: .content) {
            content = s
        } else if let v = try? c.decode(JSONValue.self, forKey: .content) {
            if let blocks = v.arrayValue {
                content = blocks
                    .compactMap { $0["text"]?.stringValue ?? $0.stringValue }
                    .joined(separator: "\n")
            } else {
                content = v.displayText
            }
        } else {
            content = ""
        }
    }
}

// MARK: - Model providers (logo monograms)

struct ProviderBrand {
    let initial: String
    let color: Color

    /// Provider identity derived from the model id — the same heuristic
    /// the web UI uses for its inline provider icons.
    static func from(model: String) -> ProviderBrand {
        let m = model.lowercased()
        if m.contains("deepseek") { return .init(initial: "D", color: Color(red: 0.30, green: 0.42, blue: 1.0)) }
        if m.contains("glm") || m.contains("zai") { return .init(initial: "Z", color: Color(red: 0.36, green: 0.33, blue: 0.87)) }
        if m.contains("gpt") || m.contains("openai") || m.hasPrefix("o1") || m.hasPrefix("o3") || m.contains("oss") {
            return .init(initial: "O", color: Color(red: 0.10, green: 0.65, blue: 0.55)) }
        if m.contains("claude") { return .init(initial: "C", color: Color(red: 0.85, green: 0.47, blue: 0.34)) }
        if m.contains("gemini") || m.contains("gemma") || m.contains("antigravity") || m == "agy" { return .init(initial: "G", color: Color(red: 0.26, green: 0.52, blue: 0.96)) }
        if m.contains("qwen") { return .init(initial: "Q", color: Color(red: 0.55, green: 0.36, blue: 0.96)) }
        if m.contains("llama") { return .init(initial: "L", color: Color(red: 0.0, green: 0.50, blue: 0.95)) }
        if m.contains("mistral") || m.contains("mixtral") { return .init(initial: "M", color: Color(red: 0.99, green: 0.44, blue: 0.13)) }
        if m.contains("grok") { return .init(initial: "X", color: Color(white: 0.25)) }
        if m.contains("kimi") || m.contains("moonshot") { return .init(initial: "K", color: Color(red: 0.15, green: 0.15, blue: 0.2)) }
        return .init(initial: String(model.prefix(1)).uppercased(), color: Color.gray)
    }
}

// MARK: - Model endpoints (settings)

struct EndpointInfo: Decodable, Identifiable, Hashable {
    var id: String
    var name: String?
    var category: String?
    var baseUrl: String?
    var enabled: Bool?

    enum CodingKeys: String, CodingKey {
        case id, name, category, enabled
        case baseUrl = "base_url"
    }
}

// MARK: - Chat messages (UI model)

struct Attachment: Identifiable, Hashable {
    var id: String
    var name: String
    var mime: String
}

enum MessageKind: Equatable {
    case text
    case tool
    case compacted   // "Compacted chat" pill — older turns collapsed
}

struct WebSource: Hashable {
    var title: String
    var url: String
}

struct Message: Identifiable, Equatable {
    let id = UUID()
    var dbID: String?         // server-side message id (for unsend)
    var role: String          // "user" | "assistant" | "tool"
    var kind: MessageKind = .text
    var content: String
    // Tool rows (kind == .tool)
    var toolName: String?
    var command: String?
    var toolOutput: String?
    var exitCode: Int?
    var toolDone = false
    var groupedToolCount = 1
    var activityTools: [Message] = []
    // Text extras
    var attachments: [Attachment] = []
    var webSources: [WebSource] = []
    var modelName: String?
    var metrics: String?
    var contextPercent: Double?
    var thinking: String?          // reasoning text (metadata on history, parsed live)
    var thinkingTime: Double?
    var isIntermediate = false     // agent round narration — collapsed by default
    var memoriesUsed: [String] = []
    var pluginsUsed: [String] = []
    var skillsUsed: [String] = []
    var isStreaming = false

    var isUser: Bool { role == "user" }
}

/// Strips raw tool-call artifacts the model narrates into its text —
/// the native equivalent of the web UI's stripToolBlocks(). Tool calls
/// get their own rows in the transcript, so the JSON blobs are noise.
func stripToolArtifacts(_ text: String) -> String {
    var s = text
    let patterns = [
        #"\[TOOL_CALL\][\s\S]*?(\[/TOOL_CALL\]|$)"#,
        #"```(?:web_search|read_file|write_file|create_document|edit_document|update_document|bash)\s*\n[\s\S]*?(```|$)"#,
        #"```(?:manage_documents|chat_with_model|create_session|list_sessions|send_to_session|pipeline|manage_session|ask_teacher|list_models|download_model|serve_model|list_served_models|stop_served_model|list_downloads|cancel_download|search_hf_models|list_cached_models|list_serve_presets|serve_preset|adopt_served_model|list_cookbook_servers|app_api)\s*\n[\s\S]*?(```|$)"#,
        #"<(?:\w+:)?(?:tool_call|function_call)>[\s\S]*?(</(?:\w+:)?(?:tool_call|function_call)>|$)"#,
        #"<invoke\s+name=['\"][^'\"]*['\"]>[\s\S]*?(</invoke>|$)"#,
        #"\(running\s+[\w_]+\)"#,
        // DeepSeek DSML tool-call markup (fullwidth ｜ pipes)
        #"<\s*[｜|]+\s*DSML\s*[｜|]+\s*tool_calls\s*>[\s\S]*?(<\s*/\s*[｜|]+\s*DSML\s*[｜|]+\s*tool_calls\s*>|$)"#,
        #"<\s*/?\s*[｜|]+\s*DSML\s*[｜|]+[^>]*>"#,
    ]
    for p in patterns {
        s = s.replacingOccurrences(of: p, with: "", options: .regularExpression)
    }
    // Drop paragraphs that are bare JSON objects (streamed tool arguments).
    // Fenced ```json blocks are untouched — they start with a backtick.
    let paragraphs = s.components(separatedBy: "\n\n").filter { para in
        let t = para.trimmingCharacters(in: .whitespacesAndNewlines)
        return !(t.hasPrefix("{") && t.hasSuffix("}") && t.contains("\""))
    }
    s = paragraphs.joined(separator: "\n\n")
    s = s.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
    return s.trimmingCharacters(in: .whitespacesAndNewlines)
}

let obsoleteBackendToolNames: Set<String> = [
    "manage_documents",
    "chat_with_model", "create_session", "list_sessions", "send_to_session", "pipeline",
    "manage_session", "ask_teacher", "list_models",
    "download_model", "serve_model", "list_served_models", "stop_served_model",
    "list_downloads", "cancel_download", "search_hf_models", "list_cached_models",
    "list_serve_presets", "serve_preset", "adopt_served_model", "list_cookbook_servers",
    "app_api", "api_call",
]

func isObsoleteBackendTool(_ raw: String?) -> Bool {
    obsoleteBackendToolNames.contains((raw ?? "").lowercased())
}

/// Splits a stored assistant message into text segments + tool rows, so
/// historical agent chats render their actions exactly like live ones.
/// The DB stores the model's raw narration (tool-call JSON inline); live
/// streams get real tool_start events, history has to reconstruct them.
func splitHistorySegments(_ content: String) -> [Message] {
    let patterns: [(pattern: String, nameGroup: Int?)] = [
        // DSML invoke blocks: <｜DSML｜invoke name="bash">…</｜DSML｜invoke>
        (#"<\s*[｜|]+\s*DSML\s*[｜|]+\s*invoke\s+name="([\w.-]+)"[\s\S]*?(?:<\s*/\s*[｜|]+\s*DSML\s*[｜|]+\s*invoke\s*>|$)"#, 1),
        (#"\(running\s+([\w_]+)\)\s*\n?\{[\s\S]*?\}(?=\s*(?:\n\n|\n\(running|$))"#, 1),
        (#"\(running\s+([\w_]+)\)"#, 1),
        (#"\[TOOL_CALL\][\s\S]*?(?:\[/TOOL_CALL\]|$)"#, nil),
        (#"```(web_search|read_file|write_file|create_document|edit_document|update_document|bash)\s*\n[\s\S]*?(?:```|$)"#, 1),
    ]

    var matches: [(range: NSRange, name: String, command: String)] = []
    let ns = content as NSString
    for (pattern, nameGroup) in patterns {
        guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
        for m in re.matches(in: content, range: NSRange(location: 0, length: ns.length)) {
            // Skip if inside an already-claimed range (patterns overlap by design)
            if matches.contains(where: { NSIntersectionRange($0.range, m.range).length > 0 }) { continue }
            let block = ns.substring(with: m.range)
            var name = "tool"
            if let g = nameGroup, g < m.numberOfRanges, m.range(at: g).location != NSNotFound {
                name = ns.substring(with: m.range(at: g))
            } else if let nameMatch = block.range(of: #""(?:tool|name|action)"\s*:\s*"([\w_]+)""#, options: .regularExpression) {
                name = String(block[nameMatch]).components(separatedBy: "\"").dropLast(1).last ?? "tool"
            }
            if isObsoleteBackendTool(name) { continue }
            // Command preview: DSML parameter value when present, else the block body
            var command = block
            if let pr = block.range(of: #"parameter\s+name="command"[^>]*>"#, options: .regularExpression) {
                let after = String(block[pr.upperBound...])
                command = after.components(separatedBy: "<").first ?? after
            } else {
                command = block
                    .replacingOccurrences(of: #"^\(running\s+[\w_]+\)\s*"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: #"\[/?TOOL_CALL\]"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: #"<\s*/?\s*[｜|]+\s*DSML\s*[｜|]+[^>]*>"#, with: " ", options: .regularExpression)
            }
            command = command.trimmingCharacters(in: .whitespacesAndNewlines)
            matches.append((m.range, name, String(command.prefix(400))))
        }
    }
    matches.sort { $0.range.location < $1.range.location }

    var out: [Message] = []
    var cursor = 0
    func appendText(_ s: String) {
        let cleaned = stripToolArtifacts(s)
        guard !cleaned.isEmpty else { return }
        out.append(Message(role: "assistant", content: cleaned))
    }
    for m in matches {
        if m.range.location > cursor {
            appendText(ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor)))
        }
        var row = Message(role: "tool", kind: .tool, content: "")
        row.toolName = m.name
        row.command = m.command
        row.toolDone = true
        out.append(row)
        cursor = max(cursor, m.range.location + m.range.length)
    }
    if cursor < ns.length {
        appendText(ns.substring(from: cursor))
    }
    if out.isEmpty {
        appendText(content)
    }
    return out
}

/// Decodes a value that may arrive as a string OR a number (e.g. created_at
/// is an ISO string on some rows and an epoch float on others).
struct FlexibleString: Decodable, Hashable {
    let value: String?

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { value = s }
        else if let d = try? c.decode(Double.self) { value = String(d) }
        else { value = nil }
    }
}

// MARK: - Upload

struct UploadResponse: Decodable {
    var files: [UploadedFile]
}

struct UploadedFile: Decodable {
    var id: String
    var name: String
    var mime: String
    var size: Int?
}

// MARK: - Streaming events

enum StreamEvent {
    case delta(String)
    case thinkingDelta(String)
    case toolStart(tool: String, command: String)
    case toolOutput(tool: String, output: String, exitCode: Int?)
    case agentStep
    case modelInfo(String)
    case metrics(String, contextPercent: Double?)
    case webSources([WebSource])
    case docStreamOpen(title: String, language: String)
    case docStreamDelta(content: String)
    case docUpdate(id: String, title: String, language: String?, content: String, version: Int?)
    case docSuggestions(docID: String, suggestions: [DocSuggestion])
    case researchStarted(id: String)
    case memoriesUsed([String])
    case pluginsUsed([String])
    case skillsUsed([String])
    case permissionRequest(id: String, tool: String, command: String)
    case error(String)
    case done
}

/// A live deep-research run. Owned by AppStore so it outlives the panel view
/// (leaving the tab must never stop or restart it).
@Observable
final class ResearchRun: Identifiable {
    let id: String
    let query: String
    var phase = "planning"
    var message = ""
    var elapsed: TimeInterval = 0
    var avgDuration: Double?
    init(id: String, query: String) { self.id = id; self.query = query }
}

/// An active "allow this command?" prompt (Claude-Code style) in full mode.
struct PendingPermission: Identifiable {
    let id: String        // backend request_id
    let tool: String      // "bash" | "python"
    let command: String
}

/// Sentinel for the on-device Apple Intelligence model in the picker.
let appleIntelligenceID = "apple-intelligence"

extension ModelChoice {
    static let appleIntelligence = ModelChoice(
        modelID: appleIntelligenceID,
        display: "Apple Intelligence (basic, on-device)",
        endpointName: "On-device",
        endpointURL: "",
        endpointID: "apple",
        category: "local",
        offline: false)

    var isAppleIntelligence: Bool { modelID == appleIntelligenceID }
}

// MARK: - Editor (co-editing pane)

struct EditorDoc: Identifiable {
    var id: String
    var title: String
    var language: String
    var content: String
    var version: Int = 1
    var dirty = false
    var aiWriting = false          // AI is streaming into this doc
    var suggestions: [DocSuggestion] = []
    var pendingAIContent: String?  // AI edit awaiting user approval
    var localFileURL: URL?         // binary docs (PDFs) — rendered, not edited
    var localPath: String?         // bound-folder text file — saves write to disk
    var richDoc = false            // .doc/.docx — native rich-text editor owns load/save
    var docHeader: String?         // .docx header text (rendered around the page)
    var docFooter: String?         // .docx footer text
    var docFootnotes: String?      // .docx footnotes text (display-only band)
    var remoteSub: String?         // bound-folder file on a remote host — saves go via the backend
    var remoteSession: String?
    var reloadNonce = 0            // bumped to force the rich .docx editor to re-read from disk after an AI edit
    var spreadsheet = false        // .csv/.xlsx — content is CSV, rendered as an editable grid
    var xlsxURL: URL?              // .xlsx-backed: saves convert CSV->xlsx and write here
    var flashcards = false         // .apkg — content is Q/A text, rendered as a deck
    var apkgURL: URL?              // .apkg-backed: saves convert text->apkg and write here
}

struct DocSuggestion: Identifiable, Hashable {
    var id: String
    var find: String
    var replace: String
    var reason: String
}

// MARK: - Workdir (chat-bound folder)

struct WorkdirInfo: Decodable {
    var workdir: String?
}

struct WorkdirListResponse: Decodable {
    var entries: [WorkdirEntry]
    var path: String?
}

struct WorkdirEntry: Decodable, Identifiable, Hashable {
    var name: String
    var type: String   // "dir" | "file"
    var size: Int?

    var id: String { name }
    var isDir: Bool { type == "dir" }
}

// MARK: - Workspace tabs

struct Plugin: Identifiable, Codable, Hashable {
    let id: String
    var name: String
    var kind: String
    var repoPath: String?
    var description: String?
    var isEnabled: Bool?
    var source: String?
    var permissionMode: String?
    // joebro.plugin/1 fields (absent on older backends -> nil)
    var slug: String?
    var version: String?
    var managed: Bool?
    var error: String?
    var contributes: PluginContributes?

    enum CodingKeys: String, CodingKey {
        case id, name, kind, description, source, slug, version, managed, error, contributes
        case repoPath = "repo_path"
        case isEnabled = "is_enabled"
        case permissionMode = "permission_mode"
    }

    /// "v1.0.0 · 2 tools · 1 panel · guardrail"
    var summary: String {
        var bits: [String] = []
        if let v = version, !v.isEmpty { bits.append("v" + v) }
        let t = contributes?.tools.count ?? 0
        if t > 0 { bits.append(t == 1 ? "1 tool" : "\(t) tools") }
        let p = contributes?.panels.count ?? 0
        if p > 0 { bits.append(p == 1 ? "1 panel" : "\(p) panels") }
        if contributes?.guardrail == true { bits.append("guardrail") }
        return bits.joined(separator: " · ")
    }
}

struct PluginContributes: Codable, Hashable {
    var tools: [String] = []
    var guardrail: Bool = false
    var panels: [PluginPanel] = []

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tools = ((try? c.decode([String?].self, forKey: .tools)) ?? []).compactMap { $0 }
        guardrail = (try? c.decode(Bool.self, forKey: .guardrail)) ?? false
        panels = (try? c.decode([PluginPanel].self, forKey: .panels)) ?? []
    }
}

struct PluginPanel: Codable, Hashable, Identifiable {
    var id: String
    var title: String
    var icon: String?
    var url: String
    var surfaces: [String]?
}

// MARK: - Agents (the backend's unified run registry: research / chat / task)

/// A question or menu a coding agent is showing (AskUserQuestion, a permission prompt, a trust
/// prompt…), read off its terminal by the backend. Answered with POST …/answer.
struct AgentPrompt: Decodable, Hashable {
    struct Option: Decodable, Hashable {
        var key: String
        var label: String
        var description: String
        var selected: Bool
        var freeform: Bool
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            key = (try? c.decode(String.self, forKey: .key)) ?? ""
            label = (try? c.decode(String.self, forKey: .label)) ?? ""
            description = (try? c.decode(String.self, forKey: .description)) ?? ""
            selected = (try? c.decode(Bool.self, forKey: .selected)) ?? false
            freeform = (try? c.decode(Bool.self, forKey: .freeform)) ?? false
        }
        enum CodingKeys: String, CodingKey { case key, label, description, selected, freeform }
    }
    var question: String
    var header: String
    var options: [Option]
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        question = (try? c.decode(String.self, forKey: .question)) ?? ""
        header = (try? c.decode(String.self, forKey: .header)) ?? ""
        options = (try? c.decode([Option].self, forKey: .options)) ?? []
    }
    enum CodingKeys: String, CodingKey { case question, header, options }
}

struct CodingModelOption: Decodable, Hashable, Identifiable {
    let id: String
    let label: String
    init(id: String, label: String? = nil) {
        self.id = id
        self.label = label?.isEmpty == false ? label! : (id.components(separatedBy: "/").last ?? id)
    }
    enum CodingKeys: String, CodingKey { case id, label }
    init(from decoder: Decoder) throws {
        if let s = try? String(from: decoder) { self.init(id: s); return }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = (try? c.decode(String.self, forKey: .id)) ?? ""
        let label = try? c.decode(String.self, forKey: .label)
        self.init(id: id, label: label)
    }
}

struct AgentContext: Decodable, Hashable { var used = 0; var window = 0 }
struct UsageWindow: Decodable, Hashable {
    var used: Double?
    var resets: Double?
    enum CodingKeys: String, CodingKey { case used, resets }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        used = try? c.decode(Double.self, forKey: .used)
        resets = try? c.decode(Double.self, forKey: .resets)
        // A window whose reset time has passed has rolled over: nothing used yet, next reset unknown.
        if let r = resets, r < Date().timeIntervalSince1970 { used = 0; resets = nil }
    }
}
struct PermissionMode: Decodable, Hashable, Identifiable { var id: String; var label: String }

struct AgentRun: Decodable, Identifiable, Hashable {
    var id: String
    var kind: String
    var title: String
    var status: String
    var live: Bool
    var open = false            // coding: still a conversation in its terminal (backend's one rule for "as a chat")
    var source = ""             // coding: claude | codex | opencode | agy
    var host = ""               // coding: linked computer slug
    var cwd = ""                // coding: working folder
    var pid = 0                 // coding: local OS process id (when reported by backend)
    var pinned = false          // coding: pinned to top of sidebar
    var sidebarKept = false
    var pinOrder = 0
    var lastWork = 0.0

    var unread = false          // coding: finished since last viewed
    var providerSessionID = ""  // coding: real CLI session id for seamless resume
    var claudeProfile = ""      // personal: which Claude account ("bear" → its own config dir)
    var taskTitle = ""          // what the session is about (harness title, else the first thing asked)
    var folder = ""
    var terminal: [String: String] = [:]   // where a terminal session lives: kitty_window_id/kitty_listen_on, tmux_pane, term (TERM_PROGRAM)
    var slashCommands: [String] = []
    var context = AgentContext()            // coding: tokens in context / window size
    var limits: [String: UsageWindow] = [:] // coding: plan windows ("five_hour", "seven_day")
    var permission = ""                     // coding: the harness's own permission mode id
    var effortOptions: [String]?
    var effort = ""                         // coding: current reasoning effort as the harness reports it
    var structured = false                  // coding: JoeBro runs it (stdin protocol), so it can be steered
    var queued: [QueuedMessage] = []        // coding: messages the backend holds for the busy agent (T3 queue)
    var messagesTotal = 0                   // coding: whole thread length when only its tail was fetched
    var permissionModes: [PermissionMode] = []
    var progress: String
    var sessionID: String
    var model: String
    var availableModels: [CodingModelOption]?
    var refID: String
    var parentID: String
    var createdAt: String
    var startedAt: String
    var finishedAt: String
    var error: String
    var result: String
    var resultChars: Int
    var resultTruncated: Bool
    var messages: [AgentMessage]?
    var prompt: AgentPrompt?    // coding: the question / menu on its screen while it waits on you

    /// Cached transcripts and titles can be shown before the server confirms current activity.
    var withoutLiveActivity: Self {
        var snapshot = self
        if live || status == "waiting" {
            snapshot.live = false
            snapshot.status = ""
            snapshot.progress = ""
        }
        snapshot.prompt = nil
        snapshot.queued = []
        return snapshot
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, title, status, live, open, source, host, cwd, pid, pinned, unread, progress, model, error, result, messages, prompt
        case availableModels = "available_models"
        case providerSessionID = "provider_session_id", claudeProfile = "claude_profile", terminal, taskTitle = "task_title", folder
        case slashCommands = "slash_commands"
        case context, limits, permission, effort, structured, queued
        case messagesTotal = "messages_total"
        case sidebarKept = "sidebar_kept", pinOrder = "pin_order", lastWork = "last_work"
        case effortOptions = "effort_options"
        case permissionModes = "permission_modes"
        case sessionID = "session_id", refID = "ref_id", parentID = "parent_id"
        case createdAt = "created_at", startedAt = "started_at", finishedAt = "finished_at"
        case resultChars = "result_chars", resultTruncated = "result_truncated"
    }

    init(id: String, kind: String, title: String, status: String, live: Bool, open: Bool = false,
         source: String = "", host: String = "", cwd: String = "", pid: Int = 0,
         pinned: Bool = false, unread: Bool = false, providerSessionID: String = "",
         slashCommands: [String] = [], progress: String = "",
         sessionID: String = "", model: String = "", availableModels: [CodingModelOption]? = nil,
         refID: String = "", parentID: String = "", createdAt: String = "", startedAt: String = "",
         finishedAt: String = "", error: String = "", result: String = "", resultChars: Int = 0,
         resultTruncated: Bool = false, messages: [AgentMessage]? = nil, prompt: AgentPrompt? = nil) {
        self.id = id; self.kind = kind; self.title = title; self.status = status; self.live = live
        self.open = open; self.source = source; self.host = host; self.cwd = cwd; self.pid = pid
        self.pinned = pinned; self.unread = unread; self.providerSessionID = providerSessionID
        self.slashCommands = slashCommands
        self.progress = progress; self.sessionID = sessionID; self.model = model
        self.availableModels = availableModels; self.refID = refID; self.parentID = parentID
        self.createdAt = createdAt; self.startedAt = startedAt; self.finishedAt = finishedAt
        self.error = error; self.result = result; self.resultChars = resultChars
        self.resultTruncated = resultTruncated; self.messages = messages; self.prompt = prompt
    }

    // Decoded defensively: this shape is also the iOS client's contract, so a
    // field added or missing server-side must not break the whole list.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = (try? c.decode(String.self, forKey: .kind)) ?? "chat"
        title = (try? c.decode(String.self, forKey: .title)) ?? ""
        status = (try? c.decode(String.self, forKey: .status)) ?? "queued"
        live = (try? c.decode(Bool.self, forKey: .live)) ?? false
        open = (try? c.decode(Bool.self, forKey: .open)) ?? false
        source = (try? c.decode(String.self, forKey: .source)) ?? ""
        host = (try? c.decode(String.self, forKey: .host)) ?? ""
        cwd = (try? c.decode(String.self, forKey: .cwd)) ?? ""
        pid = (try? c.decode(Int.self, forKey: .pid)) ?? 0
        pinned = (try? c.decode(Bool.self, forKey: .pinned)) ?? false
        sidebarKept = (try? c.decode(Bool.self, forKey: .sidebarKept)) ?? false
        pinOrder = (try? c.decode(Int.self, forKey: .pinOrder)) ?? 0
        lastWork = (try? c.decode(Double.self, forKey: .lastWork)) ?? 0
        effortOptions = try? c.decode([String].self, forKey: .effortOptions)
        unread = (try? c.decode(Bool.self, forKey: .unread)) ?? false
        providerSessionID = (try? c.decode(String.self, forKey: .providerSessionID)) ?? ""
        claudeProfile = (try? c.decode(String.self, forKey: .claudeProfile)) ?? ""
        terminal = (try? c.decode([String: String].self, forKey: .terminal)) ?? [:]
        taskTitle = (try? c.decode(String.self, forKey: .taskTitle)) ?? ""
        folder = (try? c.decode(String.self, forKey: .folder)) ?? ""
        slashCommands = (try? c.decode([String].self, forKey: .slashCommands)) ?? []
        context = (try? c.decode(AgentContext.self, forKey: .context)) ?? AgentContext()
        limits = (try? c.decode([String: UsageWindow].self, forKey: .limits)) ?? [:]
        permission = (try? c.decode(String.self, forKey: .permission)) ?? ""
        effort = (try? c.decode(String.self, forKey: .effort)) ?? ""
        structured = (try? c.decode(Bool.self, forKey: .structured)) ?? false
        queued = (try? c.decode([QueuedMessage].self, forKey: .queued)) ?? []
        messagesTotal = (try? c.decode(Int.self, forKey: .messagesTotal)) ?? 0
        permissionModes = (try? c.decode([PermissionMode].self, forKey: .permissionModes)) ?? []
        progress = (try? c.decode(String.self, forKey: .progress)) ?? ""
        sessionID = (try? c.decode(String.self, forKey: .sessionID)) ?? ""
        model = (try? c.decode(String.self, forKey: .model)) ?? ""
        availableModels = try? c.decode([CodingModelOption].self, forKey: .availableModels)
        refID = (try? c.decode(String.self, forKey: .refID)) ?? ""
        parentID = (try? c.decode(String.self, forKey: .parentID)) ?? ""
        createdAt = (try? c.decode(String.self, forKey: .createdAt)) ?? ""
        startedAt = (try? c.decode(String.self, forKey: .startedAt)) ?? ""
        finishedAt = (try? c.decode(String.self, forKey: .finishedAt)) ?? ""
        error = (try? c.decode(String.self, forKey: .error)) ?? ""
        result = (try? c.decode(String.self, forKey: .result)) ?? ""
        resultChars = (try? c.decode(Int.self, forKey: .resultChars)) ?? 0
        resultTruncated = (try? c.decode(Bool.self, forKey: .resultTruncated)) ?? false
        messages = try? c.decode([AgentMessage].self, forKey: .messages)
        prompt = try? c.decode(AgentPrompt.self, forKey: .prompt)
    }

    /// Harness slug for a coding agent ("claude", "codex", "opencode", "agy"), works even on older backends.
    var harness: String {
        if !source.isEmpty { return source.lowercased() }
        let parts = id.split(separator: ":")
        if parts.first == "code", parts.count >= 3 { return String(parts[2]).lowercased() }
        let t = title.lowercased()
        if t.hasPrefix("claude") { return "claude" }
        if t.hasPrefix("codex") { return "codex" }
        if t.hasPrefix("opencode") { return "opencode" }
        if t.hasPrefix("agy") || t.hasPrefix("antigravity") { return "agy" }
        return ""
    }

    var kindLabel: String {
        switch kind {
        case "research": return "Research"
        case "task": return "Task"
        case "subagent": return "Subagent"
        case "briefing": return "Briefing"
        case "coding": return "Coding"
        case "chat", "": return "Chat"
        default: return kind.capitalized      // unknown future kind: show it, don't break
        }
    }

    var kindIcon: String {
        switch kind {
        case "research": return "antenna.radiowaves.left.and.right"
        case "task": return "clock.badge.checkmark"
        case "subagent": return "arrow.triangle.branch"
        case "briefing": return "newspaper"
        case "coding": return "chevron.left.forwardslash.chevron.right"
        default: return "bubble.left.and.bubble.right"
        }
    }
}

struct AgentMessage: Decodable, Hashable, Identifiable {
    var role: String
    var content: String
    var createdAt: String
    var tool: ToolInfo? = nil
    var images: [String]? = nil
    var messageID: String? = nil
    var id: String { messageID ?? (role + createdAt + String(content.prefix(24))) }

    enum CodingKeys: String, CodingKey { case role, content, createdAt = "created_at", tool, images, messageID = "message_id" }
}

/// One tool call's details: command / file / pattern, an edit's old and new text, and its output.
struct ToolInfo: Decodable, Hashable {
    var cmd, path, pattern, url, query, desc, prompt, old, new, out: String?
}

struct AgentsEnvelope: Decodable {
    var agents: [AgentRun]
    var count: Int
    var live: Int
    var kinds: [String]
}

struct AgentDetailEnvelope: Decodable { var agent: AgentRun }

struct PluginsResponse: Codable { var plugins: [Plugin] }

enum WorkspaceTab: String, CaseIterable, Identifiable {
    case chat, email, calendar, brain, memory, nightShift, notes, agents, tasks, skills, tools, plugins, aiCheck, research, inbox

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chat: return "Chats"
        case .email: return "Email"
        case .calendar: return "Calendar"
        case .brain: return "Brain"
        case .memory: return "Memory"
        case .nightShift: return "Night Shift"
        case .notes: return "Notes"
        case .tasks: return "Tasks"
        case .skills: return "Skills"
        case .agents: return "Agents"
        case .tools: return "Tools"
        case .plugins: return "Plugins"
        case .aiCheck: return "AI Check"
        case .research: return "Deep Research"
        case .inbox: return "Notifications"
        }
    }

    var icon: String {
        switch self {
        case .chat: return "bubble.left.and.bubble.right"
        case .email: return "envelope"
        case .calendar: return "calendar"
        case .brain: return "brain.head.profile"
        case .memory: return "brain.head.profile"
        case .nightShift: return "moon.stars"
        case .notes: return "note.text"
        case .tasks: return "clock.badge.checkmark"
        case .skills: return "graduationcap"
        case .agents: return "person.3.sequence"
        case .tools: return "wrench.and.screwdriver"
        case .plugins: return "puzzlepiece.extension"
        case .aiCheck: return "checkmark.shield"
        case .research: return "antenna.radiowaves.left.and.right"
        case .inbox: return "tray"
        }
    }
}

// MARK: - API Tools (custom callable APIs)

struct ToolsResponse: Decodable {
    var tools: [APITool]
}

struct APITool: Decodable, Identifiable, Hashable {
    var id: String
    var name: String
    var funcName: String?
    var baseURL: String?
    var hasKey: Bool?
    var method: String?
    var description: String?
    var isEnabled: Bool?

    enum CodingKeys: String, CodingKey {
        case id, name, method, description
        case funcName = "func_name"
        case baseURL = "base_url"
        case hasKey = "has_key"
        case isEnabled = "is_enabled"
    }
}

// MARK: - MCP servers (Model Context Protocol, stdio transport)

struct MCPServersResponse: Decodable {
    var servers: [MCPServer]
}

struct MCPServer: Decodable, Identifiable, Hashable {
    var id: String
    var name: String
    var command: String
    var args: String
    var enabled: Bool
    var tools: [String]
    var error: String?
    var permissionMode: String?

    enum CodingKeys: String, CodingKey {
        case id, name, command, args, enabled, tools, error
        case permissionMode = "permission_mode"
    }
}

// MARK: - Email

struct EmailListResponse: Decodable {
    var emails: [EmailSummary]
    var total: Int?
    var error: String?
}

struct EmailSummary: Decodable, Identifiable, Hashable {
    var uid: String
    var subject: String?
    var fromName: String?
    var fromAddress: String?
    var date: String?
    var isRead: Bool?
    var isFlagged: Bool?
    var hasAttachments: Bool?
    var cachedSummary: String?

    var id: String { uid }

    enum CodingKeys: String, CodingKey {
        case uid, subject, date
        case fromName = "from_name"
        case fromAddress = "from_address"
        case isRead = "is_read"
        case isFlagged = "is_flagged"
        case hasAttachments = "has_attachments"
        case cachedSummary = "cached_summary"
    }
}

struct EmailDetail: Decodable {
    var uid: String?
    var messageId: String?
    var subject: String?
    var fromName: String?
    var fromAddress: String?
    var to: String?
    var cc: String?
    var date: String?
    var references: String?
    var body: String?
    var bodyHtml: String?
    var attachments: [EmailAttachmentInfo]?
    var error: String?

    enum CodingKeys: String, CodingKey {
        case uid, subject, to, cc, date, body, references, attachments, error
        case messageId = "message_id"
        case fromName = "from_name"
        case fromAddress = "from_address"
        case bodyHtml = "body_html"
    }
}

struct EmailAttachmentInfo: Decodable, Identifiable, Hashable {
    var filename: String?
    var size: Int?
    var index: Int?
    var contentType: String?

    var id: String { "\(index ?? 0)-\(filename ?? "")" }

    enum CodingKeys: String, CodingKey {
        case filename, size, index
        case contentType = "content_type"
    }
}

struct FoldersResponse: Decodable {
    var folders: [String]
}

// MARK: - Calendar

struct EventsResponse: Decodable {
    var events: [CalEvent]
}

struct CalEvent: Decodable, Identifiable, Hashable {
    var uid: String
    var summary: String
    var dtstart: String
    var dtend: String
    var allDay: Bool?
    var location: String?
    var description: String?
    var calendarId: String?
    var color: String?

    var id: String { uid }

    enum CodingKeys: String, CodingKey {
        case uid, summary, dtstart, dtend, location, description, color
        case allDay = "all_day"
        case calendarId = "calendar_id"
    }

    var startDate: Date? { parseISO(dtstart) }
    var endDate: Date? { parseISO(dtend) }
}

struct EmailSourceInfo: Decodable, Identifiable, Hashable {
    var id: String
    var display: String?
    var type: String?
}

struct IntegrationStatus: Decodable {
    var configured: Bool
    var type: String?
    var display: String?
    var macosAuthorized: Bool?
    var sources: [EmailSourceInfo]?

    enum CodingKeys: String, CodingKey {
        case configured, type, display, sources
        case macosAuthorized = "macos_authorized"
    }
}

// parseISO is reached from computed properties evaluated inside SwiftUI body,
// so building formatters per call showed up in profiles. Configure once and
// never mutate — reads are safe concurrently, mutation is not.
private let isoFractional: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()

private let isoPlain: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f
}()

private let isoFallbacks: [DateFormatter] = ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd"].map {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = $0
    return f
}

/// True when the string ends in Z or a +hh:mm / -hhmm style UTC offset.
func hasExplicitOffset(_ s: String) -> Bool {
    s.range(of: #"(Z|[+-]\d{2}:?\d{2})$"#, options: .regularExpression) != nil
}

/// Backend dates come in several flavours: full ISO with/without Z,
/// or bare "yyyy-MM-dd" for all-day events. `zone` is used ONLY for strings with
/// no offset (legacy naive times); an explicit offset always wins. nil keeps this
/// device's zone.
func parseISO(_ s: String, in zone: TimeZone? = nil) -> Date? {
    if let d = isoFractional.date(from: s) { return d }
    if let d = isoPlain.date(from: s) { return d }
    for df in isoFallbacks {
        if let zone {
            // The shared formatters are never mutated; use a copy for a custom zone.
            let copy = DateFormatter()
            copy.locale = df.locale; copy.dateFormat = df.dateFormat; copy.timeZone = zone
            if let d = copy.date(from: s) { return d }
        } else if let d = df.date(from: s) { return d }
    }
    return nil
}

// MARK: - Memory (Brain)

struct LearnSkillsStatus: Decodable {
    var status: String
    var detail: String?
    var error: String?
    var skills: [String]?
}

struct MemoryResponse: Decodable {
    var memory: [MemoryEntry]
}

struct MemoryEntry: Decodable, Identifiable {
    var rawId: JSONValue?
    var text: String?
    var content: String?
    var category: String?
    var createdAt: String?
    var pinned: Bool?

    var id: String {
        if case .string(let s)? = rawId { return s }
        if case .number(let n)? = rawId { return String(Int(n)) }
        return text ?? UUID().uuidString
    }

    var displayText: String { text ?? content ?? "" }

    /// Stored category when meaningful; otherwise a keyword guess — the
    /// auto-extractor files most memories under "auto"/"general".
    /// ponytail: keyword buckets; swap for an LLM pass if these misfile too much
    var effectiveCategory: String {
        if let c = category?.lowercased(), !c.isEmpty, c != "auto", c != "general" { return c }
        let t = " " + displayText.lowercased() + " "
        if ["prefer", "likes ", "like ", "wants ", "style", "tone", "fan of", "avoid",
            "favourite", "favorite", "informal", "emoji"].contains(where: t.contains) { return "preference" }
        if ["build", "writing", "working on", "project", "essay", "site ", "app ",
            "server", "designing", "creating", "developing"].contains(where: t.contains) { return "project" }
        if ["friend", "mum ", "dad ", "brother", "sister", "wife", "girlfriend",
            "boyfriend", "partner", "colleague", " name is"].contains(where: t.contains) { return "person" }
        if ["meeting", "deadline", "appointment", "birthday", "event",
            "tomorrow", "next week"].contains(where: t.contains) { return "event" }
        if ["owns", "has a ", "has an ", "lives", "works at", "studies",
            "student", "is a "].contains(where: t.contains) { return "about" }
        return "fact"
    }

    enum CodingKeys: String, CodingKey {
        case rawId = "id"
        case text, content, category, pinned
        case createdAt = "created_at"
    }
}

// MARK: - Notes

struct NotesResponse: Decodable {
    var notes: [Note]
}

struct Note: Decodable, Identifiable {
    var id: String
    var title: String?
    var content: String?
    var items: [NoteChecklistItem]?
    var noteType: String?
    var color: String?
    var pinned: Bool?
    var dueDate: String?

    enum CodingKeys: String, CodingKey {
        case id, title, content, items, color, pinned
        case noteType = "note_type"
        case dueDate = "due_date"
    }
}

struct NoteChecklistItem: Decodable, Hashable {
    var text: String?
    var done: Bool?
}

// MARK: - Documents

struct DocsLibraryResponse: Decodable {
    var documents: [DocSummary]
    var total: Int?
}

struct DocSummary: Decodable, Identifiable, Hashable {
    var id: String
    var title: String?
    var language: String?
    var updatedAt: String?
    var versionCount: Int?
    var archived: Bool?

    enum CodingKeys: String, CodingKey {
        case id, title, language, archived
        case updatedAt = "updated_at"
        case versionCount = "version_count"
    }
}

struct DocDetail: Decodable {
    var id: String
    var title: String?
    var language: String?
    var currentContent: String?
    var versionCount: Int?

    enum CodingKeys: String, CodingKey {
        case id, title, language
        case currentContent = "current_content"
        case versionCount = "version_count"
    }
}

// MARK: - Loose JSON (for message metadata etc.)

enum JSONValue: Decodable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else if let o = try? c.decode([String: JSONValue].self) { self = .object(o) }
        else { self = .null }
    }

    subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    var doubleValue: Double? {
        if case .number(let n) = self { return n }
        if case .string(let s) = self { return Double(s) }
        return nil
    }

    var intValue: Int? { doubleValue.map { Int($0) } }

    var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    /// Best-effort display string for string-or-dict payload leaves.
    var displayText: String {
        if let s = stringValue { return s }
        for key in ["text", "headline", "summary", "title", "detail"] {
            if let s = self[key]?.stringValue { return s }
        }
        return ""
    }
}

// MARK: - AI Check (ZeroGPT)

struct AICheckResult: Decodable {
    var aiPercent: Double
    var humanPercent: Double?
    var aiWords: Int?
    var totalWords: Int?
    var flaggedSentences: [String]?
    var provider: String?

    enum CodingKeys: String, CodingKey {
        case aiPercent = "ai_percent"
        case humanPercent = "human_percent"
        case aiWords = "ai_words"
        case totalWords = "total_words"
        case flaggedSentences = "flagged_sentences"
        case provider
    }
}


// MARK: - Deep Research

struct ResearchLibraryResponse: Decodable {
    var research: [ResearchItem]
    var total: Int?
}

struct ResearchItem: Decodable, Identifiable, Hashable {
    var id: String
    var query: String
    var category: String?
    var sourceCount: Int?
    var status: String?
    var duration: FlexibleString?
    var completedAt: Double?

    enum CodingKeys: String, CodingKey {
        case id, query, category, status, duration
        case sourceCount = "source_count"
        case completedAt = "completed_at"
    }
}


// MARK: - Empty-segment detection (the "weird dashes" between tool rows)

/// True when stripped content is just punctuation/dash debris and should
/// not get its own card in the transcript.
func isDebrisContent(_ s: String) -> Bool {
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.isEmpty { return true }
    return t.range(of: #"^[\s\-—–_*•·.:,;>#`~|]+$"#, options: .regularExpression) != nil
}

// MARK: - Thinking extraction (<think>…</think> reasoning models)

struct ThinkingSplit {
    var thinking: String
    var body: String
    var inProgress: Bool   // unterminated <think> — model is still reasoning
}

func extractThinking(_ content: String) -> ThinkingSplit {
    let openTags = ["<think>", "<thinking>", "<｜think｜>"]
    let closeTags = ["</think>", "</thinking>", "</｜think｜>"]
    var body = content
    var thinkingParts: [String] = []
    var inProgress = false

    while true {
        let openings = openTags.compactMap { tag in body.range(of: tag).map { (tag, $0) } }
        guard let open = openings.min(by: { $0.1.lowerBound < $1.1.lowerBound }) else { break }
        let afterOpen = open.1.upperBound
        var bestClose: Range<String.Index>?
        for tag in closeTags {
            if let close = body.range(of: tag, range: afterOpen..<body.endIndex),
               bestClose.map({ close.lowerBound < $0.lowerBound }) ?? true {
                bestClose = close
            }
        }
        if let close = bestClose {
            thinkingParts.append(String(body[afterOpen..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines))
            body.removeSubrange(open.1.lowerBound..<close.upperBound)
        } else {
            thinkingParts.append(String(body[afterOpen...]).trimmingCharacters(in: .whitespacesAndNewlines))
            body.removeSubrange(open.1.lowerBound..<body.endIndex)
            inProgress = true
            break
        }
    }

    return ThinkingSplit(
        thinking: thinkingParts.filter { !$0.isEmpty }.joined(separator: "\n\n"),
        body: body.trimmingCharacters(in: .whitespacesAndNewlines),
        inProgress: inProgress)
}

// MARK: - Email documents (To/Subject/---/body shape)

struct EmailDocFields {
    var to = ""
    var cc = ""
    var subject = ""
    var inReplyTo = ""
    var references = ""
    var body = ""

    /// Parse the email-doc format: header lines, then ---, then body.
    static func parse(_ content: String) -> EmailDocFields? {
        guard content.range(of: #"(?im)^To:\s*"#, options: .regularExpression) != nil,
              content.range(of: #"(?im)^Subject:\s*"#, options: .regularExpression) != nil
        else { return nil }
        var f = EmailDocFields()
        let parts = content.components(separatedBy: "\n---\n")
        let header = parts[0]
        f.body = parts.count > 1 ? parts.dropFirst().joined(separator: "\n---\n") : ""
        for line in header.components(separatedBy: "\n") {
            let lower = line.lowercased()
            func val(_ prefix: String) -> String {
                String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            }
            if lower.hasPrefix("to:") { f.to = val("to:") }
            else if lower.hasPrefix("cc:") { f.cc = val("cc:") }
            else if lower.hasPrefix("subject:") { f.subject = val("subject:") }
            else if lower.hasPrefix("in-reply-to:") { f.inReplyTo = val("in-reply-to:") }
            else if lower.hasPrefix("references:") { f.references = val("references:") }
            else if !line.trimmingCharacters(in: .whitespaces).isEmpty && parts.count == 1 {
                // No --- separator: everything after headers is body
                f.body += (f.body.isEmpty ? "" : "\n") + line
            }
        }
        return f
    }

    func serialize() -> String {
        var head = "To: \(to)"
        if !cc.isEmpty { head += "\nCc: \(cc)" }
        head += "\nSubject: \(subject)"
        if !inReplyTo.isEmpty { head += "\nIn-Reply-To: \(inReplyTo)" }
        if !references.isEmpty { head += "\nReferences: \(references)" }
        return head + "\n---\n" + body
    }
}

// MARK: - Scheduled tasks

struct TasksResponse: Decodable {
    var tasks: [TaskItem]
}

struct TaskItem: Decodable, Identifiable, Hashable {
    var id: String
    var name: String?
    var prompt: String?
    var taskType: String?
    var schedule: String?
    var scheduledTime: String?
    var nextRun: String?
    var lastRun: String?
    var status: String?
    var permissionMode: String?
    var repeatDay: Int?
    var codingAgent: String?, codingRepo: String?, codingHost: String?, codingModel: String?, codingStatus: String?

    enum CodingKeys: String, CodingKey {
        case id, name, prompt, schedule, status
        case codingAgent = "coding_agent", codingRepo = "coding_repo", codingHost = "coding_host"
        case codingModel = "coding_model", codingStatus = "coding_status"
        case taskType = "task_type"
        case scheduledTime = "scheduled_time"
        case nextRun = "next_run"
        case lastRun = "last_run"
        case permissionMode = "permission_mode"
        case repeatDay = "repeat_day"
    }
    var isCoding: Bool { !(codingAgent ?? "").isEmpty }
}

// MARK: - Filesystem browse (folder picker)

struct FSEntry: Identifiable, Hashable {
    var name: String
    var isDir: Bool
    var id: String { name }
}

// MARK: - Endpoint model visibility

struct EndpointModelInfo: Decodable, Identifiable {
    var id: String
    var display: String?
    var isHidden: Bool?

    enum CodingKeys: String, CodingKey {
        case id, display
        case isHidden = "is_hidden"
    }
}

/// A message the backend is holding for a busy coding agent; `id` is the message id the app sent it with.
struct QueuedMessage: Codable, Hashable {
    var id: String
    var text: String
    var images: Int
}
