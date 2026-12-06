import Foundation
import Synchronization
#if os(macOS)
import CoreServices
#endif

/// The set of folders that changed since the tree was last brought up to date,
/// stored as a tree of path components below the scan root.
nonisolated struct ChangeTree: Sendable {
    /// Something directly inside this folder was added, removed or modified.
    var isChanged = false
    /// Everything below this folder must be scanned again.
    var isDeep = false
    var children: [String: ChangeTree] = [:]

    var isEmpty: Bool { !isChanged && !isDeep && children.isEmpty }

    mutating func mark(_ components: ArraySlice<Substring>, deep: Bool) {
        guard let first = components.first else {
            isChanged = true
            if deep { isDeep = true }
            return
        }
        children[String(first), default: ChangeTree()].mark(components.dropFirst(), deep: deep)
    }

    mutating func merge(_ other: ChangeTree) {
        isChanged = isChanged || other.isChanged
        isDeep = isDeep || other.isDeep
        for (name, child) in other.children { children[name, default: ChangeTree()].merge(child) }
    }
}

/// A position in the system's file-system event log from which changes can be replayed later,
/// even after the app was quit.
nonisolated struct ResumePoint: Sendable, Equatable {
    var eventID: UInt64
    /// Identifies the event log itself. It changes when the system discards the log,
    /// after which older event IDs mean nothing.
    var logID: String
}

