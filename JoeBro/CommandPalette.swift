import SwiftUI
import AppKit

extension Notification.Name {
    static let jbOpenPalette = Notification.Name("jbOpenPalette")
    static let jbToggleSidebar = Notification.Name("jbToggleSidebar")
}

private struct PaletteItem: Identifiable {
    enum Kind { case chat, panel, action }
    let id: String
    let title: String
    let icon: String
    var meta: String? = nil
    var kbd: String? = nil
    let kind: Kind
    let run: () -> Void
}

/// Floating ⌘K palette: panels, recent chats and actions with fuzzy filtering.
struct CommandPalette: View {
    @Environment(AppStore.self) private var store
    @Binding var isPresented: Bool
    var toggleSidebar: () -> Void
    @State private var query = ""
    @State private var selected = 0
    @FocusState private var focused: Bool

    /// T3-style: your threads (the Personal Agent and every agent) plus a few actions. Lean has no other panels.
    private var items: [PaletteItem] {
        let close = { isPresented = false }
        let nav = AgentNav.shared
        let personal = PaletteItem(id: "personal", title: "Personal Agent", icon: "face.smiling", meta: "agent", kind: .chat) {
            close(); nav.close(); store.select(personalSessionID); store.activeTab = .chat
        }
        var agents: [PaletteItem] = nav.runs.filter { $0.kind != "subagent" }.prefix(40).map { r in
            let title = r.taskTitle.isEmpty ? r.title : r.taskTitle
            let folder = (r.cwd as NSString).lastPathComponent
            return PaletteItem(id: "agent-" + r.id, title: title.isEmpty ? "Agent" : title, icon: "terminal",
                               meta: folder.isEmpty ? nil : folder, kind: .chat) {
                close(); store.activeTab = .chat; nav.open(r.id)
            }
        }
        if query.isEmpty { agents = Array(agents.prefix(8)) }
        let actions: [PaletteItem] = [
            PaletteItem(id: "new", title: "New agent", icon: "plus", kbd: "⌘N", kind: .action) {
                close(); NotificationCenter.default.post(name: .jbNewCodingAgent, object: nil)
            },
            PaletteItem(id: "settings", title: "Settings", icon: "gearshape", kbd: "⌘,", kind: .action) {
                close(); NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            },
            PaletteItem(id: "sidebar", title: "Toggle sidebar", icon: "sidebar.left", kbd: "⌘\\", kind: .action) {
                close(); toggleSidebar()
            },
        ]
        let all = [personal] + agents + actions
        if query.isEmpty { return all }
        return all.compactMap { item -> (PaletteItem, Int)? in
            Self.score(query, item.title + " " + (item.meta ?? "")).map { (item, $0) }
        }
        .sorted { $0.1 > $1.1 }
        .map(\.0)
    }

    /// Subsequence match: higher is better; nil when the query isn't contained.
    private static func score(_ q: String, _ text: String) -> Int? {
        let q = Array(q.lowercased()), t = Array(text.lowercased())
        var qi = 0, score = 0, prev = -2
        for (i, ch) in t.enumerated() where qi < q.count && ch == q[qi] {
            score += 1
            if i == prev + 1 { score += 3 }
            if i == 0 || t[i - 1] == " " { score += 4 }
            prev = i
            qi += 1
        }
        guard qi == q.count else { return nil }
        return score * 10 - t.count
    }

    var body: some View {
        let list = items
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(JB.ink3)
                TextField("Jump to an agent or action", text: $query)
                    .textFieldStyle(.plain)
                    .font(.jb(15))
                    .focused($focused)
                    .onSubmit { run(list) }
                    .onKeyPress(.downArrow) { move(1, count: list.count); return .handled }
                    .onKeyPress(.upArrow) { move(-1, count: list.count); return .handled }
                    .onKeyPress(.escape) { isPresented = false; return .handled }
                JBKbd("esc")
            }
            .padding(.horizontal, 14)
            .frame(height: 48)
            Rectangle().fill(JB.line).frame(height: 1)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 1) {
                        if list.isEmpty {
                            Text("No matches")
                                .font(.jb(13))
                                .foregroundStyle(JB.ink3)
                                .padding(.vertical, 20)
                        }
                        ForEach(Array(list.enumerated()), id: \.element.id) { idx, item in
                            row(item, selected: idx == selected)
                                .id(item.id)
                                .onTapGesture { item.run() }
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 360)
                .onChange(of: selected) { _, new in
                    if list.indices.contains(new) { proxy.scrollTo(list[new].id) }
                }
            }
        }
        .frame(width: 560)
        .jbFloating(radius: JB.rCard + 4)
        .onAppear { focused = true }
        .onChange(of: query) { _, _ in selected = 0 }
    }

    private func row(_ item: PaletteItem, selected: Bool) -> some View {
        HStack(spacing: 10) {
            JBSymbol(name: item.icon, size: 14)
                .foregroundStyle(selected ? JB.ink : JB.ink2)
                .frame(width: 20)
            Text(item.title)
                .font(.jb(13))
                .foregroundStyle(JB.ink)
                .lineLimit(1)
            Spacer(minLength: 8)
            if let kbd = item.kbd { JBKbd(kbd) }
            else if item.kind == .chat, let meta = item.meta { Text(meta).font(.jb(10.5)).foregroundStyle(JB.ink3).lineLimit(1) }
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .contentShape(Rectangle())
        .jbHoverRow(selected: selected)
    }

    private func move(_ d: Int, count: Int) {
        guard count > 0 else { return }
        selected = (selected + d + count) % count
    }

    private func run(_ list: [PaletteItem]) {
        guard list.indices.contains(selected) else { return }
        list[selected].run()
    }
}
