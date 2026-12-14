import SwiftUI

/// Window background: the user's photo if set, otherwise the palette's
/// dithered backdrop (JBDitherBackdrop).
struct WallpaperBackground: View {
    @Environment(AppStore.self) private var store
    @Environment(GlassSettings.self) private var glass
    @Environment(\.colorScheme) private var scheme
    private let look = JBAppearance.shared
    @State private var cachedImage: NSImage?
    @State private var cachedPath: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var windowActive = true

    private func image(for url: URL) -> NSImage? {
        // Decode once, not on every body evaluation — re-reading a 4K JPEG
        // from disk per render was a constant CPU tax.
        if cachedPath == url.path, let cachedImage { return cachedImage }
        let img = NSImage(contentsOf: url)
        if let cg = img?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            JBAppearance.shared.adoptAccent(from: cg)
        }
        Task { @MainActor in
            cachedImage = img
            cachedPath = url.path
        }
        return img
    }

    var body: some View {
        GeometryReader { geo in
            Group {
                if look.backdrop == .scene {
                    SceneBackdrop(sceneID: look.sceneID,
                                  paused: reduceMotion || !windowActive,
                                  dark: scheme == .dark)
                } else if look.backdrop == .photo || (look.backdrop == .palette && UserDefaults.standard.object(forKey: "jbBackdrop") == nil),
                          let url = store.wallpaperURL, let img = image(for: url) {
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                        // Tone the photo toward the app ground (dark: down, light: up) so ink always reads on it.
                        .overlay(JB.bg.opacity(scheme == .dark ? 0.38 : 0.30))
                } else {
                    // ponytail: Lean is solid colour only — no dither/pattern backdrops.
                    JB.bg
                }
            }
        }
        .background(JBWindowActivityProbe { windowActive = $0 })
        .ignoresSafeArea()
    }
}

/// Legacy 1.5 presets, kept only so old settings code compiles; mapped via JBPalette(legacy:).
enum BackgroundPreset: String, CaseIterable, Identifiable {
    case purple, ocean, forest, sunset, graphite

    var id: String { rawValue }

    var label: String {
        switch self {
        case .purple: return "Purple"
        case .ocean: return "Ocean"
        case .forest: return "Forest"
        case .sunset: return "Sunset"
        case .graphite: return "Graphite"
        }
    }

    func colors(dark: Bool) -> [Color] {
        switch (self, dark) {
        case (.purple, true):
            return [Color(red: 0.18, green: 0.10, blue: 0.34),
                    Color(red: 0.30, green: 0.13, blue: 0.44),
                    Color(red: 0.11, green: 0.13, blue: 0.36)]
        case (.purple, false):
            return [Color(red: 0.88, green: 0.83, blue: 0.99),
                    Color(red: 0.93, green: 0.85, blue: 0.99),
                    Color(red: 0.83, green: 0.86, blue: 0.99)]
        case (.ocean, true):
            return [Color(red: 0.05, green: 0.16, blue: 0.34),
                    Color(red: 0.07, green: 0.26, blue: 0.44),
                    Color(red: 0.04, green: 0.12, blue: 0.28)]
        case (.ocean, false):
            return [Color(red: 0.82, green: 0.91, blue: 0.99),
                    Color(red: 0.87, green: 0.95, blue: 0.99),
                    Color(red: 0.80, green: 0.88, blue: 0.97)]
        case (.forest, true):
            return [Color(red: 0.06, green: 0.20, blue: 0.14),
                    Color(red: 0.09, green: 0.28, blue: 0.18),
                    Color(red: 0.05, green: 0.16, blue: 0.13)]
        case (.forest, false):
            return [Color(red: 0.85, green: 0.95, blue: 0.88),
                    Color(red: 0.90, green: 0.97, blue: 0.90),
                    Color(red: 0.82, green: 0.93, blue: 0.86)]
        case (.sunset, true):
            return [Color(red: 0.30, green: 0.12, blue: 0.16),
                    Color(red: 0.40, green: 0.18, blue: 0.12),
                    Color(red: 0.24, green: 0.10, blue: 0.22)]
        case (.sunset, false):
            return [Color(red: 0.99, green: 0.89, blue: 0.83),
                    Color(red: 0.99, green: 0.92, blue: 0.85),
                    Color(red: 0.98, green: 0.86, blue: 0.88)]
        case (.graphite, true):
            return [Color(red: 0.12, green: 0.13, blue: 0.15),
                    Color(red: 0.17, green: 0.18, blue: 0.21),
                    Color(red: 0.10, green: 0.11, blue: 0.13)]
        case (.graphite, false):
            return [Color(red: 0.90, green: 0.91, blue: 0.93),
                    Color(red: 0.94, green: 0.95, blue: 0.96),
                    Color(red: 0.88, green: 0.89, blue: 0.91)]
        }
    }
}