/// Watches a folder tree for changes with FSEvents and collects the folders that changed.
///
/// `signals` yields whenever there is something new to pick up with `takeChanges()`.
/// FSEvents reports changes per folder ("something in here changed"), which is exactly
/// what the scanner needs to re-read. On platforms without FSEvents nothing is ever reported.
nonisolated final class FolderWatcher: Sendable {
    struct Batch: Sendable {
        var changes = ChangeTree()
        /// The last event included in `changes`, if any arrived.
        var eventID: UInt64?
        /// `false` while changes from before the watcher started are still being replayed.
        var isCaughtUp = true
    }

    let signals: AsyncStream<Void>
    /// The event log position when watching began.
    let startEventID: UInt64
    private let sink: Sink
    #if os(macOS)
    private nonisolated(unsafe) let stream: FSEventStreamRef?
    private let isStopped = Atomic<Bool>(false)
    #endif

    /// Seconds FSEvents waits to batch changes together before reporting them.
    private static let latency = 1.0

    /// Starts watching `url`. With `since`, changes made after that point in the event log are
    /// replayed first; otherwise only changes from now on are reported.
    init(_ url: URL, since: UInt64? = nil) {
        let (signals, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        self.signals = signals
        sink = Sink(root: Self.realPath(of: url), isCaughtUp: since == nil, continuation: continuation)

        #if os(macOS)
        startEventID = FSEventsGetCurrentEventId()
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passRetained(sink).toOpaque(),
            retain: nil,
            release: { info in
                if let info { Unmanaged<Sink>.fromOpaque(info).release() }
            },
            copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, ids in
            guard let info else { return }
            let sink = Unmanaged<Sink>.fromOpaque(info).takeUnretainedValue()
            let paths = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
            sink.record(paths, flags: UnsafeBufferPointer(start: flags, count: count),
                        ids: UnsafeBufferPointer(start: ids, count: count))
        }
        let created = FSEventStreamCreate(
            nil, callback, &context, [sink.root.isEmpty ? "/" : sink.root] as CFArray,
            since ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow), Self.latency,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes))
        if let created {
            FSEventStreamSetDispatchQueue(created, DispatchQueue(label: "TreeDisk.FolderWatcher", qos: .utility))
            if FSEventStreamStart(created) {
                stream = created
            } else {
                FSEventStreamInvalidate(created)
                FSEventStreamRelease(created)
                stream = nil
            }
        } else {
            // The stream never took ownership of the retained sink.
            Unmanaged.passUnretained(sink).release()
            stream = nil
        }
        #else
        startEventID = 0
        #endif
    }

    deinit { stop() }

    /// Whether changes are actually being delivered.
    var isWatching: Bool {
        #if os(macOS)
        stream != nil
        #else
        false
        #endif
    }

    /// The changes collected since the last call. With `peekingOnly` they stay collected.
    func takeChanges(peekingOnly: Bool = false) -> Batch { sink.take(keeping: peekingOnly) }

    /// Returns changes that couldn't be applied, so they come up again with the next signal.
    func putBack(_ batch: Batch) { sink.putBack(batch) }

    func stop() {
        #if os(macOS)
        guard let stream, !isStopped.exchange(true, ordering: .relaxed) else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        #endif
        sink.finish()
    }

    /// Identifies the event log covering `url`, or `nil` if its volume keeps none.
    static func logID(for url: URL) -> String? {
        #if os(macOS)
        func id(of path: String) -> String? {
            var info = stat()
            guard stat(path, &info) == 0, let uuid = FSEventsCopyUUIDForDevice(info.st_dev) else { return nil }
            return CFUUIDCreateString(nil, uuid) as String?
        }
        let path = realPath(of: url)
        guard var result = id(of: path) else { return nil }
        // A scan of the startup disk also covers the data volume, which keeps its own log.
        if path == "/", let data = id(of: "/System/Volumes/Data") { result += "+" + data }
        return result
        #else
        return nil
        #endif
    }

    /// Events carry real paths, so symlinks in the root have to be resolved before comparing.
    /// (`realpath`, because URL's own resolving turns `/private/tmp` back into `/tmp`.)
    private static func realPath(of url: URL) -> String {
        var path = url.path(percentEncoded: false)
        if let resolved = realpath(path, nil) {
            path = String(cString: resolved)
            free(resolved)
        }
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    private final class Sink: Sendable {
        /// The watched folder's path without a trailing slash (so empty for `/`).
        let root: String
        private let pending: Mutex<Batch>
        private let continuation: AsyncStream<Void>.Continuation

        init(root: String, isCaughtUp: Bool, continuation: AsyncStream<Void>.Continuation) {
            self.root = root == "/" ? "" : root
            self.continuation = continuation
            pending = Mutex(Batch(isCaughtUp: isCaughtUp))
        }

        func take(keeping: Bool) -> Batch {
            pending.withLock { batch in
                defer { if !keeping { batch = Batch(isCaughtUp: batch.isCaughtUp) } }
                return batch
            }
        }

        func putBack(_ old: Batch) {
            pending.withLock { batch in
                batch.changes.merge(old.changes)
                if let id = old.eventID { batch.eventID = max(batch.eventID ?? 0, id) }
            }
            continuation.yield()
        }

        func finish() { continuation.finish() }

        #if os(macOS)
        func record(_ paths: [String], flags: UnsafeBufferPointer<FSEventStreamEventFlags>,
                    ids: UnsafeBufferPointer<FSEventStreamEventId>) {
            let deepFlags = FSEventStreamEventFlags(
                kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                    | kFSEventStreamEventFlagKernelDropped)
            let historyDone = FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)
            let didRecord = pending.withLock { batch in
                var didRecord = false
                for index in 0..<min(paths.count, flags.count) {
                    if flags[index] & historyDone != 0 {
                        batch.isCaughtUp = true
                        didRecord = true
                        continue
                    }
                    let path = paths[index]
                    guard path.hasPrefix(root) else { continue }
                    let relative = path.dropFirst(root.count)
                    guard relative.isEmpty || relative.hasPrefix("/") else { continue }
                    batch.changes.mark(relative.split(separator: "/")[...], deep: flags[index] & deepFlags != 0)
                    batch.eventID = max(batch.eventID ?? 0, ids[index])
                    didRecord = true
                }
                return didRecord
            }
            if didRecord { continuation.yield() }
        }
        #endif
    }
}
