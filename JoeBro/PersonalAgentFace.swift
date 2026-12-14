import SwiftUI
import AppKit

/// The Personal Agent's face: the same figure as the phone (JoeBroFigure), blinking, glancing and breathing.
/// Colour: Settings › Personal Agent (stored as "joeBroColor" hex, same key as iOS); unset = the accent.
enum PersonalAgentTint {
    static let key = "joeBroColor"

    static func color(_ hex: String) -> Color {
        guard let v = UInt32(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) else { return JB.accent }
        return Color(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }

    static func hex(_ color: Color) -> String {
        let c = NSColor(color).usingColorSpace(.sRGB) ?? .white
        return String(format: "%02X%02X%02X", Int(round(c.redComponent * 255)), Int(round(c.greenComponent * 255)), Int(round(c.blueComponent * 255)))
    }
}

struct PersonalAgentFace: View {
    var working = false
    var size: CGFloat = 28
    @AppStorage(PersonalAgentTint.key) private var tintHex = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var blinking = false
    @State private var glance: CGFloat = 0
    @State private var step = 0

    private var tint: Color { tintHex.isEmpty ? JB.accent : PersonalAgentTint.color(tintHex) }

    var body: some View {
        Figure(thinking: working, eyesClosed: blinking, color: tint,
               glance: working ? [-2.5, 0, 2.5][step % 3] : glance)
            .frame(width: 72, height: 72)                       // drawn on the phone's 72pt grid, then scaled
            .scaleEffect(size / 72)
            .frame(width: size, height: size)
            .task(id: reduceMotion) {
                guard !reduceMotion else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(3.6))
                    withAnimation(.easeInOut(duration: 0.16)) { glance = [-1.5, 0, 1.5].randomElement() ?? 0 }
                    withAnimation(.easeInOut(duration: 0.09)) { blinking = true }
                    try? await Task.sleep(for: .milliseconds(145))
                    withAnimation(.easeOut(duration: 0.13)) { blinking = false }
                }
            }
            .task(id: working) {
                guard working, !reduceMotion else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(900))
                    withAnimation(.easeInOut(duration: 0.24)) { step += 1 }
                }
            }
            .accessibilityLabel("Personal Agent")
    }

    private struct Figure: View {
        let thinking: Bool
        let eyesClosed: Bool
        let color: Color
        let glance: CGFloat
        @Environment(\.self) private var env

        private var ink: Color {
            let c = color.resolve(in: env)
            let lum = Double(c.red) * 0.299 + Double(c.green) * 0.587 + Double(c.blue) * 0.114
            return lum < 0.5 ? .white : .black
        }

        var body: some View {
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(color)
                    .shadow(color: color.opacity(0.25), radius: thinking ? 17 : 9)
                HStack(spacing: 13) {
                    brow(left: true)
                    brow(left: false)
                }
                .offset(y: -14)
                HStack(spacing: 16) {
                    eye(left: true)
                    eye(left: false)
                }
                .offset(x: glance, y: -5)
                ZStack {
                    Path { p in
                        p.move(to: CGPoint(x: 28, y: 43))
                        p.addQuadCurve(to: CGPoint(x: 44, y: 43), control: CGPoint(x: 36, y: 49))
                    }
                    .stroke(ink.opacity(0.77), style: StrokeStyle(lineWidth: 2.1, lineCap: .round))
                    .opacity(thinking ? 0 : 1)
                    Capsule().fill(ink.opacity(0.75)).frame(width: 9, height: 2).offset(x: 2, y: 10)
                        .opacity(thinking ? 1 : 0)
                }
                .frame(width: 72, height: 72)
            }
            .animation(.easeInOut(duration: 0.25), value: thinking)
            .animation(.easeInOut(duration: 0.25), value: color)
            .accessibilityHidden(true)
        }

        private func brow(left: Bool) -> some View {
            Capsule().fill(ink.opacity(0.74)).frame(width: 8, height: 1.7)
                .rotationEffect(.degrees(thinking ? (left ? -14 : 7) : 0))
        }

        private func eye(left: Bool) -> some View {
            Capsule().fill(ink.opacity(0.83))
                .frame(width: 4.5, height: eyesClosed ? 1.5 : (thinking && !left ? 6 : 8))
        }
    }
}

/// Settings › Personal Agent: his colour (shared key with the phone's setting).
struct PersonalAgentColorRow: View {
    @AppStorage(PersonalAgentTint.key) private var tintHex = ""

    var body: some View {
        HStack(spacing: 12) {
            PersonalAgentFace(size: 30)
            ColorPicker("Colour", selection: Binding(
                get: { tintHex.isEmpty ? JB.accent : PersonalAgentTint.color(tintHex) },
                set: { tintHex = PersonalAgentTint.hex($0) }), supportsOpacity: false)
            if !tintHex.isEmpty {
                Button("Match the accent") { tintHex = "" }
                    .buttonStyle(.plain).font(.jb(12)).foregroundStyle(JB.accent)
            }
        }
    }
}
