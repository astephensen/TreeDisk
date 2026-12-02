import Foundation
import Synchronization

/// Thread-safe scan statistics, written by the scanner and polled by the UI.
nonisolated final class ScanProgress: Sendable {
    private let files = Atomic<Int>(0)
    private let directories = Atomic<Int>(0)
    private let bytes = Atomic<Int64>(0)
    private let unreadable = Atomic<Int>(0)
    private let current = Mutex<String>("")
    private let seenInodes = Mutex<Set<InodeID>>([])

    struct InodeID: Hashable { let device: Int32; let inode: UInt64 }

    var fileCount: Int { files.load(ordering: .relaxed) }
    var directoryCount: Int { directories.load(ordering: .relaxed) }
    var byteCount: Int64 { bytes.load(ordering: .relaxed) }
    var unreadableCount: Int { unreadable.load(ordering: .relaxed) }
    var currentPath: String { current.withLock { $0 } }

    func didVisitDirectory(_ path: String) {
        directories.add(1, ordering: .relaxed)
        current.withLock { $0 = path }
    }
    func didFindFile(size: Int64) {
        files.add(1, ordering: .relaxed)
        bytes.add(size, ordering: .relaxed)
    }
    func didFailToRead() { unreadable.add(1, ordering: .relaxed) }

    /// Returns `true` the first time a given inode is seen. Used so hard-linked files
    /// count once, and so a folder reachable through several paths is scanned once.
    func claimInode(_ id: InodeID) -> Bool {
        seenInodes.withLock { $0.insert(id).inserted }
    }
}

nonisolated enum DiskScanner {
    private static let keys: [URLResourceKey] = [
        .isDirectoryKey, .isSymbolicLinkKey, .isVolumeKey, .linkCountKey,
        .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey,
    ]
    private static let keySet = Set(keys)

    /// Special entries at the top of an APFS/HFS volume that mirror the whole volume
    /// (`/.nofollow`, `/.resolve`) or expose files by ID (`/.vol`). Entering them
    /// would count the disk twice.
    private static let volumeRootAliases: Set<String> = [".nofollow", ".resolve", ".vol"]

    /// Directories shallower than this are scanned in parallel.
    private static let parallelDepth = 3

    /// Scans `root` recursively off the main actor.
    ///
    /// Symbolic links are never followed, and other mounted volumes (e.g. `/Volumes/*`,
    /// `/System/Volumes/Data`, `/dev`) are not entered, so nothing is counted twice.
    @concurrent
    static func scan(_ root: URL, progress: ScanProgress) async -> FileNode {
        let isVolumeRoot = (try? root.resourceValues(forKeys: [.isVolumeKey]).isVolume) ?? false
        return await scanDirectory(root, name: displayName(for: root), depth: 0,
                                   isVolumeRoot: isVolumeRoot, progress: progress)
    }

    static func displayName(for url: URL) -> String {
        if let name = try? url.resourceValues(forKeys: [.localizedNameKey]).localizedName, !name.isEmpty {
            return name
        }
        return url.path(percentEncoded: false) == "/" ? "/" : url.lastPathComponent
    }

    private static func scanDirectory(_ url: URL, name: String, depth: Int, isVolumeRoot: Bool = false,
                                      progress: ScanProgress) async -> FileNode {
        guard !Task.isCancelled else { return FileNode(directoryNamed: name, children: []) }
        // A folder already scanned through another path (firmlink, alias, directory hard link)
        // is left out so its contents are never counted twice.
        if let id = inodeID(of: url), !progress.claimInode(id) {
            return FileNode(directoryNamed: name, children: [])
        }
        progress.didVisitDirectory(url.path(percentEncoded: false))

        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: keys, options: [])
        } catch {
            progress.didFailToRead()
            return FileNode(name: name, kind: .unreadableDirectory, size: 0, fileCount: 0)
        }

        var children: [FileNode] = []
        var subdirectories: [(URL, String)] = []
        children.reserveCapacity(entries.count)

        for entry in entries {
            let entryName = entry.lastPathComponent
            if isVolumeRoot && volumeRootAliases.contains(entryName) { continue }
            guard let values = try? entry.resourceValues(forKeys: keySet) else {
                // The entry vanished or can't be stat'ed; skip it.
                continue
            }
            let isSymlink = values.isSymbolicLink ?? false
            if values.isDirectory == true && !isSymlink {
                // A directory that is itself a volume root is a different mount point.
                if values.isVolume == true { continue }
                subdirectories.append((entry, entryName))
            } else {
                var size = Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0)
                if !isSymlink, (values.linkCount ?? 1) > 1, let id = inodeID(of: entry),
                   !progress.claimInode(id) {
                    size = 0 // another link to this inode was already counted
                }
                progress.didFindFile(size: size)
                children.append(FileNode(name: entryName, kind: .file, size: size, fileCount: 1))
            }
        }

        if depth < parallelDepth && subdirectories.count > 1 {
            await withTaskGroup(of: FileNode.self) { group in
                for (subURL, subName) in subdirectories {
                    group.addTask {
                        await scanDirectory(subURL, name: subName, depth: depth + 1, progress: progress)
                    }
                }
                for await child in group { children.append(child) }
            }
        } else {
            for (subURL, subName) in subdirectories {
                children.append(await scanDirectory(subURL, name: subName, depth: depth + 1, progress: progress))
            }
        }

        return FileNode(directoryNamed: name, children: children)
    }

    private static func inodeID(of url: URL) -> ScanProgress.InodeID? {
        var info = stat()
        guard lstat(url.path(percentEncoded: false), &info) == 0 else { return nil }
        return .init(device: info.st_dev, inode: UInt64(info.st_ino))
    }
}
