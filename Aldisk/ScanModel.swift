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
    private(set) var unreadableCount = 0
    private(set) var volume: VolumeInfo?
    private(set) var scanDuration: Duration = .zero

    /// Navigation path from the root to the node at the centre of the chart.
    private(set) var stack: [FileNode] = [] {
        didSet { layout = stack.last.map(SunburstLayout.init(center:)) }
    }
    private(set) var layout: SunburstLayout?

    /// The item the pointer is over, in the chart or the list.
    var highlightedPath: [FileNode]?

    private var scanTask: Task<Void, Never>?
    private var accessedURL: URL?

    var current: FileNode? { stack.last }
    var isScanning: Bool { if case .scanning = phase { true } else { false } }

    // MARK: Scanning

    func scan(_ url: URL) {
        cancelScan()
        releaseAccess()
        // Folders picked in the open panel are security-scoped in the sandbox.
        if url.startAccessingSecurityScopedResource() { accessedURL = url }
        rootURL = url
        startScan()
    }

    func rescan() {
        guard rootURL != nil else { return }
        cancelScan()
        startScan()
    }

    private func startScan() {
        guard let url = rootURL else { return }
        let progress = ScanProgress()
        phase = .scanning(progress)
        highlightedPath = nil
        volume = Self.volumeInfo(for: url)

        let clock = ContinuousClock()
        let start = clock.now
        scanTask = Task {
            let tree = await DiskScanner.scan(url, progress: progress)
            guard !Task.isCancelled else { return }
            root = tree
            stack = [tree]
            unreadableCount = progress.unreadableCount
            scanDuration = clock.now - start
            phase = .finished
        }
    }

    func cancelScan() {
        scanTask?.cancel()
        scanTask = nil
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
        stack += relativePath
    }

    func goUp() {
        guard stack.count > 1 else { return }
        highlightedPath = nil
        stack.removeLast()
    }

    func goTo(depth: Int) {
        guard depth >= 0, depth < stack.count else { return }
        highlightedPath = nil
        stack.removeSubrange((depth + 1)...)
    }

    /// File URL of an item given by a path relative to the current centre.
    func url(for relativePath: [FileNode]) -> URL? {
        guard var url = rootURL else { return nil }
        for node in stack.dropFirst() + relativePath {
            url.append(path: node.name, directoryHint: node.isDirectory ? .isDirectory : .notDirectory)
        }
        return url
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
