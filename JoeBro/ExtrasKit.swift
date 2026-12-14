import SwiftUI

/// Small icon-only toolbar button.
struct ExtrasIconButton: View {
    let symbol: String
    let help: String
    var active = false
    let action: () -> Void
    var body: some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(JBIconButtonStyle(size: 26, active: active))
            .help(help)
    }
}

/// A row that reveals its actions on hover (always visible when `pinned`).
struct HoverActionRow<Lead: View, Actions: View>: View {
    var pinned = false
    @ViewBuilder var lead: Lead
    @ViewBuilder var actions: Actions
    @State private var hovering = false
    var body: some View {
        HStack(spacing: JB.s3) {
            lead
            Spacer(minLength: 8)
            actions.opacity(hovering || pinned ? 1 : 0).allowsHitTesting(hovering || pinned)
        }
        .jbCard(padding: JB.s3)
        .overlay(RoundedRectangle(cornerRadius: JB.rCard, style: .continuous).fill(hovering ? JB.hover.opacity(0.35) : .clear).allowsHitTesting(false))
        .onHover { h in withAnimation(JB.fade) { hovering = h } }
    }
}

/// "LABEL" eyebrow over a control, for forms.
struct ExtrasField<Control: View>: View {
    let label: String
    @ViewBuilder var control: Control
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).jbEyebrow()
            control
        }
    }
}

/// Sheet header: title left, actions right, hairline beneath.
struct ExtrasSheetHeader<Actions: View>: View {
    let title: String
    @ViewBuilder var actions: Actions
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(title).font(.jb(14, .semibold)).foregroundStyle(JB.ink)
                Spacer()
                actions
            }.padding(JB.s3)
            Rectangle().fill(JB.line).frame(height: 1)
        }
    }
}

/// Choose a folder on this Mac into `path`.
func chooseFolder(into path: Binding<String>) {
    #if os(macOS)
    let p = NSOpenPanel()
    p.canChooseDirectories = true; p.canChooseFiles = false; p.allowsMultipleSelection = false
    if p.runModal() == .OK, let url = p.url { path.wrappedValue = url.path }
    #endif
}

