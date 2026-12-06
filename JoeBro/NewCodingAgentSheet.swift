import AppKit
import SwiftUI

/// T3 Code-inspired coding agent launcher:
/// Pick New vs Resume, choose This Mac or Pi (Personal) / linked host, browse or search folders,
/// pick harness + model + permissions + optional git worktree, and launch directly into a native PTY.
struct NewCodingAgentSheet: View {
    var initialRepo: String = ""
    var initialPrompt: String = ""
    var onStarted: (String?) -> Void
    @Environment(\.dismiss) private var dismiss

    private enum Mode: String, CaseIterable { case fresh = "New", resume = "Resume" }

    private struct Session: Identifiable, Hashable {
        let id: String, repo: String, host: String, agent: String, summary: String, branch: String, at: String, resumeID: String
    }

    private struct HarnessInfo: Identifiable, Hashable {
        let id: String, name: String, installed: Bool
    }

    private struct RecentFolder: Identifiable, Hashable {
        var id: String { host + "|" + path }
        let path: String, host: String, branch: String
    }

    @State private var mode: Mode = .fresh
    @State private var hosts: [NightHost] = []
    @State private var localHost = ""
    @State private var harnesses: [HarnessInfo] = [
        .init(id: "claude", name: "Claude Code", installed: true),
        .init(id: "codex", name: "Codex", installed: true),
        .init(id: "opencode", name: "OpenCode", installed: true),
        .init(id: "agy", name: "Antigravity", installed: true),
    ]
    @State private var serverModels: [String: [CodingModelOption]] = [:]
    @State private var recentFolders: [RecentFolder] = []
    @State private var sessions: [Session] = []

    @State private var host = ""
    @State private var repo = ""
    @State private var query = ""
    @State private var showBrowser = false
    @State private var browsePath = ""
    @State private var browseEntries: [FSEntry] = []
    @State private var browseLoading = false
    @State private var browseError: String?

    @State private var agent = "claude"
    @State private var model = ""
    @State private var customModelOpen = false
    @State private var customModelText = ""
    @State private var permission = "edits"
    @State private var worktree = false
    @State private var prompt = ""
    @State private var selectedResume: Session?
    @State private var resumeQuery = ""

    @State private var busy = false
    @State private var loading = true
    @State private var error: String?

    private static let piNextcloudRoot = "/mnt/nextcloud/data/joe/files"

    private var isLocalMac: Bool {
        let h = host.lowercased()
        if h.isEmpty || h == localHost.lowercased() || h == "mac" || h == "this-mac" || h == "local" { return true }
        if Flavor.isPersonal && !Flavor.deviceName.isEmpty && h == Flavor.deviceName.lowercased() { return true }
        return false
    }

    private var isPiHost: Bool {
        let h = host.lowercased()
        return h == "pi" || h == "raspi" || h == "server"
    }

    private var folder: String { repo.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var hostFolders: [RecentFolder] {
        var seen = Set<String>()
        var out: [RecentFolder] = []
        for f in recentFolders {
            if !host.isEmpty && !f.host.isEmpty && f.host.lowercased() != host.lowercased() { continue }
            if seen.insert(f.path).inserted { out.append(f) }
        }
        for s in sessions {
            if !host.isEmpty && !s.host.isEmpty && s.host.lowercased() != host.lowercased() { continue }
            guard !s.repo.isEmpty, !s.repo.hasPrefix("/tmp/"), !s.repo.contains("/scratchpad") else { continue }
            if seen.insert(s.repo).inserted { out.append(.init(path: s.repo, host: s.host, branch: s.branch)) }
        }
        return out
    }

    private var filteredFolders: [RecentFolder] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let list = q.isEmpty ? hostFolders : hostFolders.filter { $0.path.lowercased().contains(q) }
        return Array(list.prefix(6))
    }

    private var typedPath: String? {
        let q = query.trimmingCharacters(in: .whitespaces)
        return (q.hasPrefix("/") || q.hasPrefix("~")) && !hostFolders.contains(where: { $0.path == q }) ? q : nil
    }

    private var modelOptions: [CodingModelOption] {
        CodingAgentModelPresets.options(for: agent, current: model, server: serverModels[agent])
    }

