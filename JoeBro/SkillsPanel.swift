import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Editor sheet

struct SkillDraft: Identifiable {
    var id = UUID()
    var skillID: String?
    var name = ""
    var description = ""
    var category = "general"
    var whenToUse = ""
    var procedure = ""

    init() {}

    init(from s: JSONValue) {
        skillID = s["id"]?.stringValue
        name = s["name"]?.stringValue ?? ""
        description = s["description"]?.stringValue ?? ""
        category = s["category"]?.stringValue ?? "general"
        whenToUse = s["when_to_use"]?.stringValue ?? ""
        procedure = s["procedure"]?.stringValue ?? ""
    }
}

struct SkillEditorSheet: View {
    @State var draft: SkillDraft
    let onSaved: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(draft.skillID == nil ? "New Skill" : "Edit Skill")
                    .font(.jb(14, .semibold))
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(.jbGhost)
                Button { save() } label: {
                    if saving { JBSpinner(size: 12, tint: JB.onAccent) }
                    else { Text(draft.skillID == nil ? "Add" : "Save") }
                }
                .buttonStyle(.jbPrimary)
                .tint(JB.accent)
                .keyboardShortcut(.defaultAction)
                .disabled(saving || draft.name.isEmpty || draft.procedure.isEmpty)
            }
            .padding(14)
            Rectangle().fill(JB.line).frame(height: 1)
            Form {
                TextField("Name", text: $draft.name)
                TextField("Description", text: $draft.description)
                TextField("Category", text: $draft.category)
                TextField("When to use", text: $draft.whenToUse, axis: .vertical)
                    .lineLimit(2...4)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Procedure").jbEyebrow()
                    // Fixed-height TextEditor so a long procedure scrolls inside
                    // the field instead of stretching the whole sheet.
                    TextEditor(text: $draft.procedure)
                        .font(.jb(12))
                        .frame(height: 240)
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .overlay(RoundedRectangle(cornerRadius: JB.rControl, style: .continuous).strokeBorder(JB.line, lineWidth: 1))
                }
                if let error {
                    Text(error).font(.jbCaption).foregroundStyle(JB.danger)
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 520, height: 520)
    }

    private func save() {
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                let body: [String: Any] = [
                    "name": draft.name, "description": draft.description,
                    "category": draft.category, "when_to_use": draft.whenToUse,
                    "procedure": draft.procedure, "source": "user",
                ]
                if let id = draft.skillID {
                    _ = try await APIClient.shared.sendJSON("api/skills/\(id)", method: "PUT", body: body)
                } else {
                    _ = try await APIClient.shared.sendJSON("api/skills/add", body: body)
                }
                await onSaved()
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

// MARK: - Generate with AI

struct GenerateSkillSheet: View {
    var initialPrompt = ""
    let onSaved: () async -> Void
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var prompt = ""
    @State private var generating = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label { Text("Generate skill") } icon: { JBIcon(.spark, size: 14) }
                    .font(.jb(14, .semibold))
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(.jbGhost)
                Button {
                    generate()
                } label: {
                    if generating { JBSpinner(size: 12, tint: JB.onAccent) }
                    else { Text("Generate") }
                }
                .buttonStyle(.jbPrimary)
                .tint(JB.accent)
                .disabled(generating || prompt.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(14)
            Rectangle().fill(JB.line).frame(height: 1)
            Form {
                TextField("Describe the skill — e.g. \"how to review a pull request\"",
                          text: $prompt, axis: .vertical)
                    .lineLimit(4...8)
                if let error {
                    Text(error).font(.jbCaption).foregroundStyle(JB.danger)
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 480, height: 300)
        .onAppear {
            // Launched from the quick-add capsule: prefill and draft at once.
            if !initialPrompt.isEmpty && prompt.isEmpty {
                prompt = initialPrompt
                generate()
            }
        }
    }

    private func generate() {
        generating = true
        error = nil
        Task {
            defer { generating = false }
            do {
                let skill = try await generateSkillJSON(prompt: prompt)
                _ = try await APIClient.shared.sendJSON("api/skills/add", body: skill)
                await onSaved()
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    /// Drafts the skill via a throwaway chat turn on the user's DEFAULT
    /// model (the designated background-jobs model), then parses the
    /// strict-JSON reply. Falls back to the current chat model.
    private func generateSkillJSON(prompt: String) async throws -> [String: Any] {
        var model = store.selectedModel
        if let prefs = try? await APIClient.shared.getPrefs(),
           let dm = prefs["default_model"]?.stringValue,
           let dep = prefs["default_endpoint_id"]?.stringValue,
           let match = store.models.first(where: { $0.modelID == dm && $0.endpointID == dep }) {
            model = match
        }
        let session = try await APIClient.shared.createSession(
            name: "__skillgen__", model: model?.modelID ?? "",
            endpointURL: model?.endpointURL ?? "", endpointID: model?.endpointID ?? "")
        defer { Task { try? await APIClient.shared.deleteSession(session.id) } }

        let instruction = """
        Write an agent skill for this request: "\(prompt)".
        Reply with STRICT JSON only, no prose, shaped exactly:
        {"name": "...", "description": "...", "category": "...", "when_to_use": "...", "procedure": "... (markdown steps)"}
        """
        let r = try await APIClient.shared.postForm("api/chat", fields: [
            "message": instruction, "session": session.id,
        ])
        guard let text = r["response"] as? String else { throw APIError.badResponse }
        // Extract the JSON object from the reply
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}") else {
            throw APIError.http(422, "Model didn't return JSON")
        }
        let json = String(text[start...end])
        guard let data = json.data(using: .utf8),
              var obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError.http(422, "Couldn't parse the generated skill")
        }
        obj["source"] = "ai-generated"
        return obj
    }
}


/// Email-style selectable row shell: hover checkbox, accent when checked,
/// bounce + shadow — shared look for skills/memories batches.
struct SkillRowShell<Content: View>: View {
    let id: String
    let checked: Bool
    let selecting: Bool
    let onToggleCheck: () -> Void
    @ViewBuilder var content: Content
    @State private var hovering = false

    var body: some View {
        // The checkbox slot is ALWAYS reserved — conditionally inserting it
        // reflowed the row under the pointer and made the circle flicker.
        let showCheck = selecting || hovering || checked
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                .font(.jb(15))
                .foregroundStyle(checked ? JB.accent : JB.ink3)
                .frame(width: 24, height: 24, alignment: .center)
                .padding(.top, -3)
                .contentShape(Rectangle())
                .onTapGesture(perform: onToggleCheck)
                .opacity(showCheck ? 1 : 0)
                .allowsHitTesting(showCheck)
            content
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: JB.rCard, style: .continuous)
                .fill(checked ? JB.accentSoft : hovering ? JB.hover : JB.raised)
        }
        .overlay {
            RoundedRectangle(cornerRadius: JB.rCard, style: .continuous)
                .strokeBorder(checked ? JB.accent.opacity(0.4) : JB.line, lineWidth: 1)
        }
        .animation(JB.snap, value: checked)
        .onHover { h in withAnimation(JB.fade) { hovering = h } }
    }
}

