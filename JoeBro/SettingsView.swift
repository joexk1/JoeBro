import EventKit
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(AppStore.self) private var store
    @ObservedObject private var updater = UpdaterManager.shared
    @State private var autoUpdate = UpdaterManager.shared.automaticallyChecksForUpdates
    @AppStorage("serverURL") private var serverURL = "http://127.0.0.1:8765"
    @AppStorage("emailLoadCount") private var emailLoadCount = 0
    @State private var backendToken = BackendToken.load() ?? ""
    @State private var showWallpaperImporter = false
    @State private var showVideoImporter = false
    @State private var userBackdrops: [URL] = []
    @State private var backdropNote: String?
    @State private var showEmailSheet = false
    @State private var showCalDAVSheet = false
    @State private var emailStatus: IntegrationStatus?
    @State private var calendarStatus: IntegrationStatus?
    @State private var integrationError: String?
    @State private var requestingCalendar = false
    @State private var cloakMode = true

    #if DEBUG
    // `-JoeBroSettingsSection <case>` opens a tab (README screenshots).
    @State private var section: SettingsSection = {
        let a = ProcessInfo.processInfo.arguments
        return a.firstIndex(of: "-JoeBroSettingsSection").flatMap { a.indices.contains($0 + 1) ? SettingsSection(rawValue: a[$0 + 1]) : nil } ?? .models
    }()
    #else
    @State private var section: SettingsSection = .models
    #endif

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(SettingsSection.visible) { item in
                    Button {
                        withAnimation(JB.snap) { section = item }
                    } label: {
                        HStack(spacing: 10) {
                            Group {
                                if item == .models || item == .personalAgent {
                                    JoeBroJ().fill(section == item ? JB.ink : JB.ink3).frame(width: 13, height: 13)
                                } else {
                                    Image(systemName: item.icon).font(.system(size: 13, weight: .regular))
                                        .foregroundStyle(section == item ? JB.ink : JB.ink3)
                                }
                            }
                            .frame(width: 18)
                            Text(item.title)
                                .font(.jb(13, section == item ? .medium : .regular))
                                .foregroundStyle(section == item ? JB.ink : JB.ink2)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .contentShape(Rectangle())
                        .jbHoverRow(selected: section == item)
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.top, 14)
            .frame(width: 196)
            .background(JB.surface)

            Rectangle().fill(JB.line).frame(width: 1)

            Group {
                switch section {
                case .connected: ConnectedFeaturesTab(onOpenIntegrations: { section = .integrations }, onOpenMobile: { section = .mobile })
                case .substrate: SubstrateSettingsTab()
                case .personalAgent: agentsTab
                case .models: ModelsSettingsTab()
                case .appearance: appearanceTab
                case .mobile: MobileSettingsTab()
                case .integrations: integrationsTab
                case .harnesses: HarnessSignInTab()
                case .general: generalTab
                case .advanced: advancedTab
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(JB.bg)
            .id(section)
            .transition(.opacity)
        }
        .frame(width: 780, height: 600)
        .background(JB.bg)
        .navigationTitle(section.title)
    }

    // MARK: General

    private var generalTab: some View {
        Form {
            Section("Privacy") {
                Toggle("Cloak mode", isOn: $cloakMode)
                    .onChange(of: cloakMode) { _, v in
                        Task { await APIClient.shared.setPref("cloak_mode", value: v) }
                    }
                Text("Scrubs secrets and personal data before anything reaches a model or search engine.")
                    .font(.jbCaption)
                    .foregroundStyle(JB.ink3)
            }
            Section("Updates") {
                Toggle("Check automatically", isOn: Binding(
                    get: { autoUpdate },
                    set: { autoUpdate = $0; updater.automaticallyChecksForUpdates = $0 }
                ))
                HStack {
                    Button("Check for updates…") { updater.checkForUpdates() }
                        .disabled(!updater.canCheckForUpdates)
                    Spacer()
                    Text(appVersionString)
                        .font(.jb(11))
                        .foregroundStyle(JB.ink3)
                }
            }
        }
        .formStyle(.grouped)
        .task {
            if let p = try? await APIClient.shared.getPrefs() {
                cloakMode = p["cloak_mode"]?.boolValue ?? true
            }
        }
    }

    // MARK: Agents

    private var agentsTab: some View {
        @Bindable var store = store
        return Form {
            Section("Face") {
                PersonalAgentColorRow()
            }
            Section("Documents") {
                Toggle("Require approval for AI edits", isOn: $store.requireDocApproval)
            }
            Section("Tools") {
                Toggle("Unlimited tool use", isOn: Binding(
                    get: { store.maxToolCalls == 0 },
                    set: { store.maxToolCalls = $0 ? 0 : 10 }
                ))
                if store.maxToolCalls > 0 {
                    HStack {
                        Text("Tool-use limit per turn")
                        Spacer()
                        TextField("", value: Binding(
                            get: { store.maxToolCalls },
                            set: { store.maxToolCalls = max(1, $0) }
                        ), format: .number)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .font(.jb(12))
                        .frame(width: 64)
                    }
                }
                Toggle("Ask before running commands", isOn: $store.askBeforeCommands)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Integrations

    private var integrationsTab: some View {
        Form {
            Section("Email") {
                if let sources = emailStatus?.sources, !sources.isEmpty {
                    ForEach(sources) { source in
                        HStack {
                            Image(systemName: "envelope")
                                .foregroundStyle(JB.ink2)
                            Text(source.display ?? "Mailbox")
                            Spacer()
                            Button("Remove", role: .destructive) {
                                Task {
                                    try? await APIClient.shared.removeEmailSource(id: source.id)
                                    await loadIntegrationStatus()
                                }
                            }
                            .controlSize(.small)
                        }
                    }
                } else {
                    LabeledContent("Status", value: "Not connected")
                }
                Button("Add email account…") { showEmailSheet = true }
                LabeledContent("Emails to load") {
                    JBSelect($emailLoadCount, [(0, "All"), (50, "50"), (100, "100"), (200, "200"), (500, "500")])
                }
                .pickerStyle(.menu)
            }
            Section("Calendar") {
                LabeledContent("Status", value: calendarStatusLabel)
                HStack {
                    Button("Connect CalDAV…") { showCalDAVSheet = true }
                    Button {
                        connectMacOSCalendar()
                    } label: {
                        if requestingCalendar { JBSpinner() }
                        else { Text("Connect macOS Calendar") }
                    }
                    .disabled(requestingCalendar)
                    if calendarStatus?.configured == true {
                        Button("Disconnect", role: .destructive) {
                            Task { await disconnectCalendar() }
                        }
                    }
                }
            }
            if let integrationError {
                Section {
                    Text(integrationError)
                        .font(.jbCaption)
                        .foregroundStyle(JB.danger)
                }
            }
        }
        .formStyle(.grouped)
        .task { await loadIntegrationStatus() }
        .sheet(isPresented: $showEmailSheet) {
            EmailConnectionSheet {
                await loadIntegrationStatus()
            }
        }
        .sheet(isPresented: $showCalDAVSheet) {
            CalDAVConnectionSheet {
                await loadIntegrationStatus()
            }
        }
    }

    // MARK: Advanced

    private var advancedTab: some View {
        Form {
            Section("Server") {
                TextField("Server URL", text: $serverURL)
                    .font(.jb(12))
                SecureField("Bearer token (remote backend only)", text: $backendToken)
                    .font(.jb(12))
                    .onChange(of: backendToken) { _, v in BackendToken.save(v) }
            }
            Section("Updates") {
                Toggle("Check automatically", isOn: Binding(
                    get: { autoUpdate },
                    set: { autoUpdate = $0; updater.automaticallyChecksForUpdates = $0 }
                ))
                HStack {
                    Button("Check for updates…") { updater.checkForUpdates() }
                        .disabled(!updater.canCheckForUpdates)
                    Spacer()
                    Text(appVersionString).font(.jb(11)).foregroundStyle(JB.ink3)
                }
            }
        }
        .formStyle(.grouped)
    }


    private var appVersionString: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(v) (\(b))"
    }

    private var calendarStatusLabel: String {
        guard let calendarStatus, calendarStatus.configured else { return "Not connected" }
        switch calendarStatus.type {
        case "macos": return calendarStatus.macosAuthorized == true ? "macOS Calendar" : "macOS Calendar needs permission"
        case "caldav":
            if let display = calendarStatus.display, !display.isEmpty { return "CalDAV: \(display)" }
            return "CalDAV"
        default:
            return calendarStatus.display ?? "Connected"
        }
    }

    private func loadIntegrationStatus() async {
        emailStatus = try? await APIClient.shared.emailStatus()
        calendarStatus = try? await APIClient.shared.calendarStatus()
    }

    private func disconnectCalendar() async {
        do {
            try await APIClient.shared.disconnectCalendar()
            await loadIntegrationStatus()
        } catch {
            integrationError = error.localizedDescription
        }
    }

    private func connectMacOSCalendar() {
        requestingCalendar = true
        integrationError = nil
        Task {
            defer { requestingCalendar = false }
            do {
                let granted = await MacCalendarBridge.shared.requestFullAccess()
                guard granted else {
                    integrationError = "Calendar permission was not granted."
                    return
                }
                try await APIClient.shared.connectMacOSCalendar(authorized: true)
                await loadIntegrationStatus()
            } catch {
                integrationError = error.localizedDescription
            }
        }
    }

    // MARK: Appearance

    private var appearanceTab: some View {
        @Bindable var look = JBAppearance.shared
        return Form {
            Section("Palette") {
                JBPaletteRow(selection: $look.palette)
            }
            Section("Panels") {
                HStack {
                    Text("Opacity")
                    Slider(value: $look.solidity, in: 0.35...1)
                        .tint(JB.accent)
                    Text("\(Int(look.solidity * 100))%")
                        .font(.jb(11))
                        .foregroundStyle(JB.ink3)
                        .frame(width: 36, alignment: .trailing)
                }
            }
            Section("Backdrop") {
                JBSegmented($look.backdrop, [(.palette, "Palette"), (.photo, "Photo"), (.scene, "Animated")])

                if look.backdrop == .photo {
                    if let url = store.wallpaperURL, let img = NSImage(contentsOf: url) {
                        Image(nsImage: img)
                            .resizable()
                            .scaledToFill()
                            .frame(height: 110)
                            .clipShape(RoundedRectangle(cornerRadius: JB.rCard))
                    }
                    HStack {
                        Button(store.wallpaperURL == nil ? "Choose image…" : "Change image…") {
                            showWallpaperImporter = true
                        }
                        if store.wallpaperURL != nil {
                            Button("Remove", role: .destructive) {
                                store.clearWallpaper()
                            }
                        }
                    }
                }
                if look.backdrop == .scene {
                    LabeledContent("Scene") {
                        JBSelect($look.sceneID, groups: [
                            .init(title: "", items: [("", "None")]),
                            .init(title: userBackdrops.isEmpty ? "" : "Yours",
                                  items: userBackdrops.map { ($0.absoluteString, $0.deletingPathExtension().lastPathComponent) }),
                            .init(title: "ASCII scenes",
                                  items: JBBackdropLibrary.bundledScenes.map { ($0, JBBackdropLibrary.displayName($0).capitalized) }),
                        ])
                    }
                    HStack {
                        Button("Add video…") { showVideoImporter = true }
                        Button("Open backdrops folder") {
                            NSWorkspace.shared.open(JBBackdropLibrary.folder)
                        }
                        Button("Rescan") { userBackdrops = JBBackdropLibrary.userBackdrops() }
                    }
                    HStack {
                        Button("Install backdrop skill for agents") { installBackdropSkill() }
                        if let backdropNote {
                            Text(backdropNote)
                                .font(.jb(11))
                                .foregroundStyle(JB.ink3)
                                .lineLimit(2)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { userBackdrops = JBBackdropLibrary.userBackdrops() }
        .fileImporter(isPresented: $showWallpaperImporter,
                      allowedContentTypes: [.image]) { result in
            if case .success(let url) = result {
                let scoped = url.startAccessingSecurityScopedResource()
                store.setWallpaper(from: url)
                if scoped { url.stopAccessingSecurityScopedResource() }
                JBAppearance.shared.backdrop = .photo
            }
        }
        .fileImporter(isPresented: $showVideoImporter,
                      allowedContentTypes: [.mpeg4Movie, .quickTimeMovie]) { result in
            if case .success(let url) = result {
                do {
                    let id = try JBBackdropLibrary.importVideo(url)
                    userBackdrops = JBBackdropLibrary.userBackdrops()
                    JBAppearance.shared.sceneID = id
                } catch {
                    backdropNote = error.localizedDescription
                }
            }
        }
    }

    private func installBackdropSkill() {
        do {
            let dests = try JBBackdropLibrary.installSkill()
            backdropNote = "Installed to " + dests.joined(separator: ", ")
        } catch {
            backdropNote = error.localizedDescription
        }
    }
}

// MARK: - Models tab (local endpoints, visibility, defaults)

struct ModelsSettingsTab: View {
    @Environment(AppStore.self) private var store
    @State private var endpoints: Loadable<[EndpointInfo]> = .loading
    @State private var expandedEp: String?
    @State private var epModels: [String: [EndpointModelInfo]] = [:]
    @State private var showAdd = false
    @State private var defaultModelID: String?
    @State private var subagentModelID: String?
    @State private var subagentAuto = false
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                LabeledContent("Default model") {
                    HStack(spacing: 6) {
                        JBSelect(Binding(get: { defaultModelID ?? "" }, set: { setDefault($0) }),
                                 groups: [.init(title: "", items: [("", "None")])] + JBSelect<String>.Group.models(store.models))
                        Button { Task { await store.loadModels() } } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                        .help("Refresh models")
                    }
                }
            } header: {
                Text("Defaults")
            }

            ProactivitySection()


            Section {
                switch endpoints {
                case .loading:
                    JBSpinner()
                case .failed(let e):
                    Text(e).foregroundStyle(JB.danger).font(.jbCaption)
                case .loaded(let list):
                    appleRow
                    ForEach(list) { ep in
                        endpointRow(ep)
                    }
                }
                HStack(alignment: .top, spacing: 10) {
                    Button {
                        showAdd = true
                    } label: {
                        Label("Add Endpoint…", systemImage: "plus")
                    }
                    TraceConnectButton(appName: "JoeBro", isConnected: hasTraceEndpoint) { c in
                        Task { await saveTrace(c) }
                    }
                }
                if let error {
                    Text(error).font(.jbCaption).foregroundStyle(JB.danger)
                }
            } header: {
                Text("Endpoints & API Keys")
            }
        }
        .formStyle(.grouped)
        .task { await load() }
        .sheet(isPresented: $showAdd) {
            AddEndpointSheet {
                await load()
                await store.loadModels()
            }
        }
    }

    /// The endpoint name the Connect Trace button owns. Reconnecting updates
    /// it in place, so chats keep pointing at the same endpoint.
    private static let traceEndpointName = "Trace Engine"

    private var hasTraceEndpoint: Bool {
        if case .loaded(let list) = endpoints { return list.contains { $0.name == Self.traceEndpointName } }
        return false
    }

    /// Saves the connection as the Trace endpoint, updating it in place.
    private func saveTrace(_ c: TraceConnect.Connection) async {
        do {
            let list = try await APIClient.shared.modelEndpoints()
            if let existing = list.first(where: { $0.name == Self.traceEndpointName }) {
                try await APIClient.shared.updateModelEndpoint(
                    id: existing.id, name: Self.traceEndpointName,
                    baseURL: c.baseURL.absoluteString, apiKey: c.key)
            } else {
                try await APIClient.shared.addModelEndpoint(
                    name: Self.traceEndpointName, baseURL: c.baseURL.absoluteString, apiKey: c.key)
            }
            await load()
            await store.loadModels()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private var subagentsSection: some View {
        Section {
            LabeledContent("Subagent model") {
                JBSelect(Binding(get: { subagentModelID ?? "" }, set: { setSubagentModel($0) }),
                         groups: [.init(title: "", items: [("", "Same as default")])] + JBSelect<String>.Group.models(store.models))
                    .disabled(subagentAuto)
                .opacity(subagentAuto ? 0.4 : 1)
            }
            Toggle("Let the main agent choose the model per task", isOn: Binding(
                get: { subagentAuto },
                set: { setSubagentAuto($0) }
            ))
            Text("Subagents are helpers the main agent spawns for side tasks. When the switch is on, the agent picks a model for each one and the fixed model above is not used.")
                .font(.jbCaption)
                .foregroundStyle(JB.ink2)
        } header: {
            Text("Subagents")
        }
    }

    private func setSubagentModel(_ id: String) {
        subagentModelID = id.isEmpty ? nil : id
        let choice = store.models.first { $0.id == id }
        Task {
            await APIClient.shared.setPref("subagent_model", value: choice?.modelID)
            await APIClient.shared.setPref("subagent_endpoint_id", value: choice?.endpointID)
        }
    }

    private func setSubagentAuto(_ on: Bool) {
        subagentAuto = on
        Task { await APIClient.shared.setPref("subagent_model_auto", value: on ? "true" : "false") }
    }

    private var appleRow: some View {
        HStack {
            Image(systemName: "apple.logo")
                .font(.jb(12))
                .frame(width: 16)
            Text("Apple Intelligence")
                .font(.jb(13, .medium))
            Text("on-device")
                .font(.jb(10))
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(.quaternary.opacity(0.6), in: Capsule())
            Spacer()
            Toggle("", isOn: Binding(
                get: { !UserDefaults.standard.bool(forKey: "hideAppleIntelligence") },
                set: { visible in
                    UserDefaults.standard.set(!visible, forKey: "hideAppleIntelligence")
                    Task { await store.loadModels() }
                }
            ))
            .toggleStyle(.switch)
            .controlSize(.mini)
            .help("Show in the model picker")
        }
    }

    private func load() async {
        do { endpoints = .loaded(try await APIClient.shared.modelEndpoints()) }
        catch { endpoints = .failed(error.localizedDescription) }
        if let prefs = try? await APIClient.shared.getPrefs() {
            let model = prefs["default_model"]?.stringValue
            let ep = prefs["default_endpoint_id"]?.stringValue
            if let model, let ep { defaultModelID = model + "@" + ep }
            if let sm = prefs["subagent_model"]?.stringValue,
               let se = prefs["subagent_endpoint_id"]?.stringValue { subagentModelID = sm + "@" + se }
            let auto = prefs["subagent_model_auto"]
            subagentAuto = auto?.boolValue ?? (auto?.stringValue?.lowercased() == "true")
        }
    }

    private func setDefault(_ id: String) {
        defaultModelID = id.isEmpty ? nil : id
        let choice = store.models.first { $0.id == id }
        Task {
            await APIClient.shared.setPref("default_model", value: choice?.modelID)
            await APIClient.shared.setPref("default_endpoint_id", value: choice?.endpointID)
        }
    }

    @ViewBuilder
    private func endpointRow(_ ep: EndpointInfo) -> some View {
        DisclosureGroup(isExpanded: Binding(
            get: { expandedEp == ep.id },
            set: { open in
                expandedEp = open ? ep.id : nil
                if open && epModels[ep.id] == nil {
                    Task { epModels[ep.id] = (try? await APIClient.shared.endpointModels(epID: ep.id)) ?? [] }
                }
            }
        )) {
            if let models = epModels[ep.id] {
                if models.isEmpty {
                    Text("No models discovered").font(.jbCaption).foregroundStyle(JB.ink2)
                } else {
                    HStack {
                        Button("Select all") { setAll(epID: ep.id, visible: true) }
                        Button("Deselect all") { setAll(epID: ep.id, visible: false) }
                        Spacer()
                    }
                    .buttonStyle(.borderless)
                    .font(.jb(11))
                    .foregroundStyle(JB.accent)
                }
                ForEach(models) { m in
                    Toggle(isOn: Binding(
                        get: { !(epModels[ep.id]?.first { $0.id == m.id }?.isHidden ?? false) },
                        set: { visible in
                            toggleVisibility(epID: ep.id, modelID: m.id, visible: visible)
                        }
                    )) {
                        Text(m.display ?? m.id)
                            .font(.jb(12))
                    }
                    .toggleStyle(.checkbox)
                }
            } else {
                JBSpinner()
            }
        } label: {
            HStack {
                Text(ep.name ?? ep.id)
                    .font(.jb(13, .medium))
                if let cat = ep.category {
                    Text(cat)
                        .font(.jb(10))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(.quaternary.opacity(0.6), in: Capsule())
                }
                Spacer()
                Button(role: .destructive) {
                    Task {
                        do {
                            try await APIClient.shared.deleteModelEndpoint(id: ep.id)
                            await load()
                            await store.loadModels()
                        } catch {
                            self.error = "Delete: " + error.localizedDescription
                        }
                    }
                } label: {
                    Image(systemName: "trash")
                        .font(.jb(11))
                }
                .buttonStyle(.borderless)
            }
        }
    }

    private func setAll(epID: String, visible: Bool) {
        guard var models = epModels[epID] else { return }
        for i in models.indices { models[i].isHidden = !visible }
        epModels[epID] = models
        let hidden = visible ? [] : models.map(\.id)
        Task {
            try? await APIClient.shared.setHiddenModels(epID: epID, hidden: hidden)
            await store.loadModels()
        }
    }

    private func toggleVisibility(epID: String, modelID: String, visible: Bool) {
        guard var models = epModels[epID] else { return }
        if let i = models.firstIndex(where: { $0.id == modelID }) {
            models[i].isHidden = !visible
            epModels[epID] = models
        }
        let hidden = models.filter { $0.isHidden == true }.map(\.id)
        Task {
            do {
                try await APIClient.shared.setHiddenModels(epID: epID, hidden: hidden)
                await store.loadModels()
            } catch {
                self.error = "Visibility: " + error.localizedDescription
            }
        }
    }
}

struct AddEndpointSheet: View {
    let onSaved: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var baseURL = ""
    @State private var apiKey = ""
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Add Endpoint").font(.jb(14, .semibold))
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button {
                    save()
                } label: {
                    if saving { JBSpinner() }
                    else { Text("Add") }
                }
                .buttonStyle(.jbPrimary)
                .tint(JB.accent)
                .disabled(saving || baseURL.isEmpty)
            }
            .padding(14)
            Divider()
            Form {
                TextField("Name (e.g. Groq, OpenRouter)", text: $name)
                TextField("Base URL (https://api.../v1)", text: $baseURL)
                    .font(.jb(12))
                SecureField("API key (optional for local)", text: $apiKey)
                if let error {
                    Text(error).font(.jbCaption).foregroundStyle(JB.danger)
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 440, height: 260)
    }

    private func save() {
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                try await APIClient.shared.addModelEndpoint(name: name, baseURL: baseURL, apiKey: apiKey)
                await onSaved()
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct EmailConnectionSheet: View {
    let onSaved: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var password = ""
    @State private var showAdvanced = false
    @State private var imapHost = ""
    @State private var imapPort = "993"
    @State private var smtpHost = ""
    @State private var smtpPort = "465"
    @State private var saving = false
    @State private var error: String?

    private var address: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Servers typed under Advanced win; otherwise the backend picks them from
    /// the address.
    private var usesCustomServers: Bool { showAdvanced && !(imapHost.isEmpty && smtpHost.isEmpty) }

    private var canSave: Bool {
        guard address.contains("@"), !password.isEmpty else { return false }
        guard usesCustomServers else { return true }
        return !imapHost.isEmpty && Int(imapPort) != nil && !smtpHost.isEmpty && Int(smtpPort) != nil
    }

    /// Where to create an app password, for the providers that require one.
    private var appPasswordHelp: (provider: String, url: URL)? {
        let domain = address.split(separator: "@").last.map { $0.lowercased() } ?? ""
        let known: [String: (String, String)] = [
            "gmail.com": ("Gmail", "https://myaccount.google.com/apppasswords"),
            "googlemail.com": ("Gmail", "https://myaccount.google.com/apppasswords"),
            "icloud.com": ("iCloud", "https://support.apple.com/102654"),
            "me.com": ("iCloud", "https://support.apple.com/102654"),
            "mac.com": ("iCloud", "https://support.apple.com/102654"),
            "yahoo.com": ("Yahoo", "https://help.yahoo.com/kb/SLN15241.html"),
            "fastmail.com": ("Fastmail", "https://www.fastmail.help/hc/en-us/articles/360058752854"),
        ]
        guard let (provider, link) = known[domain], let url = URL(string: link) else { return nil }
        return (provider, url)
    }

    var body: some View {
        ConnectionSheetChrome(title: "Connect Email", saving: saving,
                              canSave: canSave,
                              onCancel: { dismiss() }, onSave: save) {
            TextField("Email address", text: $email)
                .textContentType(.emailAddress)
            SecureField("App password", text: $password)
            if let help = appPasswordHelp {
                Link("How to create a \(help.provider) app password", destination: help.url)
                    .font(.jbCaption)
            }
            DisclosureGroup("Advanced: mail servers", isExpanded: $showAdvanced) {
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                    GridRow {
                        TextField("IMAP host", text: $imapHost)
                            .font(.jbMono(12))
                        TextField("Port", text: $imapPort)
                            .frame(width: 70)
                    }
                    GridRow {
                        TextField("SMTP host", text: $smtpHost)
                            .font(.jbMono(12))
                        TextField("Port", text: $smtpPort)
                            .frame(width: 70)
                    }
                }
                Text("Only needed if your address is on your own domain. Leave empty for Gmail, iCloud, Outlook, Yahoo and Fastmail. SMTP port 465 uses SSL; 587 uses STARTTLS.")
                    .font(.jbCaption)
                    .foregroundStyle(JB.ink2)
            }
            Text("Most providers need an app-specific password, not your normal one. JoeBro signs in once to check it before saving. Mail stays local on this Mac.")
                .font(.jbCaption)
                .foregroundStyle(JB.ink2)
            if let error {
                Text(error).font(.jbCaption).foregroundStyle(JB.danger)
            }
        }
    }

    private func save() {
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                if usesCustomServers {
                    try await APIClient.shared.connectIMAP(
                        email: address,
                        imapHost: imapHost,
                        imapPort: Int(imapPort) ?? 993,
                        imapPassword: password,
                        smtpHost: smtpHost,
                        smtpPort: Int(smtpPort) ?? 465,
                        smtpPassword: password)
                } else {
                    try await APIClient.shared.connectEmail(email: address, password: password)
                }
                await onSaved()
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct CalDAVConnectionSheet: View {
    let onSaved: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var url = ""
    @State private var principal = ""
    @State private var password = ""
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        ConnectionSheetChrome(title: "Connect CalDAV", saving: saving,
                              canSave: !url.isEmpty && !principal.isEmpty,
                              onCancel: { dismiss() }, onSave: save) {
            TextField("CalDAV URL", text: $url)
                .font(.jb(12))
            TextField("Principal", text: $principal)
            SecureField("Password", text: $password)
            Text("Calendar data remains local to this Mac; this stores the CalDAV source for the local backend.")
                .font(.jbCaption)
                .foregroundStyle(JB.ink2)
            if let error { Text(error).font(.jbCaption).foregroundStyle(JB.danger) }
        }
    }

    private func save() {
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                try await APIClient.shared.connectCalDAV(url: url, principal: principal, password: password)
                await onSaved()
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

private struct ConnectionSheetChrome<Content: View>: View {
    let title: String
    let saving: Bool
    let canSave: Bool
    let onCancel: () -> Void
    let onSave: () -> Void
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.jb(14, .semibold))
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button {
                    onSave()
                } label: {
                    if saving { JBSpinner() }
                    else { Text("Connect") }
                }
                .buttonStyle(.jbPrimary)
                .tint(JB.accent)
                .disabled(saving || !canSave)
            }
            .padding(14)
            Divider()
            Form { content }
                .formStyle(.grouped)
        }
        .frame(width: 460, height: 390)
    }
}

@MainActor
final class MacCalendarBridge {
    static let shared = MacCalendarBridge()
    let store = EKEventStore()

    func requestFullAccess() async -> Bool {
        if authorizationAllowsEvents() { return true }
        return await withCheckedContinuation { continuation in
            if #available(macOS 14.0, *) {
                store.requestFullAccessToEvents { granted, _ in
                    continuation.resume(returning: granted)
                }
            } else {
                store.requestAccess(to: .event) { granted, _ in
                    continuation.resume(returning: granted)
                }
            }
        }
    }

    var isDeniedOrRestricted: Bool {
        let st = EKEventStore.authorizationStatus(for: .event)
        return st == .denied || st == .restricted
    }

    func authorizationAllowsEvents() -> Bool {
        let status = EKEventStore.authorizationStatus(for: .event)
        if #available(macOS 14.0, *) {
            return status == .fullAccess
        }
        return status.rawValue == 3
    }
}


enum SettingsSection: String, CaseIterable, Identifiable {
    case connected, substrate, personalAgent, models, appearance, mobile, integrations, harnesses, general, advanced
    var id: String { rawValue }
    /// Lean shows only these; integrations opens from Connected. Workspace-era tabs stay out.
    #if PERSONAL
    // Sign-in runs on the agents' Mac through the harness broker, one row per Claude account.
    static let visible: [SettingsSection] = [.models, .harnesses, .connected, .substrate, .appearance, .mobile, .advanced]
    #else
    // Prod: harnesses run on this Mac, so their sign-in lives here too.
    static let visible: [SettingsSection] = [.models, .harnesses, .connected, .substrate, .appearance, .mobile, .advanced]
    #endif
    var title: String {
        switch self {
        case .connected: return "Connected"
        case .substrate: return "Substrate"
        case .personalAgent: return "Personal Agent"
        case .models: return "Personal Agent"
        case .appearance: return "Appearance"
        case .mobile: return "Mobile"
        case .integrations: return "Email & Calendar"
        case .harnesses: return "Coding Agents"
        case .general: return "General"
        case .advanced: return "Server"
        }
    }
    var icon: String {
        switch self {
        case .connected: return "dot.radiowaves.left.and.right"
        case .substrate: return "square.stack.3d.up"
        case .personalAgent: return "sparkles"
        case .models: return "sparkles"
        case .appearance: return "circle.lefthalf.filled"
        case .mobile: return "iphone"
        case .integrations: return "envelope"
        case .harnesses: return "terminal"
        case .general: return "switch.2"
        case .advanced: return "server.rack"
        }
    }
}

// MARK: - Lean Connected Features Status Tab

private struct ConnectedFeatureItem: Identifiable {
    let id: String
    let name: String
    let connected: Bool
    let detail: String
}

private struct ConnectedFeaturesTab: View {
    var onOpenIntegrations: () -> Void
    var onOpenMobile: () -> Void
    @State private var items: [ConnectedFeatureItem] = []
    @State private var counts: [String: Int] = [:]
    @State private var loading = true

    var body: some View {
        Form {
            Section {
                if loading && items.isEmpty {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Checking backend features…").foregroundStyle(JB.ink3) }
                } else {
                    ForEach(items) { item in
                        HStack(spacing: 10) {
                            Circle()
                                .fill(item.connected ? JB.live : JB.ink3.opacity(0.35))
                                .frame(width: 8, height: 8)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name).font(.jb(13, .medium)).foregroundStyle(JB.ink)
                                Text(item.detail).font(.jb(11.5)).foregroundStyle(JB.ink3)
                            }
                            Spacer()
                            if item.id == "email" || item.id == "calendar" {
                                Button(item.connected ? "Manage" : "Connect", action: onOpenIntegrations)
                                    .buttonStyle(.jbGhost)
                            } else if item.id == "push" || item.id == "reminders" || item.id == "health" {
                                Button("Phone", action: onOpenMobile)
                                    .buttonStyle(.jbGhost)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            } header: {
                HStack {
                    Text("Connected Backend Features")
                    Spacer()
                    Button { Task { await load() } } label: {
                        Image(systemName: "arrow.clockwise").font(.jb(11))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(JB.ink3)
                }
            }

            if !counts.isEmpty {
                Section("Substrate Summary") {
                    summaryRow("MCP Servers", value: "\(counts["mcps_enabled"] ?? 0) active / \(counts["mcps"] ?? 0) total")
                    summaryRow("Plugins", value: "\(counts["plugins_enabled"] ?? 0) active / \(counts["plugins"] ?? 0) total")
                    summaryRow("Skills", value: "\(counts["skills"] ?? 0) available")
                    summaryRow("Shared Memory", value: "\(counts["memories"] ?? 0) active facts")
                    summaryRow("Linked Machines", value: "\(counts["machines"] ?? 1)")
                }
            }
        }
        .formStyle(.grouped)
        .task { await load() }
    }

    private func summaryRow(_ title: String, value: String) -> some View {
        HStack {
            Text(title).font(.jb(13)).foregroundStyle(JB.ink)
            Spacer()
            Text(value).font(.jbMono(12)).foregroundStyle(JB.ink2)
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        struct Conn: Decodable { let id: String; let name: String; let connected: Bool?; let detail: String? }
        struct Status: Decodable { let connectors: [Conn]?; let counts: [String: Int]? }
        guard let json: Status = try? await APIClient.shared.getJSON("api/substrate/status") else { return }
        items = (json.connectors ?? []).map {
            ConnectedFeatureItem(id: $0.id, name: $0.name, connected: $0.connected ?? false, detail: $0.detail ?? "")
        }
        counts = json.counts ?? [:]
    }
}

// MARK: - Lean Substrate Manual Management Tab (MCPs, Plugins, Skills, Shared Memory)

private struct SubstrateSettingsTab: View {
    private enum Kind: String, CaseIterable {
        case mcps = "MCPs"
        case plugins = "Plugins"
        case skills = "Skills"
        case memory = "Memory"
    }
    #if DEBUG
    @State private var tab: Kind = {
        let a = ProcessInfo.processInfo.arguments
        let v = a.firstIndex(of: "-JoeBroSubstrateTab").flatMap { a.indices.contains($0 + 1) ? a[$0 + 1] : nil }
        return Kind.allCases.first { $0.rawValue.lowercased() == v } ?? .mcps
    }()
    #else
    @State private var tab: Kind = .mcps
    #endif
    @State private var mcps: [(id: String, name: String, enabled: Bool, cmd: String)] = []
    @State private var plugins: [(id: String, name: String, enabled: Bool, version: String)] = []
    @State private var skills: [(id: String, name: String, enabled: Bool, desc: String)] = []
    @State private var memories: [(id: String, project: String, text: String)] = []
    @State private var loading = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                JBSegmented($tab, Kind.allCases.map { ($0, $0.rawValue) })
                    .frame(maxWidth: 340)
                Spacer()
                Button { Task { await load() } } label: {
                    Image(systemName: "arrow.clockwise").font(.jb(12))
                }
                .buttonStyle(JBIconButtonStyle(size: 26))
            }
            .padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 8)

            Form {
                switch tab {
                case .mcps:
                    Section("Configured MCP Servers (\(mcps.count))") {
                        if mcps.isEmpty {
                            Text(loading ? "Loading…" : "No MCP servers configured.").foregroundStyle(JB.ink3)
                        }
                        ForEach(mcps, id: \.id) { m in
                            HStack(spacing: 10) {
                                Circle().fill(m.enabled ? JB.live : JB.ink3.opacity(0.35)).frame(width: 7, height: 7)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(m.name).font(.jb(13, .medium))
                                    if !m.cmd.isEmpty {
                                        Text(m.cmd).font(.jbMono(10.5)).foregroundStyle(JB.ink3).lineLimit(1)
                                    }
                                }
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { m.enabled },
                                    set: { v in Task { _ = try? await APIClient.shared.sendJSON("api/mcp/\(m.id)/toggle", body: ["enabled": v]); await load() } }
                                ))
                                .labelsHidden()
                                .toggleStyle(.switch)
                            }
                        }
                    }
                case .plugins:
                    Section("Installed Plugins (\(plugins.count))") {
                        if plugins.isEmpty {
                            Text(loading ? "Loading…" : "No plugins installed.").foregroundStyle(JB.ink3)
                        }
                        ForEach(plugins, id: \.id) { p in
                            HStack(spacing: 10) {
                                Circle().fill(p.enabled ? JB.live : JB.ink3.opacity(0.35)).frame(width: 7, height: 7)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(p.name).font(.jb(13, .medium))
                                    if !p.version.isEmpty {
                                        Text("v\(p.version)").font(.jbMono(10.5)).foregroundStyle(JB.ink3)
                                    }
                                }
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { p.enabled },
                                    set: { v in Task { _ = try? await APIClient.shared.sendJSON("api/plugins/\(p.id)/toggle", body: ["enabled": v]); await load() } }
                                ))
                                .labelsHidden()
                                .toggleStyle(.switch)
                            }
                        }
                    }
                case .skills:
                    Section("Skills (\(skills.count))") {
                        if skills.isEmpty {
                            Text(loading ? "Loading…" : "No skills configured.").foregroundStyle(JB.ink3)
                        }
                        ForEach(skills, id: \.id) { s in
                            HStack(spacing: 10) {
                                Circle().fill(s.enabled ? JB.live : JB.ink3.opacity(0.35)).frame(width: 7, height: 7)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(s.name).font(.jb(13, .medium))
                                    if !s.desc.isEmpty {
                                        Text(s.desc).font(.jb(11.5)).foregroundStyle(JB.ink3).lineLimit(2)
                                    }
                                }
                                Spacer()
                            }
                        }
                    }
                case .memory:
                    Section("Active Shared Memory (\(memories.count))") {
                        if memories.isEmpty {
                            Text(loading ? "Loading…" : "No shared memories yet.").foregroundStyle(JB.ink3)
                        }
                        ForEach(memories, id: \.id) { mem in
                            HStack(alignment: .top, spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(mem.text).font(.jb(12.5)).foregroundStyle(JB.ink).lineLimit(3)
                                    Text(mem.project).font(.jbMono(10.5)).foregroundStyle(JB.ink3)
                                }
                                Spacer()
                                Button {
                                    Task {
                                        _ = try? await APIClient.shared.sendJSON("api/shared-memory/\(mem.id)", method: "DELETE")
                                        await load()
                                    }
                                } label: {
                                    Image(systemName: "trash").font(.jb(11)).foregroundStyle(JB.ink3)
                                }
                                .buttonStyle(.plain)
                                .help("Archive memory")
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
        }
        .task { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        async let mReq: JSONValue? = try? APIClient.shared.getJSON("api/mcp")
        async let pReq: JSONValue? = try? APIClient.shared.getJSON("api/plugins")
        async let sReq: JSONValue? = try? APIClient.shared.getJSON("api/skills")
        async let memReq: JSONValue? = try? APIClient.shared.getJSON("api/shared-memory", query: ["limit": "60"])
        let (m, p, s, mem) = await (mReq, pReq, sReq, memReq)

        mcps = (m?["servers"]?.arrayValue ?? m?.arrayValue ?? []).compactMap { o in
            guard let id = o["id"]?.stringValue else { return nil }
            return (id, o["name"]?.stringValue ?? id, o["enabled"]?.boolValue ?? ((o["enabled"]?.intValue ?? 0) != 0),
                    o["command"]?.stringValue ?? o["url"]?.stringValue ?? "")
        }
        plugins = (p?["plugins"]?.arrayValue ?? p?.arrayValue ?? []).compactMap { o in
            guard let id = o["id"]?.stringValue else { return nil }
            return (id, o["name"]?.stringValue ?? id, o["enabled"]?.boolValue ?? false, o["version"]?.stringValue ?? "")
        }
        skills = (s?["skills"]?.arrayValue ?? s?.arrayValue ?? []).compactMap { o in
            guard let id = o["id"]?.stringValue ?? o["name"]?.stringValue else { return nil }
            return (id, o["name"]?.stringValue ?? id, o["enabled"]?.boolValue ?? true, o["description"]?.stringValue ?? "")
        }
        memories = (mem?["facts"]?.arrayValue ?? []).compactMap { o in
            guard let id = o["id"]?.stringValue, let txt = o["text"]?.stringValue else { return nil }
            return (id, o["project"]?.stringValue ?? "global", txt)
        }
    }
}


/// Personal Agent proactivity: how much it does on its own, and the opt-in briefing.
private struct ProactivitySection: View {
    @State private var mode = "off"
    @State private var briefing = false
    @State private var loaded = false

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                JBSegmented(Binding(get: { mode }, set: { setMode($0) }),
                            [("off", "Off"), ("read_only", "Suggest"), ("full", "Act")])
                Text(mode == "off" ? "Only acts when you ask."
                     : mode == "read_only" ? "Reads email, calendar and notes in the background and suggests things."
                     : "Also adds confirmed events and shopping on its own (undoable).")
                    .font(.jb(11.5)).foregroundStyle(JB.ink3)
            }
            Toggle("Daily briefing", isOn: Binding(get: { briefing }, set: { setBriefing($0) }))
        } header: {
            Text("Proactivity")
        }
        .disabled(!loaded)
        .task { await load() }
    }

    private func load() async {
        if let p: JSONValue = try? await APIClient.shared.getJSON("api/proactive"), let m = p["mode"]?.stringValue { mode = m }
        if let p = try? await APIClient.shared.getPrefs() { briefing = p["briefing_enabled"]?.boolValue ?? false }
        loaded = true
    }

    private func setMode(_ m: String) {
        mode = m
        Task { _ = try? await APIClient.shared.sendJSON("api/proactive", body: ["mode": m]) }
    }

    private func setBriefing(_ on: Bool) {
        briefing = on
        Task { await APIClient.shared.setPref("briefing_enabled", value: on) }
    }
}
