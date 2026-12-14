import SwiftUI
import AppKit

/// NSTextView that reports focus changes so the composer can draw its ring.
final class ChatFocusTextView: NSTextView {
    var onFocus: ((Bool) -> Void)?
    /// Files dropped or pasted become attachments (copied somewhere the harness can read),
    /// never their path typed into the text.
    var onFiles: (([URL]) -> Void)?

    private func takeFiles(_ pb: NSPasteboard) -> Bool {
        guard let onFiles else { return false }
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            onFiles(urls.map(Self.stage))
            return true
        }
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            if let data = pb.data(forType: type) {
                let png = type == .png ? data : (NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) ?? data)
                let file = Self.dropsDir.appendingPathComponent("paste-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(6)).png")
                if (try? png.write(to: file)) != nil { onFiles([file]); return true }
            }
        }
        return false
    }

    static var dropsDir: URL {
        let d = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("joebro-drops", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Copy into our drops folder: screenshot thumbnails live in a sandboxed temp dir harnesses can't read.
    static func stage(_ url: URL) -> URL {
        let copy = dropsDir.appendingPathComponent("drop-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(6))-" + url.lastPathComponent.replacingOccurrences(of: " ", with: "_"))
        return (try? FileManager.default.copyItem(at: url, to: copy)) != nil ? copy : url
    }

    override func paste(_ sender: Any?) {
        if !takeFiles(.general) { super.paste(sender) }
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        takeFiles(sender.draggingPasteboard) || super.performDragOperation(sender)
    }
    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocus?(true) }
        return ok
    }
    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocus?(false) }
        return ok
    }
}

/// The chat input: hand-wrapped NSTextView (the canonical macOS approach —
/// SwiftUI's vertical TextField mis-wraps when focused). Wraps at its width,
/// grows with content to maxHeight, scrolls beyond, Enter sends,
/// Shift-Enter inserts a newline at the cursor. `onKey` sees ↑ ↓ ↩ ⇥ esc
/// first; return true to swallow.
struct ChatInputTextView: NSViewRepresentable {
    @Binding var text: String
    var revision = 0            // lets a caller that doesn't redraw per keystroke still push text it set
    @Binding var height: CGFloat
    var focused: Binding<Bool>? = nil
    var maxHeight: CGFloat = 190
    var onKey: ((ChatKey) -> Bool)? = nil
    var onFiles: (([URL]) -> Void)? = nil
    var onSend: () -> Void

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.verticalScroller?.alphaValue = 0.5
        let tv = ChatFocusTextView(frame: .zero)
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = tv
        tv.delegate = context.coordinator
        tv.drawsBackground = false
        tv.isRichText = false
        tv.allowsUndo = true
        tv.font = JBFonts.nsFont(13, mono: true)
        tv.textColor = NSColor(JB.ink)
        tv.insertionPointColor = NSColor(JB.accent)
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        // macOS parks a Writing Tools button on the field's edge: a stray glyph in a terminal-like composer.
        if #available(macOS 15.0, *) { tv.writingToolsBehavior = .none }
        tv.textContainerInset = NSSize(width: 0, height: 2)
        tv.string = text
        tv.onFiles = onFiles
        tv.onFocus = { [weak coordinator = context.coordinator] f in
            DispatchQueue.main.async { coordinator?.parent.focused?.wrappedValue = f }
        }
        context.coordinator.textView = tv
        DispatchQueue.main.async {
            tv.window?.makeFirstResponder(tv)
            context.coordinator.remeasure()
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let tv = scroll.documentView as? NSTextView else { return }
        (tv as? ChatFocusTextView)?.onFiles = onFiles
        tv.textColor = NSColor(JB.ink)
        tv.insertionPointColor = NSColor(JB.accent)
        if tv.string != text {
            tv.string = text
            tv.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            context.coordinator.remeasure()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ChatInputTextView
        weak var textView: NSTextView?

        init(_ parent: ChatInputTextView) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let tv = textView else { return }
            parent.text = tv.string
            remeasure(now: true)
        }

        /// `now` (from a keystroke) sizes the box in the same pass, so a new line never scrolls the text
        /// up for a frame before the box grows; from a SwiftUI update it must wait a turn.
        func remeasure(now: Bool = false) {
            guard let tv = textView,
                  let layout = tv.layoutManager, let container = tv.textContainer else { return }
            layout.ensureLayout(for: container)
            let used = layout.usedRect(for: container).height + tv.textContainerInset.height * 2
            let clamped = min(max(used + 2, 22), parent.maxHeight)
            if abs(clamped - parent.height) > 0.5 {
                if now { parent.height = clamped } else { DispatchQueue.main.async { self.parent.height = clamped } }
            }
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            let key: ChatKey?
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)): key = .up
            case #selector(NSResponder.moveDown(_:)): key = .down
            case #selector(NSResponder.insertTab(_:)): key = .tab
            case #selector(NSResponder.cancelOperation(_:)): key = .escape
            case #selector(NSResponder.insertNewline(_:)):
                key = NSApp.currentEvent?.modifierFlags.contains(.shift) == true ? nil : .enter
            default: key = nil
            }
            if let key, parent.onKey?(key) == true { return true }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                    return false   // Shift-Enter: default newline at the cursor
                }
                parent.onSend()
                return true        // Enter: send, swallow the newline
            }
            return false
        }
    }
}
