import SwiftUI
import AppKit

extension Notification.Name {
    /// Object: String. Replaces the composer text (edit-last-message, chips).
    static let chatFillComposer = Notification.Name("JoeBro.chatFillComposer")
    static let jbOpenModelPicker = Notification.Name("JoeBro.openModelPicker")
}

enum ChatKey { case up, down, enter, tab, escape }

/// One row in the slash list: a built-in command or a skill.
struct ChatSlashItem: Identifiable, Equatable {
    /// action runs at once; menu opens its options; option is one choice of a menu.
    enum Kind: Equatable { case action, skill, menu, option }
    let name: String
    var label: String = ""
    var kind: Kind = .action
    var parent: String = ""
    var value: String = ""
    var current = false
    var id: String { "\(kind):\(parent):\(name)" }
}

/// Skills, fetched lazily and cached for a minute.
@MainActor @Observable
final class ChatSlashSource {
    static let shared = ChatSlashSource()
    private(set) var skills: [ChatSlashItem] = []
    private var loadedAt: Date?
    private var loading = false

    func refresh() {
        if let t = loadedAt, Date().timeIntervalSince(t) < 60 { return }
        guard !loading else { return }
        loading = true
        Task {
            defer { loading = false }
            guard let v: JSONValue = try? await APIClient.shared.getJSON("api/skills") else { return }
            let list = v["skills"]?.arrayValue ?? []
            skills = list.compactMap { s in
                let status = s["status"]?.stringValue ?? "active"
                guard status != "disabled" && status != "archived" else { return nil }
                guard let n = s["name"]?.stringValue ?? s["id"]?.stringValue else { return nil }
                return ChatSlashItem(name: n.replacingOccurrences(of: " ", with: "-"),
                                     label: s["description"]?.stringValue ?? "", kind: .skill)
            }
            loadedAt = Date()
        }
    }

    /// Skills matching a typed "/query" (the agent composer's skill suggestions).
    @MainActor func matches(_ query: String) -> [ChatSlashItem] {
        let q = query.lowercased()
        if q.isEmpty { return skills }
        return skills.filter { $0.name.lowercased().hasPrefix(q) }
            + skills.filter { !$0.name.lowercased().hasPrefix(q) && $0.name.lowercased().contains(q) }
    }
}

extension AppStore {
    /// Puts a user message back in the composer as a new draft. Nothing is
    /// deleted; sending it adds a new message.
    func beginEdit(_ message: Message) {
        NotificationCenter.default.post(name: .chatFillComposer, object: message.content)
    }
}

/// Floating suggestion list above the composer.
struct ChatSlashPopover: View {
    let items: [ChatSlashItem]
    let selected: Int
    var onHover: (Int) -> Void
    var onPick: (ChatSlashItem) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 1) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                        row(item, selected: i == selected)
                            .id(item.id)
                            .onHover { if $0 { onHover(i) } }
                            .onTapGesture { onPick(item) }
                    }
                }
                .padding(5)
            }
            .scrollIndicators(.never)
            .frame(maxHeight: 420)
            .fixedSize(horizontal: false, vertical: true)
            .onChange(of: selected) {
                if items.indices.contains(selected) { proxy.scrollTo(items[selected].id) }
            }
        }
        .frame(width: 460)
        .jbFloating()
    }

    private func row(_ item: ChatSlashItem, selected: Bool) -> some View {
        HStack(spacing: 8) {
            if item.kind == .option {
                Text(item.label.isEmpty ? item.name : item.label)
                    .font(.jb(13, .medium))
                    .foregroundStyle(JB.ink)
            } else {
                Text("/" + item.name)
                    .font(.jb(12.5, .medium))
                    .foregroundStyle(JB.ink)
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: 230, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
            }
            if item.kind == .skill && item.label.isEmpty {
                JBChip(text: "skill")
            } else if item.kind != .option, !item.label.isEmpty {
                Text(item.label)
                    .font(.jb(11))
                    .foregroundStyle(JB.ink3)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if item.current { Image(systemName: "checkmark").font(.jb(11, .semibold)).foregroundStyle(JB.accent) }
            if item.kind == .menu { Image(systemName: "chevron.right").font(.jb(10, .semibold)).foregroundStyle(JB.ink3) }
            else if selected { JBKbd("↩") }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .jbHoverRow(selected: selected)
        .contentShape(Rectangle())
    }
}
