import Foundation
import CoreServices

/// Watches a local folder tree (FSEvents) so the sidebar's file list updates the
/// moment anything inside it is created, renamed or deleted.
final class WorkdirWatcher {
    private var stream: FSEventStreamRef?
    private let onChange: () -> Void

    init?(path: String, onChange: @escaping () -> Void) {
        self.onChange = onChange
        var ctx = FSEventStreamContext(version: 0, info: nil, retain: nil, release: nil, copyDescription: nil)
        ctx.info = Unmanaged.passUnretained(self).toOpaque()
        let cb: FSEventStreamCallback = { _, info, numEvents, eventPaths, _, _ in
            guard let info else { return }
            let ignored = ["/.git/", "/node_modules/", "/target/", "/.venv/", "/__pycache__/", "/.build/"]
            if let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String], numEvents > 0 {
                let relevant = paths.contains { p in !ignored.contains { seg in p.contains(seg) } }
                guard relevant else { return }
            }
            Unmanaged<WorkdirWatcher>.fromOpaque(info).takeUnretainedValue().onChange()
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents)
        guard let s = FSEventStreamCreate(nil, cb, &ctx, [path] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.6,
                                          flags) else { return nil }
        stream = s
        FSEventStreamSetDispatchQueue(s, .main)
        FSEventStreamStart(s)
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
