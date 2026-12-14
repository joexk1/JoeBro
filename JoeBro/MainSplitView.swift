import SwiftUI

/// Custom split layout: flat panels over the backdrop, sidebar on the left.
struct MainSplitView: View {
    @Environment(AppStore.self) private var store
    @State private var sidebarVisible = true
    @State private var autoHidSidebar = false   // tucked away by a narrow window (comes back when it widens)
    @State private var detailWidth: CGFloat = 1000
    @State private var nav = AgentNav.shared
    @State private var showPalette = false
    @State private var isFullscreen =
        NSApp.windows.contains { $0.styleMask.contains(.fullScreen) }

    var body: some View {
        ZStack(alignment: .top) {
            HStack(spacing: 0) {
                // Width animates (no insert/remove), so the chat panel and its
                // header slide in one smooth motion instead of jumping.
                SidebarView()
                    .frame(width: 260)
                    .jbSurface(.panel, radius: JB.rPanel, stroke: false)   // a soft fill, no outline
                    .frame(width: sidebarVisible ? 260 : 0, alignment: .trailing)
                    // Clips only while hiding, so the appearance panel can float past the edge.
                    .clipShape(Rectangle().inset(by: sidebarVisible ? -600 : 0))
                    .opacity(sidebarVisible ? 1 : 0)
                    .padding(.trailing, sidebarVisible ? 10 : 0)
                    .allowsHitTesting(sidebarVisible)
                    .accessibilityHidden(!sidebarVisible)
                    .zIndex(1)
                detail
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { detailWidth = $0 }
                    .id(store.activeTab)
                    .transition(.opacity.combined(with: .offset(y: 6)))
            }
            .padding(10)
            .onGeometryChange(for: Bool.self) { $0.size.width < 720 } action: { narrow in
                if narrow, sidebarVisible { sidebarVisible = false; autoHidSidebar = true }
                else if !narrow, autoHidSidebar { sidebarVisible = true; autoHidSidebar = false }
            }
            // The panels float BELOW the traffic lights instead of colliding
            // with them; fullscreen hides the lights so the band collapses.
            .padding(.top, isFullscreen ? 2 : 26)
            .animation(JB.smooth, value: sidebarVisible)
            .animation(JB.smooth, value: store.activeTab)

            if showPalette {
                Color.black.opacity(0.22)
                    .ignoresSafeArea()
                    .onTapGesture { showPalette = false }
                    .transition(.opacity)
                CommandPalette(isPresented: $showPalette,
                               toggleSidebar: { sidebarVisible.toggle() })
                    .padding(.top, 96)
                    .transition(.opacity.combined(with: .offset(y: -6)))
            }
        }
        .animation(JB.snap, value: showPalette)
        .onReceive(NotificationCenter.default.publisher(for: .jbOpenPalette)) { _ in showPalette.toggle() }
        .onReceive(NotificationCenter.default.publisher(for: .jbToggleSidebar)) { _ in sidebarVisible.toggle() }
        .task { nav.startPolling() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { note in
            if (note.object as? NSWindow)?.isMainWindow == true { isFullscreen = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { note in
            if (note.object as? NSWindow)?.isMainWindow == true { isFullscreen = false }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if nav.panes.count > 1 {
            // Tiling, like a window manager: 2 side by side; 3 = one full-height left + two stacked right;
            // 4 = quarters. Columns are the panes' order, so ⌘[ / ⌘] walk them left-to-right, top-to-bottom.
            let p = nav.panes
            // Too narrow to give each column ~360pt: stack them, like a tiling WM flipping orientation.
            if detailWidth < CGFloat(p.count == 4 ? 2 : min(p.count, 2)) * 360 + 10 {
                VStack(spacing: 10) { ForEach(p, id: \.self) { pane($0) } }
            } else {
            HStack(spacing: 10) {
                if p.count == 4 {
                    VStack(spacing: 10) { pane(p[0]); pane(p[2]) }
                    VStack(spacing: 10) { pane(p[1]); pane(p[3]) }
                } else {
                    pane(p[0])
                    VStack(spacing: 10) { ForEach(p.dropFirst(), id: \.self) { pane($0) } }
                }
            }
            }
        } else if let id = nav.openID {
            CodingAgentConversation(agentID: id, sidebarVisible: $sidebarVisible)
        } else {
            ChatView(sidebarVisible: $sidebarVisible)
        }
    }

    /// One split pane: clicking anywhere in it focuses it (the composer, ⌘W and the sidebar act on the focused pane).
    private func pane(_ id: String) -> some View {
        let focused = nav.openID == id
        return CodingAgentConversation(agentID: id, sidebarVisible: $sidebarVisible)
            .id(id)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(RoundedRectangle(cornerRadius: JB.rPanel, style: .continuous)
                .strokeBorder(JB.accent.opacity(focused ? 0.55 : 0), lineWidth: 1).allowsHitTesting(false))
            .opacity(focused ? 1 : 0.92)
            .simultaneousGesture(TapGesture().onEnded {
                if let i = nav.panes.firstIndex(of: id), nav.focus != i { nav.focus = i }
            })
            .animation(JB.snap, value: focused)
    }
}
