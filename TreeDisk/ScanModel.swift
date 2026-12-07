import Foundation
import Observation

/// Capacity figures for the volume containing the scanned folder.
struct VolumeInfo {
    let name: String
    let total: Int64
    let available: Int64
    let isScanRootTheVolume: Bool
    var used: Int64 { max(0, total - available) }
}

@Observable
final class ScanModel {
    enum Phase {
        case idle
        case scanning(ScanProgress)
        case finished
    }

    private(set) var phase: Phase = .idle
    private(set) var rootURL: URL?
    private(set) var root: FileNode?
    private(set) var volume: VolumeInfo?
    /// How long the last full scan took; `nil` when the results came from the cache.
    private(set) var scanDuration: Duration?
    /// `true` while saved results are on screen and still being brought up to date.
    private(set) var isRefreshing = false

    /// Navigation path from the root to the node at the centre of the chart.
    private(set) var stack: [FileNode] = [] {
        didSet {
            items = stack.last?.items().items ?? []
            layout = stack.last.map { SunburstLayout(center: $0, items: items) }
        }
    }
    /// Everything directly inside the centre folder, largest first.
    private(set) var items: [FileNode] = []
    private(set) var layout: SunburstLayout?
    /// Changes when the chart moves to a different folder, but not when its contents are refreshed.
    private(set) var navigationID = 0

    /// The item the pointer is over, in the chart or the list.
    var highlightedPath: [FileNode]?

    /// An item waiting for the user to confirm moving it to the Trash, as a path from the root.
    var trashCandidate: [FileNode]?
    /// The last Trash failure, shown in an alert.
    var trashError: String?

    private var sessionTask: Task<Void, Never>?
    private var accessedURL: URL?
    private var links = LinkRegistry()

    var current: FileNode? { stack.last }
    var isScanning: Bool { if case .scanning = phase { true } else { false } }
    var unreadableCount: Int { Int(root?.unreadableCount ?? 0) }
    var cloudOnlyCount: Int { Int(root?.cloudOnlyCount ?? 0) }

    /// Saved results are rewritten at most this often while live changes keep arriving.
    private static let saveInterval: Duration = .seconds(60)

    // MARK: Scanning

    /// Shows `url`: instantly from saved results if it was scanned before, otherwise after a scan.
    /// Either way the results then follow changes on disk for as long as the folder stays open.
    func scan(_ url: URL) {
        cancelScan()
        releaseAccess()
        // Folders picked in the open panel are security-scoped in the sandbox.
        if url.startAccessingSecurityScopedResource() { accessedURL = url }
        rootURL = url
        root = nil
        stack = []
        startSession(useCache: true)
    }

    /// Scans the folder again from scratch, ignoring saved results.
    func rescan() {
        guard rootURL != nil else { return }
        cancelScan()
        startSession(useCache: false)
    }

    /// Shows the built-in sample tree instead of a real folder (see `DemoData`).
    func showDemo() {
        close()
        links = LinkRegistry()
        scanDuration = nil
        let tree = DemoData.makeTree()
        show(tree, keepingNavigation: false)
        let total: Int64 = 494_000_000_000
        volume = VolumeInfo(name: "Macintosh HD", total: total, available: total - tree.size - 38_000_000_000,
                            isScanRootTheVolume: false)
    }