    private var resumableSessions: [Session] {
        func norm(_ p: String) -> String { p.count > 1 && p.hasSuffix("/") ? String(p.dropLast()) : p }
        let q = resumeQuery.trimmingCharacters(in: .whitespaces).lowercased()
        return sessions.filter { s in
            guard !s.resumeID.isEmpty else { return false }
            if !host.isEmpty && !s.host.isEmpty && s.host.lowercased() != host.lowercased() { return false }
            if !q.isEmpty {
                return s.repo.lowercased().contains(q) || s.summary.lowercased().contains(q) || s.agent.lowercased().contains(q)
            }
            return true
        }.sorted { a, b in
            let aMatch = !folder.isEmpty && norm(a.repo) == norm(folder)
            let bMatch = !folder.isEmpty && norm(b.repo) == norm(folder)
            if aMatch != bMatch { return aMatch }
            return a.at > b.at
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: JB.s4) {
            headerBar
            if hosts.count > 1 || Flavor.isPersonal { hostPickerBar }
            if mode == .fresh {
                harnessBar
                folderSection
                composerCard
            } else {
                resumeSection
            }
            if let error {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.jb(11))
                    Text(error).font(.jb(12)).lineLimit(3)
                }
                .foregroundStyle(JB.danger)
            }
            footerBar
        }
        .padding(JB.s5)
        .frame(width: 600)
        .task { await load() }
        .onChange(of: host) { _, _ in
            showBrowser = false
            browseEntries = []
            query = ""
            if let first = hostFolders.first?.path {
                repo = first
            } else if isPiHost {
                repo = Self.piNextcloudRoot
            } else {
                repo = ""
            }
        }
        .onChange(of: agent) { _, _ in model = "" }
        .alert("Custom model", isPresented: $customModelOpen) {
            TextField("Model slug (e.g. opus, provider/model)", text: $customModelText)
            Button("Use") {
                model = customModelText.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Leave empty to use the harness's default model.")
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                JBIcon(.coding, size: 15).foregroundStyle(JB.accent)
                Text("Coding Agent").font(.jb(17, .semibold)).tracking(-0.2)
            }
            Spacer()
            Picker("", selection: $mode) {
                ForEach(Mode.allCases, id: \.self) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 170)
        }
    }

    // MARK: - Host Picker (This Mac / Pi in Personal, or linked hosts)

    private var hostPickerBar: some View {
        HStack(spacing: 8) {
            Text("Where").font(.jb(12, .semibold)).foregroundStyle(JB.ink2)
            HStack(spacing: 4) {
                ForEach(effectiveHosts) { h in
                    let sel = host.lowercased() == h.id.lowercased()
                    Button { host = h.id } label: {
                        HStack(spacing: 6) {
                            Image(systemName: hostIcon(h)).font(.jb(11))
                            Text(h.label).font(.jb(12, .medium))
                            if h.up == false {
                                Text("offline").font(.jb(10)).foregroundStyle(JB.ink3)
                            }
                        }
                        .padding(.horizontal, 10).frame(height: 28)
                        .foregroundStyle(sel ? JB.accent : JB.ink2)
                        .background(RoundedRectangle(cornerRadius: JB.rControl, style: .continuous)
                            .fill(sel ? JB.accent.opacity(0.14) : JB.raised))
                        .overlay(RoundedRectangle(cornerRadius: JB.rControl, style: .continuous)
                            .strokeBorder(sel ? JB.accent.opacity(0.45) : JB.line, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
            Spacer()
        }
    }

    private var effectiveHosts: [NightHost] {
        var list = hosts
        #if PERSONAL
        let macID = Flavor.deviceName.isEmpty ? (localHost.isEmpty ? "macbook" : localHost) : Flavor.deviceName
        if !list.contains(where: { $0.id.lowercased().contains("mac") || $0.label.lowercased().contains("mac") }) {
            list.insert(NightHost(id: macID, name: "This Mac", local: true, up: true), at: 0)
        }
        if !list.contains(where: { $0.id.lowercased() == "pi" || $0.id.lowercased() == "server" || $0.label.lowercased().contains("pi") }) {
            list.append(NightHost(id: "pi", name: "Pi", local: false, up: true))
        }
        #endif
        return list
    }

    private func hostIcon(_ h: NightHost) -> String {
        let id = h.id.lowercased()
        if id == "pi" || id == "raspi" || id == "server" { return "server.rack" }
        if id.contains("mac") || id == localHost.lowercased() { return "laptopcomputer" }
        return "desktopcomputer"
    }

    // MARK: - Harness Pill Bar (T3 style)

    private var harnessBar: some View {
        HStack(spacing: 6) {
            ForEach(harnesses) { h in
                let sel = agent == h.id
                Button { agent = h.id } label: {
                    HStack(spacing: 7) {
                        ProviderLogoView(model: h.id, size: 13)
                        Text(h.name).font(.jb(12.5, sel ? .semibold : .medium)).lineLimit(1)
                        if isLocalMac {
                            Circle()
                                .fill(h.installed ? JB.live : JB.ink3.opacity(0.4))
                                .frame(width: 6, height: 6)
                        }
                    }
                    .padding(.horizontal, 11).frame(height: 32)
                    .frame(maxWidth: .infinity)
                    .foregroundStyle(sel ? JB.ink : (h.installed || !isLocalMac ? JB.ink2 : JB.ink3))
                    .background(RoundedRectangle(cornerRadius: JB.rControl + 1, style: .continuous)
                        .fill(sel ? JB.accent.opacity(0.14) : JB.raised))
                    .overlay(RoundedRectangle(cornerRadius: JB.rControl + 1, style: .continuous)
                        .strokeBorder(sel ? JB.accent.opacity(0.55) : JB.line, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help(isLocalMac && !h.installed ? "\(h.name) CLI not found in PATH" : h.name)
            }
        }
    }

    // MARK: - Folder Section (Browse + Search + Recent + Pi Remote Browser)

    private var folderSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Project folder").font(.jb(12, .semibold)).foregroundStyle(JB.ink2)
                if !folder.isEmpty {
                    Text(folder)
                        .font(.jbMono(11)).foregroundStyle(JB.ink3)
                        .lineLimit(1).truncationMode(.head)
                }
                Spacer()
                if isLocalMac {
                    Button { chooseLocalFolder() } label: {
                        Label("Browse…", systemImage: "folder.badge.plus").font(.jb(11.5, .medium))
                    }
                    .buttonStyle(.jbGhost)
                }
                Button {
                    showBrowser.toggle()
                    if showBrowser {
                        let start = !folder.isEmpty ? folder : (isPiHost ? Self.piNextcloudRoot : NSHomeDirectory())
                        Task { await loadBrowser(start) }
                    }
                } label: {
                    Label(showBrowser ? "Recent" : (isPiHost ? "Browse Pi" : "Folders"), systemImage: showBrowser ? "clock" : "folder")
                        .font(.jb(11.5, .medium))
                }
                .buttonStyle(.jbGhost)
            }

            if showBrowser {
                inlineBrowser
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").font(.jb(12)).foregroundStyle(JB.ink3)
                        TextField(isPiHost ? "Search Pi folders or paste a path…" : "Search recent folders or paste a path…", text: $query)
                            .textFieldStyle(.plain).font(.jb(13))
                            .onSubmit {
                                if let p = typedPath { repo = p; query = "" }
                                else if let f = filteredFolders.first { repo = f.path; query = "" }
                            }
                        if !query.isEmpty {
                            Button { query = "" } label: { Image(systemName: "xmark.circle.fill").font(.jb(11)).foregroundStyle(JB.ink3) }
                                .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10).frame(height: 34)
                    Rectangle().fill(JB.line).frame(height: 1)
                    VStack(spacing: 1) {
                        if let p = typedPath { folderRow(path: p, branch: "", title: "Use this path") }
                        if !folder.isEmpty && !filteredFolders.contains(where: { $0.path == folder }) && typedPath != folder {
                            folderRow(path: folder, branch: "", title: nil)
                        }
                        ForEach(filteredFolders) { f in folderRow(path: f.path, branch: f.branch, title: nil) }
                        if filteredFolders.isEmpty && typedPath == nil && folder.isEmpty {
                            Text(isLocalMac ? "No recent folders yet. Click Browse… or paste a path." : "No recent folders on this device. Click Browse or paste a path.")
                                .font(.jb(12)).foregroundStyle(JB.ink3)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                        }
                    }
                    .padding(4)
                }
                .background(RoundedRectangle(cornerRadius: JB.rCard, style: .continuous).fill(JB.raised))
                .overlay(RoundedRectangle(cornerRadius: JB.rCard, style: .continuous).strokeBorder(JB.line, lineWidth: 1))
            }
        }
    }

    private var inlineBrowser: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { Task { await loadBrowser(parentOf(browsePath)) } } label: {
                    Image(systemName: "chevron.up").font(.jb(11, .semibold))
                }
                .buttonStyle(.plain)
                .disabled(browsePath.isEmpty || browsePath == "/")
                Text(browsePath.isEmpty ? "/" : browsePath)
                    .font(.jbMono(11)).foregroundStyle(JB.ink2)
                    .lineLimit(1).truncationMode(.head)
                Spacer()
                if browseLoading { JBSpinner() }
                Button("Select") {
                    if !browsePath.isEmpty { repo = browsePath }
                    showBrowser = false
                }
                .buttonStyle(.jbSecondary)
                .disabled(browsePath.isEmpty)
            }
            .padding(.horizontal, 10).frame(height: 34)
            Rectangle().fill(JB.line).frame(height: 1)
            if let browseError {
                Text(browseError).font(.jb(11.5)).foregroundStyle(JB.danger).padding(10)
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(browseEntries) { entry in
                            let full = joinPath(browsePath, entry.name)
                            HStack(spacing: 8) {
                                Button { Task { await loadBrowser(full) } } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "folder.fill").font(.jb(12)).foregroundStyle(JB.accent.opacity(0.85))
                                        Text(entry.name).font(.jb(12.5)).foregroundStyle(JB.ink).lineLimit(1)
                                        Spacer()
                                        Image(systemName: "chevron.right").font(.jb(9)).foregroundStyle(JB.ink3)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                Button("Use") {
                                    repo = full
                                    showBrowser = false
                                }
                                .font(.jb(11, .medium))
                                .foregroundStyle(JB.accent)
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 8).frame(height: 28)
                            .jbHoverRow(selected: repo == full)
                        }
                        if browseEntries.isEmpty && !browseLoading {
                            Text("No sub-folders here").font(.jb(12)).foregroundStyle(JB.ink3).padding(12)
                        }
                    }
                    .padding(4)
                }
                .frame(height: 155)
            }
        }
        .background(RoundedRectangle(cornerRadius: JB.rCard, style: .continuous).fill(JB.raised))
        .overlay(RoundedRectangle(cornerRadius: JB.rCard, style: .continuous).strokeBorder(JB.line, lineWidth: 1))
    }

    private func folderRow(path: String, branch: String, title: String?) -> some View {
        let sel = folder == path
        return Button { repo = path } label: {
            HStack(spacing: 9) {
                Image(systemName: sel ? "folder.fill" : "folder").font(.jb(12.5)).foregroundStyle(sel ? JB.accent : JB.ink3).frame(width: 16)
                Text(title ?? (path as NSString).lastPathComponent).font(.jb(12.5, .medium)).foregroundStyle(JB.ink).lineLimit(1)
                if !branch.isEmpty {
                    Text(branch).font(.jbMono(10)).foregroundStyle(JB.ink3)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Capsule().fill(JB.line.opacity(0.6)))
                }
                Text(path).font(.jb(11)).foregroundStyle(JB.ink3).lineLimit(1).truncationMode(.head)
                Spacer(minLength: 4)
                if sel { Image(systemName: "checkmark").font(.jb(11, .semibold)).foregroundStyle(JB.accent) }
            }
            .padding(.horizontal, 8).frame(height: 29)
            .jbHoverRow(selected: sel)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Composer-First Prompt Card (T3 Code Style)

    private var composerCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField("What should \(harnesses.first { $0.id == agent }?.name ?? "the agent") work on? (optional)", text: $prompt, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.jb(13.5))
                .lineLimit(3...6)
                .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 8)
            Rectangle().fill(JB.line.opacity(0.7)).frame(height: 1)
            HStack(spacing: 8) {
                // Model picker
                JBMenu {
                    Button { model = "" } label: {
                        HStack {
                            Text("Default model")
                            Spacer(minLength: 16)
                            if model.isEmpty { Image(systemName: "checkmark").font(.jb(11, .semibold)).foregroundStyle(JB.accent) }
                        }
                    }
                    Divider()
                    ForEach(modelOptions) { m in
                        Button { model = m.id } label: {
                            HStack {
                                Text(m.label)
                                Spacer(minLength: 16)
                                if model.lowercased() == m.id.lowercased() {
                                    Image(systemName: "checkmark").font(.jb(11, .semibold)).foregroundStyle(JB.accent)
                                }
                            }
                        }
                    }
                    Divider()
                    Button("Custom model…") {
                        customModelText = model
                        customModelOpen = true
                    }
                } label: {
                    HStack(spacing: 5) {
                        ProviderLogoView(model: model.isEmpty ? agent : model, size: 11)
                        Text(model.isEmpty ? "Default" : CodingAgentModelPresets.displayLabel(model, in: modelOptions))
                            .font(.jb(11.5, .medium)).foregroundStyle(JB.ink2).lineLimit(1)
                        Image(systemName: "chevron.down").font(.jb(8, .semibold)).foregroundStyle(JB.ink3)
                    }
                    .padding(.horizontal, 8).frame(height: 26)
                    .background(RoundedRectangle(cornerRadius: JB.rControl, style: .continuous).fill(JB.surface))
                    .overlay(RoundedRectangle(cornerRadius: JB.rControl, style: .continuous).strokeBorder(JB.line, lineWidth: 1))
                }

                // Permission mode pill
                JBMenu {
                    permOption("ask", title: "Ask first", icon: "hand.raised")
                    permOption("edits", title: "Accept edits", icon: "pencil")
                    permOption("full", title: "Full access", icon: "bolt.shield")
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: permIcon(permission)).font(.jb(10.5))
                            .foregroundStyle(permission == "full" ? JB.warn : JB.ink2)
                        Text(permLabel(permission)).font(.jb(11.5, .medium)).foregroundStyle(JB.ink2)
                        Image(systemName: "chevron.down").font(.jb(8, .semibold)).foregroundStyle(JB.ink3)
                    }
                    .padding(.horizontal, 8).frame(height: 26)
                    .background(RoundedRectangle(cornerRadius: JB.rControl, style: .continuous).fill(JB.surface))
                    .overlay(RoundedRectangle(cornerRadius: JB.rControl, style: .continuous).strokeBorder(JB.line, lineWidth: 1))
                }

                // Git worktree isolation toggle (T3 style)
                if isLocalMac {
                    Button { worktree.toggle() } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.triangle.branch").font(.jb(10.5))
                            Text("Worktree").font(.jb(11.5, .medium))
                        }
                        .padding(.horizontal, 8).frame(height: 26)
                        .foregroundStyle(worktree ? JB.accent : JB.ink2)
                        .background(RoundedRectangle(cornerRadius: JB.rControl, style: .continuous)
                            .fill(worktree ? JB.accent.opacity(0.14) : JB.surface))
                        .overlay(RoundedRectangle(cornerRadius: JB.rControl, style: .continuous)
                            .strokeBorder(worktree ? JB.accent.opacity(0.45) : JB.line, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help("Create an isolated git worktree and branch for this session")
                }

                Spacer()
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
        }
        .background(RoundedRectangle(cornerRadius: JB.rCard, style: .continuous).fill(JB.raised))
        .overlay(RoundedRectangle(cornerRadius: JB.rCard, style: .continuous).strokeBorder(JB.line, lineWidth: 1))
    }

    private func permOption(_ id: String, title: String, icon: String) -> some View {
        Button { permission = id } label: {
            HStack {
                Label(title, systemImage: icon)
                Spacer(minLength: 16)
                if permission == id { Image(systemName: "checkmark").font(.jb(11, .semibold)).foregroundStyle(JB.accent) }
            }
        }
    }

    private func permIcon(_ p: String) -> String {
        switch p { case "ask": return "hand.raised"; case "full": return "bolt.shield"; default: return "pencil" }
    }

    private func permLabel(_ p: String) -> String {
        switch p { case "ask": return "Ask first"; case "full": return "Full access"; default: return "Accept edits" }
    }

    // MARK: - Resume Section (First-Class Session Resume)

    private var resumeSection: some View {
        VStack(alignment: .leading, spacing: JB.s3) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.jb(12)).foregroundStyle(JB.ink3)
                TextField("Filter sessions by project, summary, or harness…", text: $resumeQuery)
                    .textFieldStyle(.plain).font(.jb(13))
            }
            .padding(.horizontal, 10).frame(height: 34)
            .jbField(focused: false)

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(resumableSessions.prefix(20)) { s in
                        let sel = selectedResume?.id == s.id
                        Button { selectedResume = s } label: {
                            HStack(spacing: 10) {
                                ProviderLogoView(model: s.agent.isEmpty ? "claude" : s.agent, size: 14)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text((s.repo as NSString).lastPathComponent.isEmpty ? "Session" : (s.repo as NSString).lastPathComponent)
                                            .font(.jb(12.5, .semibold)).foregroundStyle(JB.ink).lineLimit(1)
                                        if !s.branch.isEmpty {
                                            Text(s.branch).font(.jbMono(10)).foregroundStyle(JB.ink3)
                                                .padding(.horizontal, 5).padding(.vertical, 1)
                                                .background(Capsule().fill(JB.line.opacity(0.6)))
                                        }
                                        Spacer(minLength: 4)
                                        Text(relative(s.at)).font(.jb(11)).foregroundStyle(JB.ink3)
                                    }
                                    Text(s.summary.isEmpty ? s.repo : s.summary)
                                        .font(.jb(11.5)).foregroundStyle(JB.ink2).lineLimit(1)
                                }
                                if sel {
                                    Image(systemName: "checkmark.circle.fill").font(.jb(13)).foregroundStyle(JB.accent)
                                }
                            }
                            .padding(.horizontal, 10).padding(.vertical, 8)
                            .jbHoverRow(selected: sel)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if resumableSessions.isEmpty {
                        Text(loading ? "Loading sessions…" : "No recent sessions to resume on this device.")
                            .font(.jb(12)).foregroundStyle(JB.ink3)
                            .frame(maxWidth: .infinity, alignment: .center).padding(24)
                    }
                }
                .padding(4)
            }
            .frame(height: 220)
            .background(RoundedRectangle(cornerRadius: JB.rCard, style: .continuous).fill(JB.raised))
            .overlay(RoundedRectangle(cornerRadius: JB.rCard, style: .continuous).strokeBorder(JB.line, lineWidth: 1))

            TextField("Optional follow-up message when resuming…", text: $prompt, axis: .vertical)
                .textFieldStyle(.plain).font(.jb(13)).lineLimit(1...3)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .jbField(focused: false)
        }
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: JB.s2) {
            if busy {
                JBSpinner()
                Text(mode == .resume ? "Resuming…" : "Starting…").font(.jb(12)).foregroundStyle(JB.ink2)
            } else if mode == .fresh && isLocalMac {
                Text("Starts directly in a managed PTY terminal").font(.jb(11)).foregroundStyle(JB.ink3)
            }
            Spacer()
            Button("Cancel") { dismiss() }.buttonStyle(.jbGhost).keyboardShortcut(.cancelAction)
            if mode == .fresh {
                Button("Start") { Task { await start(resume: nil) } }
                    .buttonStyle(.jbPrimary)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(busy || folder.isEmpty)
            } else {
                Button("Resume") {
                    if let s = selectedResume { Task { await start(resume: s) } }
                }
                .buttonStyle(.jbPrimary)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(busy || selectedResume == nil)
            }
        }
    }

    // MARK: - Actions & Data

    private func chooseLocalFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        if !folder.isEmpty { panel.directoryURL = URL(fileURLWithPath: folder) }
        if panel.runModal() == .OK, let url = panel.url {
            repo = url.path
            showBrowser = false
        }
    }

    private func loadBrowser(_ path: String) async {
        browseLoading = true; browseError = nil
        defer { browseLoading = false }
        do {
            let dev: String? = isPiHost ? nil : (Flavor.isPersonal && !Flavor.deviceName.isEmpty ? Flavor.deviceName : nil)
            let r = try await APIClient.shared.fsBrowse(path: path, device: dev)
            browsePath = r.path
            browseEntries = r.entries.filter(\.isDir).sorted { $0.name.lowercased() < $1.name.lowercased() }
        } catch {
            browseError = error.localizedDescription
        }
    }

    private func parentOf(_ p: String) -> String {
        guard !p.isEmpty, p != "/" else { return "/" }
        let parent = (p as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    private func joinPath(_ base: String, _ name: String) -> String {
        base.isEmpty ? name : (base as NSString).appendingPathComponent(name)
    }

    private func relative(_ iso: String) -> String {
        guard let d = parseISO(iso) else { return "" }
        return d.formatted(.relative(presentation: .named))
    }

    private func load() async {
        loading = true
        defer { loading = false }
        if !initialRepo.isEmpty && repo.isEmpty { repo = initialRepo }
        if !initialPrompt.isEmpty && prompt.isEmpty { prompt = initialPrompt }

        async let capsReq: JSONValue? = try? APIClient.shared.getJSON("api/coding-agents/capabilities")
        async let memReq: JSONValue? = try? APIClient.shared.getJSON("api/shared-memory/sessions", query: ["limit": "50"])
        async let agentsReq: JSONValue? = try? APIClient.shared.getJSON("api/agents", query: ["include": "coding", "kind": "coding"])

        let (caps, mem, ag) = await (capsReq, memReq, agentsReq)

        if let caps {
            localHost = caps["local_host"]?.stringValue ?? ""
            if let hs = caps["harnesses"]?.arrayValue, !hs.isEmpty {
                harnesses = hs.compactMap { h in
                    guard let id = h["id"]?.stringValue else { return nil }
                    return HarnessInfo(id: id, name: h["name"]?.stringValue ?? id, installed: h["installed"]?.boolValue ?? true)
                }
            }
            if case .object(let mods) = caps["models"] {
                var parsed: [String: [CodingModelOption]] = [:]
                for (k, v) in mods {
                    parsed[k] = (v.arrayValue ?? []).compactMap { m in
                        guard let id = m["id"]?.stringValue else { return nil }
                        return CodingModelOption(id: id, label: m["label"]?.stringValue ?? id)
                    }
                }
                serverModels = parsed
            }
            if let hs = caps["hosts"]?.arrayValue {
                hosts = hs.compactMap { h -> NightHost? in
                    guard let id = h["id"]?.stringValue else { return nil }
                    return NightHost(id: id, name: h["label"]?.stringValue ?? h["name"]?.stringValue ?? id,
                                     local: h["local"]?.boolValue, up: h["up"]?.boolValue)
                }
            }
            if let fs = caps["folders"]?.arrayValue {
                recentFolders = fs.compactMap { f in
                    guard let p = f["path"]?.stringValue, !p.isEmpty else { return nil }
                    return RecentFolder(path: p, host: f["host"]?.stringValue ?? "", branch: f["branch"]?.stringValue ?? "")
                }
            }
        } else {
            hosts = await APIClient.shared.nightHosts()
        }
        // Always probe THIS Mac's local CLIs when running on macOS so Personal builds (talking to a remote Pi)
        // show accurate local availability for claude, codex, opencode, and agy.
        let localProbed = LocalPtyManager.shared.probeInstalledHarnesses()
        if Flavor.isPersonal || caps == nil {
            harnesses = localProbed.map { HarnessInfo(id: $0.id, name: $0.name, installed: $0.installed) }
        }
        if let firstInstalled = harnesses.first(where: \.installed), harnesses.first(where: { $0.id == agent })?.installed == false {
            agent = firstInstalled.id
        }

        var list: [Session] = []
        if let mem {
            list = (mem["sessions"]?.arrayValue ?? []).map { s in
                Session(id: s["id"]?.stringValue ?? UUID().uuidString, repo: s["repo"]?.stringValue ?? "",
                        host: s["host"]?.stringValue ?? "", agent: s["agent"]?.stringValue ?? "",
                        summary: s["summary"]?.stringValue ?? "", branch: s["branch"]?.stringValue ?? "",
                        at: s["at"]?.stringValue ?? "", resumeID: s["resume_id"]?.stringValue ?? "")
            }
        }
        // Hook-fed coding sessions are resumable too (use agent `id` so we don't drop them when `session_id` is empty).
        if let ag {
            let knownIDs = Set(list.compactMap { $0.resumeID.isEmpty ? nil : $0.resumeID })
            for a in ag["agents"]?.arrayValue ?? [] {
                guard let id = a["id"]?.stringValue, let cwd = a["cwd"]?.stringValue, !cwd.isEmpty,
                      (a["parent_id"]?.stringValue ?? "").isEmpty else { continue }
                let nativeSID = id.split(separator: ":", maxSplits: 3).last.map(String.init) ?? id
                if knownIDs.contains(nativeSID) || knownIDs.contains(id) { continue }
                list.append(Session(id: id, repo: cwd, host: a["host"]?.stringValue ?? "", agent: a["source"]?.stringValue ?? "claude",
                                    summary: a["title"]?.stringValue ?? "", branch: "",
                                    at: a["started_at"]?.stringValue ?? a["created_at"]?.stringValue ?? "", resumeID: id))
            }
        }
        list.sort { $0.at > $1.at }
        sessions = list

        if host.isEmpty {
            let eff = effectiveHosts
            host = sessions.first(where: { s in eff.contains { $0.id.lowercased() == s.host.lowercased() } })?.host
                ?? eff.first(where: { $0.id.lowercased() == localHost.lowercased() || $0.label.lowercased().contains("mac") })?.id
                ?? eff.first?.id ?? localHost
        }
        if repo.isEmpty {
            repo = hostFolders.first?.path ?? (isPiHost ? Self.piNextcloudRoot : "")
        }
        if selectedResume == nil {
            selectedResume = resumableSessions.first
        }
    }

    private func start(resume: Session?) async {
        busy = true; error = nil
        defer { busy = false }
        let useRepo = resume?.repo ?? folder
        let useHost = (resume?.host.isEmpty == false ? resume!.host : host)
        let useAgent = (resume?.agent.isEmpty == false ? resume!.agent : agent)
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)

        let targetHost = useHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let targetIsLocalMac = targetHost.isEmpty || targetHost == localHost.lowercased() || targetHost == "mac"
            || targetHost == "this-mac" || targetHost == "local"
            || (Flavor.isPersonal && !Flavor.deviceName.isEmpty && targetHost == Flavor.deviceName.lowercased())

        // Personal builds talking to a remote Pi backend: spawn local Mac sessions directly in a native PTY
        // on THIS Mac (zero round-trip, full agy/claude/codex/opencode support), and register with the backend.
        if Flavor.isPersonal && targetIsLocalMac {
            do {
                let hostSlug = (targetHost.isEmpty || targetHost == "this-mac" || targetHost == "local" || targetHost == Flavor.deviceName.lowercased())
                    ? "mac"
                    : targetHost
                let sess = try LocalPtyManager.shared.spawn(
                    harness: useAgent,
                    cwd: useRepo,
                    prompt: trimmedPrompt,
                    model: resume == nil ? model : "",
                    permission: permission,
                    resumeID: resume?.resumeID ?? "",
                    worktree: worktree && resume == nil,
                    hostSlug: hostSlug
                )
                // Notify the backend immediately so the new session appears in Mac sidebar & iOS right away.
                let resp = try? await APIClient.shared.sendJSON("api/coding-agents/event", body: [
                    "source": useAgent,
                    "host": hostSlug,
                    "session_id": sess.ptyID,
                    "event": trimmedPrompt.isEmpty ? "start" : "prompt",
                    "text": trimmedPrompt,
                    "cwd": sess.cwd,
                    "model": model,
                    "pid": Int(sess.pid),
                    "pty_id": sess.ptyID,
                    "term": "joebro-pty",
                ])
                let canonicalID = (resp?["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? sess.agentID
                LocalPtyManager.shared.linkAgentID(ptyID: sess.ptyID, agentID: canonicalID)
                await AgentNav.shared.refresh()
                onStarted(canonicalID)
                dismiss()
                return
            } catch {
                self.error = error.localizedDescription
                return
            }
        }

        var body: [String: Any] = [
            "repo": useRepo,
            "host": useHost,
            "agent": useAgent,
            "permission": permission,
        ]
        if !model.isEmpty && resume == nil { body["model"] = model }
        if worktree && resume == nil && isLocalMac { body["worktree"] = true }
        if !trimmedPrompt.isEmpty { body["prompt"] = trimmedPrompt }
        body["resume"] = resume?.resumeID ?? false

        do {
            let r = try await APIClient.shared.sendJSON("api/coding-agents/start", body: body)
            if (r["ok"] as? Bool) == false {
                error = r["detail"] as? String ?? "Couldn't start coding agent"
                return
            }
            let startedID = r["agent_id"] as? String
            await AgentNav.shared.refresh()
            onStarted(startedID)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
