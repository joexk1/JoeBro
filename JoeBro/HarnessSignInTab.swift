import AppKit
import SwiftUI

/// Which coding harnesses are installed and signed in where they run (this Mac for prod; the agents' Mac
/// through the harness broker for Personal, one row per Claude account), with in-app sign-in the T3 Code
/// way (the backend runs each harness's own login and hands back the link / takes the code).
struct HarnessSignInTab: View {
    struct Harness: Identifiable {
        let id: String
        let name: String
        let installed: Bool
        let signedIn: Bool?
        let method: String
        let canSignIn: Bool
        let message: String
        var flow: Flow?
    }
    struct Flow {
        let phase: String
        let url: String
        let userCode: String
        let acceptsCode: Bool
        let message: String
        var active: Bool { ["starting", "waiting", "verifying"].contains(phase) }
    }

    @State private var harnesses: [Harness] = []
    @State private var whereText = "on this Mac"
    @State private var loading = true
    @State private var codes: [String: String] = [:]
    @State private var errors: [String: String] = [:]
    @State private var poller: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                if loading && harnesses.isEmpty {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Checking \(whereText)…").foregroundStyle(JB.ink3) }
                } else if harnesses.isEmpty {
                    Text("Couldn't reach JoeBro's backend.").foregroundStyle(JB.ink3)
                } else {
                    ForEach(harnesses) { h in row(h) }
                }
            } header: {
                HStack {
                    Text("Coding Agents \(whereText)")
                    Spacer()
                    Button { Task { await load(refresh: true) } } label: {
                        Image(systemName: "arrow.clockwise").font(.jb(11))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(JB.ink3)
                }
            } footer: {
                Text("Sign-in runs each tool's own login. JoeBro never sees or stores your credentials.")
                    .font(.jb(11)).foregroundStyle(JB.ink3)
            }
        }
        .formStyle(.grouped)
        .task { await load(refresh: false) }
        .onDisappear { poller?.cancel() }
    }

    @ViewBuilder
    private func row(_ h: Harness) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ProviderLogoView(model: String(h.id.split(separator: "~").first ?? ""), size: 15)
                VStack(alignment: .leading, spacing: 2) {
                    Text(h.name).font(.jb(13, .medium)).foregroundStyle(JB.ink)
                    Text(statusText(h)).font(.jb(11)).foregroundStyle(JB.ink3)
                }
                Spacer()
                if h.flow?.active == true {
                    Button("Cancel") { Task { await post(h.id, "cancel") } }.buttonStyle(.jbGhost)
                } else if h.installed && h.canSignIn {
                    if h.signedIn == true {
                        if h.id != "agy" {
                            Button("Sign out") { Task { await post(h.id, "logout") } }.buttonStyle(.jbGhost)
                        }
                    } else {
                        Button("Sign in") { Task { await signIn(h.id) } }.buttonStyle(.jbGhost)
                    }
                }
            }
            if let f = h.flow, f.active || f.phase == "failed" {
                flowView(h, f)
            }
            if let e = errors[h.id] {
                Text(e).font(.jb(11)).foregroundStyle(JB.ink2)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func flowView(_ h: Harness, _ f: Flow) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(f.message).font(.jb(11)).foregroundStyle(JB.ink2).fixedSize(horizontal: false, vertical: true)
            if f.active, let url = URL(string: f.url), !f.url.isEmpty {
                HStack(spacing: 8) {
                    Button("Open sign-in page") { NSWorkspace.shared.open(url) }.buttonStyle(.jbGhost)
                    Button("Copy link") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(f.url, forType: .string)
                    }
                    .buttonStyle(.jbGhost)
                    if !f.userCode.isEmpty {
                        Text(f.userCode).font(.jbMono(13)).foregroundStyle(JB.ink).textSelection(.enabled)
                    }
                }
            }
            if f.acceptsCode {
                HStack(spacing: 8) {
                    TextField("Paste the code from the sign-in page", text: Binding(
                        get: { codes[h.id] ?? "" }, set: { codes[h.id] = $0 }))
                        .textFieldStyle(.roundedBorder)
                        .font(.jbMono(12))
                    Button("Send") { Task { await sendCode(h.id) } }
                        .buttonStyle(.jbGhost)
                        .disabled((codes[h.id] ?? "").trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .padding(.leading, 25)
    }

    private func statusText(_ h: Harness) -> String {
        if !h.installed { return "Not installed" }
        if let f = h.flow, f.active { return "Signing in…" }
        switch h.signedIn {
        case .some(true): return h.method.isEmpty ? "Signed in" : "Signed in · \(h.method)"
        case .some(false): return "Not signed in"
        case .none: return h.message.isEmpty ? "Installed" : h.message
        }
    }

    // MARK: - Backend

    private func load(refresh: Bool) async {
        loading = true
        defer { loading = false }
        guard let v: JSONValue = try? await APIClient.shared.getJSON("api/harness-auth", query: refresh ? ["refresh": "1"] : [:]),
              let list = v["harnesses"]?.arrayValue else { return }
        if let w = list.first?["where"]?.stringValue, !w.isEmpty { whereText = w }
        harnesses = list.compactMap { h in
            guard let id = h["id"]?.stringValue else { return nil }
            return Harness(id: id, name: h["name"]?.stringValue ?? id, installed: h["installed"]?.boolValue ?? false,
                           signedIn: h["signed_in"]?.boolValue, method: h["method"]?.stringValue ?? "",
                           canSignIn: h["can_sign_in"]?.boolValue ?? false, message: h["message"]?.stringValue ?? "",
                           flow: h["flow"].flatMap(Self.flow))
        }
        if harnesses.contains(where: { $0.flow?.active == true }) { startPolling() }
    }

    private static func flow(_ f: JSONValue) -> Flow? {
        guard let phase = f["phase"]?.stringValue else { return nil }
        return Flow(phase: phase, url: f["url"]?.stringValue ?? "", userCode: f["user_code"]?.stringValue ?? "",
                    acceptsCode: f["accepts_code"]?.boolValue ?? false, message: f["message"]?.stringValue ?? "")
    }

    private func signIn(_ id: String) async {
        errors[id] = nil
        codes[id] = nil
        let r = try? await APIClient.shared.sendJSON("api/harness-auth/\(id)/login", body: [:])
        if (r?["ok"] as? Bool) == false { errors[id] = r?["detail"] as? String ?? "Couldn't start sign-in." }
        await refreshFlow(id)
        // The localhost-callback link needs nothing else from the user: open it at once.
        if let f = harnesses.first(where: { $0.id == id })?.flow, f.phase == "waiting", let url = URL(string: f.url) {
            NSWorkspace.shared.open(url)
        }
        startPolling()
    }

    private func sendCode(_ id: String) async {
        let code = (codes[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        codes[id] = nil
        let r = try? await APIClient.shared.sendJSON("api/harness-auth/\(id)/code", body: ["code": code])
        errors[id] = (r?["ok"] as? Bool) == false ? (r?["detail"] as? String ?? "Couldn't send the code.") : nil
        await refreshFlow(id)
    }

    private func post(_ id: String, _ action: String) async {
        let r = try? await APIClient.shared.sendJSON("api/harness-auth/\(id)/\(action)", body: [:])
        errors[id] = (r?["ok"] as? Bool) == false ? (r?["detail"] as? String) : nil
        await load(refresh: true)
    }

    private func refreshFlow(_ id: String) async {
        guard let v: JSONValue = try? await APIClient.shared.getJSON("api/harness-auth/\(id)/flow"),
              let i = harnesses.firstIndex(where: { $0.id == id }) else { return }
        harnesses[i].flow = v["flow"].flatMap(Self.flow)
    }

    private func startPolling() {
        guard poller == nil || poller?.isCancelled == true else { return }
        poller = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                let active = harnesses.filter { $0.flow?.active == true }.map(\.id)
                if active.isEmpty { break }
                for id in active { await refreshFlow(id) }
                if !harnesses.contains(where: { $0.flow?.active == true }) {
                    await load(refresh: true)     // a flow just ended: show the new sign-in state
                    break
                }
            }
            poller = nil
        }
    }
}