/// Stable list identity for skill rows — position-based identity made
/// SwiftUI recycle row state (hover/checkbox) across the wrong skills.
private extension JSONValue {
    var skillRowID: String {
        self["id"]?.stringValue ?? self["name"]?.stringValue ?? ""
    }
}


/// Point the default model at a folder of source material (past papers,
/// analyses, templates…) — it studies the documents and saves skill(s) that
/// teach it to produce the same kind of work.
struct LearnSkillsSheet: View {
    let onSaved: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var folder: URL?
    @State private var running = false
    @State private var detail = ""
    @State private var made: [String] = []
    @State private var error: String?
    private let sourceDevice = Flavor.deviceName

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label { Text("Learn from sources") } icon: { JBIcon(.skills, size: 14) }
                    .font(.jb(14, .semibold))
                Spacer()
                Button(made.isEmpty ? "Cancel" : "Done") { dismiss() }.keyboardShortcut(.cancelAction)
                if made.isEmpty {
                    Button {
                        start()
                    } label: {
                        if running { JBSpinner(size: 12, tint: JB.onAccent) } else { Text("Learn") }
                    }
                    .buttonStyle(.jbPrimary)
                    .tint(JB.accent)
                    .disabled(folder == nil || running)
                }
            }
            .padding(14)
            Rectangle().fill(JB.line).frame(height: 1)
            Form {
                HStack {
                    Text(folder?.path ?? "No folder selected")
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(folder == nil ? JB.ink3 : JB.ink)
                    Spacer()
                    Button("Choose folder…") { pick() }.disabled(running)
                }
                if running {
                    HStack(spacing: 8) {
                        JBSpinner()
                        Text(detail.isEmpty ? "Working" : detail).font(.jb(11)).foregroundStyle(JB.ink2)
                    }
                }
                if !made.isEmpty {
                    Label("Learned: " + made.joined(separator: ", "), systemImage: "checkmark")
                        .font(.jbCaption)
                        .foregroundStyle(JB.live)
                }
                if let error {
                    Text(error).font(.jbCaption).foregroundStyle(JB.danger)
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 500, height: 320)
    }

    private func pick() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK { folder = panel.url }
    }

    private func start() {
        guard let folder else { return }
        error = nil
        running = true
        Task {
            defer { running = false }
            do {
                let job = try await APIClient.shared.learnSkills(path: folder.path, device: sourceDevice)
                while true {
                    try await Task.sleep(for: .seconds(2))
                    let s = try await APIClient.shared.learnSkillsStatus(job: job)
                    detail = s.detail ?? ""
                    if s.status == "done" {
                        made = s.skills ?? []
                        await onSaved()
                        return
                    }
                    if s.status == "error" {
                        self.error = s.error ?? "Learning failed."
                        return
                    }
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
