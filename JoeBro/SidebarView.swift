import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct SidebarView: View {
    @Environment(AppStore.self) private var store
    @State private var agentsExpanded = true
    @State private var showNewCodingAgent = false
    var body: some View {
        @Bindable var store = store
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                JoeBroJ().fill(JB.ink).frame(width: 17, height: 17)
                    .padding(.leading, 2)
                    .accessibilityLabel("JoeBro")
                Spacer()
                Button {
                    NotificationCenter.default.post(name: .jbOpenPalette, object: nil)
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .buttonStyle(JBIconButtonStyle(size: 26))
                .help("Command palette (⌘K)")
                Button {
                    showNewCodingAgent = true
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(JBIconButtonStyle(size: 26))
                .help("New Agent (⌘N)")
            }
            .padding(.top, 14)
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(JB.ink3)
                    .font(.jb(11))
                TextField("Filter agents", text: $store.sessionSearch)
                    .textFieldStyle(.plain)
                    .font(.jb(13))
            }
            .jbField()
            .padding(.horizontal, 12)
            .padding(.bottom, 6)

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    // ponytail: one personal agent, same thread as the phone — no workspace chats in Lean
                    let personalOpen = AgentNav.shared.openID == nil && store.selectedSessionID == personalSessionID
                    Button {
                        AgentNav.shared.close()
                        store.select(personalSessionID)
                    } label: {
                        let working = store.workingSessions.contains(personalSessionID)
                        HStack(spacing: 10) {
                            PersonalAgentFace(working: working, size: 30)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Personal Agent").font(.jb(13, .medium)).foregroundStyle(JB.ink)
                                Text(working ? "On it" : "Standing by").font(.jb(11)).foregroundStyle(working ? JB.accent : JB.ink3)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 6).padding(.vertical, 6)
                        .background(personalOpen ? JB.ink.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 7))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 6)
                    // Coding agents — T3-style orchestrator list (pinned + live + recent)
                    HStack(spacing: 4) {
                        sectionHeader("Agents", expanded: $agentsExpanded)
                        Spacer(minLength: 0)
                        Text("\(AgentNav.shared.runs.count)").font(.jbMono(11)).foregroundStyle(JB.ink3)
                            .padding(.trailing, 12)
                    }
                    if agentsExpanded {
                        SidebarCodingAgents(filter: store.sessionSearch, onNewAgent: { showNewCodingAgent = true })
                    }

                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
            .onReceive(NotificationCenter.default.publisher(for: .jbNewCodingAgent)) { _ in
                showNewCodingAgent = true
            }

            Rectangle().fill(JB.line).frame(height: 1)
            HStack(spacing: 4) {
                let nav = AgentNav.shared
                Button { Task { await nav.refresh() } } label: {
                    HStack(spacing: 6) {
                        Circle().fill(nav.offline ? JB.warn : nav.hasCurrentActivity ? JB.accent : JB.ink3).frame(width: 6, height: 6)
                        Text(nav.offline ? "Offline · Retry" : nav.hasCurrentActivity ? "Connected" : "Syncing…")
                            .font(.jb(11, .medium)).foregroundStyle(JB.ink3)
                    }.padding(.leading, 6).frame(height: 26).contentShape(Rectangle())
                }.buttonStyle(.plain).help("Refresh agents")
                Spacer()
                JBMenu(closesOnPick: false) {
                    GlassTunerPopover()
                } label: {
                    Image(systemName: "circle.lefthalf.filled")
                        .font(.jb(13)).foregroundStyle(JB.ink2)
                        .frame(width: 26, height: 26)
                }
                .help("Appearance")
                SettingsLink {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(JBIconButtonStyle(size: 26))
                .help("Settings (⌘,)")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

        }
        .sheet(isPresented: $showNewCodingAgent) {
            NewCodingAgentSheet { startedID in
                if let startedID {
                    AgentNav.shared.open(startedID)
                    store.activeTab = .chat
                }
            }
        }
        .task { if AgentNav.shared.openID == nil && store.selectedSessionID == nil { store.select(personalSessionID) } }
        // Closing/hiding the open agent always lands on the Personal Agent.
        .onChange(of: AgentNav.shared.openID) { _, new in
            if new == nil && store.selectedSessionID != personalSessionID { store.select(personalSessionID) }
        }
    }

    private func sectionHeader(_ text: String, expanded: Binding<Bool>) -> some View {
        Button {
            withAnimation(JB.smooth) { expanded.wrappedValue.toggle() }
        } label: {
            JBSectionHeader(title: text) {
                Image(systemName: "chevron.right")
                    .font(.jb(8, .semibold))
                    .foregroundStyle(JB.ink3)
                    .rotationEffect(.degrees(expanded.wrappedValue ? 90 : 0))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .padding(.top, 14)
        .padding(.bottom, 4)
    }
}

/// The one Personal Agent thread, shared with the phone.
let personalSessionID = "joebro_ios_main"