    private func startSession(useCache: Bool) {
        guard let url = rootURL else { return }
        highlightedPath = nil
        isRefreshing = false
        volume = Self.volumeInfo(for: url)
        if !useCache || root == nil { phase = .scanning(ScanProgress()) }

        sessionTask = Task {
            let logID = FolderWatcher.logID(for: url)
            var watcher: FolderWatcher?
            defer { watcher?.stop() }
            /// The event log position the tree on screen is known to include.
            var appliedEventID: UInt64?

            if useCache, let saved = await ScanCache.load(for: url), !Task.isCancelled {
                links = LinkRegistry(restoringFrom: saved.root)
                scanDuration = nil
                show(saved.root, keepingNavigation: false)
                isRefreshing = true
                // Replay what changed since the results were saved, if the event log still covers it.
                if let resume = saved.resume, resume.logID == logID {
                    let resumed = FolderWatcher(url, since: resume.eventID)
                    if resumed.isWatching {
                        watcher = resumed
                        appliedEventID = resume.eventID
                    }
                }
            }
            guard !Task.isCancelled else { return }

            if watcher == nil {
                // No usable saved results: scan everything, collecting changes made meanwhile.
                let started = FolderWatcher(url)
                watcher = started
                let scanLinks = LinkRegistry()
                let progress = ScanProgress(links: scanLinks)
                if isScanning { phase = .scanning(progress) }
                let clock = ContinuousClock()
                let start = clock.now
                let tree = await DiskScanner.scan(url, progress: progress)
                guard !Task.isCancelled else { return }
                links = scanLinks
                scanDuration = clock.now - start
                show(tree, keepingNavigation: !isScanning)
                appliedEventID = started.startEventID
                await save(url, eventID: appliedEventID, logID: logID)
            }
            guard let watcher, !Task.isCancelled else { return }
            if watcher.takeChanges(peekingOnly: true).isCaughtUp { isRefreshing = false }

            var lastSave = ContinuousClock.now
            var hasUnsavedChanges = false
            for await _ in watcher.signals {
                let batch = watcher.takeChanges()
                if !batch.changes.isEmpty, let previous = root {
                    let tree = await DiskScanner.update(previous, at: url, changes: batch.changes,
                                                        progress: ScanProgress(links: links))
                    guard !Task.isCancelled else { return }
                    // The tree may have been edited (Trash) while the update ran; if so, redo it later.
                    if root === previous {
                        show(tree, keepingNavigation: true)
                        appliedEventID = batch.eventID ?? appliedEventID
                        hasUnsavedChanges = true
                    } else {
                        watcher.putBack(batch)
                    }
                }
                let justCaughtUp = isRefreshing && batch.isCaughtUp
                if justCaughtUp { isRefreshing = false }
                if hasUnsavedChanges, justCaughtUp || ContinuousClock.now - lastSave > Self.saveInterval {
                    await save(url, eventID: appliedEventID, logID: logID)
                    lastSave = .now
                    hasUnsavedChanges = false
                }
            }
        }
    }

    private func save(_ url: URL, eventID: UInt64?, logID: String?) async {
        guard let root else { return }
        var resume: ResumePoint?
        if let eventID, let logID { resume = ResumePoint(eventID: eventID, logID: logID) }
        await ScanCache.save(root, for: url, resume: resume)
    }

    /// Puts `tree` on screen. With `keepingNavigation`, the chart stays on the folder it was
    /// showing (found again by name) instead of returning to the top.
    private func show(_ tree: FileNode, keepingNavigation: Bool) {
        var newStack = [tree]
        let oldHighlight = highlightedPath?.map(\.name)
        if keepingNavigation {
            for old in stack.dropFirst() {
                guard let match = newStack[newStack.count - 1].children.first(where: {
                    $0.name == old.name && $0.canOpen
                }) else { break }
                newStack.append(match)
            }
        }
        let isSameFolder = keepingNavigation && newStack.count == stack.count
        if !isSameFolder { navigationID += 1 }
        root = tree
        stack = newStack
        // The highlighted item has a new node now; find it again by name.
        highlightedPath = isSameFolder ? oldHighlight.flatMap(path(named:)) : nil
        if let rootURL { volume = Self.volumeInfo(for: rootURL) }
        phase = .finished
    }

    /// The item with these names (leading from the centre folder down), as drawn or listed now.
    private func path(named names: [String]) -> [FileNode]? {
        if names.count == 1 { return items.first { $0.name == names[0] }.map { [$0] } }
        return layout?.segments.first { $0.node != nil && $0.path.map(\.name) == names }?.path
    }

    func cancelScan() {
        sessionTask?.cancel()
        sessionTask = nil
        isRefreshing = false
        if isScanning { phase = root == nil ? .idle : .finished }
    }

    func close() {
        cancelScan()
        releaseAccess()
        rootURL = nil
        root = nil
        stack = []
        volume = nil
        highlightedPath = nil
        phase = .idle
    }

    private func releaseAccess() {
        accessedURL?.stopAccessingSecurityScopedResource()
        accessedURL = nil
    }

    // MARK: Navigation

    /// Moves the chart centre to the folder at `relativePath` (relative to the current centre).
    func open(_ relativePath: [FileNode]) {
        guard let last = relativePath.last, last.canOpen else { return }
        highlightedPath = nil
        navigationID += 1
        stack += relativePath
    }

    func goUp() {
        guard stack.count > 1 else { return }
        highlightedPath = nil
        navigationID += 1
        stack.removeLast()
    }

    func goTo(depth: Int) {
        guard depth >= 0, depth < stack.count else { return }
        highlightedPath = nil
        navigationID += 1
        stack.removeSubrange((depth + 1)...)
    }

    /// File URL of an item given by a path relative to the current centre.
    func url(for relativePath: [FileNode]) -> URL? {
        url(forPathFromRoot: Array(stack.dropFirst()) + relativePath)
    }

    private func url(forPathFromRoot path: [FileNode]) -> URL? {
        guard var url = rootURL else { return nil }
        for node in path {
            url.append(path: node.name, directoryHint: node.isDirectory ? .isDirectory : .notDirectory)
        }
        return url
    }

    // MARK: Trash

    /// Asks for confirmation before moving the item at `relativePath` (relative to the centre) to the Trash.
    func requestTrash(_ relativePath: [FileNode]) {
        guard !relativePath.isEmpty else { return }
        trashCandidate = Array(stack.dropFirst()) + relativePath
    }

    func confirmTrash() {
        guard let path = trashCandidate, let url = url(forPathFromRoot: path) else { return }
        trashCandidate = nil
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        } catch {
            trashError = error.localizedDescription
            return
        }
        removeFromTree(path)
    }

    /// Takes a trashed item out of the tree and keeps the chart centred on the same folder.
    private func removeFromTree(_ path: [FileNode]) {
        guard let root else { return }
        let newRoot = root.removing(path[...])
        if newRoot !== root, let removed = path.last { links.releaseAll(in: removed) }
        // The folders on the navigation stack were rebuilt; find their replacements by name.
        var newStack = [newRoot]
        for old in stack.dropFirst() {
            guard let replacement = newStack.last?.children.first(where: { $0.name == old.name && $0.isDirectory })
            else { break }
            newStack.append(replacement)
        }
        highlightedPath = nil
        if newStack.count != stack.count { navigationID += 1 }
        self.root = newRoot
        stack = newStack
    }

    // MARK: Volume

    private static func volumeInfo(for url: URL) -> VolumeInfo? {
        let keys: Set<URLResourceKey> = [
            .volumeLocalizedNameKey, .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey, .isVolumeKey,
        ]
        guard let values = try? url.resourceValues(forKeys: keys),
              let total = values.volumeTotalCapacity else { return nil }
        // Actual free space, as Finder's "Get Info" and `df` report it. (The "important usage"
        // figure also counts purgeable data as free, which would make "used" smaller than the
        // space the scan finds.)
        let available = values.volumeAvailableCapacity.map(Int64.init)
            ?? values.volumeAvailableCapacityForImportantUsage ?? 0
        return VolumeInfo(
            name: values.volumeLocalizedName ?? "Volume",
            total: Int64(total),
            available: available,
            isScanRootTheVolume: values.isVolume ?? false)
    }
}
