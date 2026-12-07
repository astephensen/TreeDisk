import Foundation
import Synchronization

/// Remembers which hard-linked files have had their size counted, so a file with several
/// links counts once. Kept for as long as a tree is, so later updates stay consistent with it.
nonisolated final class LinkRegistry: Sendable {
    private struct State {
        /// Files whose size is counted by one of their links.
        var counted: Set<FileID> = []
        /// Files with at least one link in the tree shown as zero because another link is counted.
        var shadowed: Set<FileID> = []
        /// Shadowed files whose counted link has left the tree.
        var orphaned: Set<FileID> = []
    }
    private let state: Mutex<State>

    init() {
        state = Mutex(State())
    }

    /// Rebuilds the registry for a tree loaded from the cache.
    init(restoringFrom root: FileNode) {
        var restored = State()
        func visit(_ node: FileNode) {
            if node.kind == .file, let id = node.fileID {
                if node.size > 0 { restored.counted.insert(id) } else { restored.shadowed.insert(id) }
            }
            for child in node.children { visit(child) }
        }
        visit(root)
        state = Mutex(restored)
    }

    /// Returns `true` if no other link to this file is currently counted.
    func claim(_ id: FileID) -> Bool {
        state.withLock {
            if $0.counted.insert(id).inserted { return true }
            $0.shadowed.insert(id)
            return false
        }
    }

    /// Files whose counted link went away while other links remain in the tree at zero size.
    /// Those links' folders need reading again so one of them takes over the size.
    func takeOrphans() -> Set<FileID> {
        state.withLock {
            let orphans = $0.orphaned.subtracting($0.counted)
            $0.orphaned = []
            $0.shadowed.subtract(orphans)
            return orphans
        }
    }

    /// Forgets the claims held by `node` and everything below it, because it is leaving the tree.
    func releaseAll(in node: FileNode) {
        release(node)
        for child in node.children { releaseAll(in: child) }
    }

    func release(_ node: FileNode) {
        guard node.kind == .file, node.size > 0, let id = node.fileID else { return }
        state.withLock {
            $0.counted.remove(id)
            if $0.shadowed.contains(id) { $0.orphaned.insert(id) }
        }
    }
}

/// Thread-safe scan statistics, written by the scanner and polled by the UI.
nonisolated final class ScanProgress: Sendable {
    let links: LinkRegistry
    private let files = Atomic<Int>(0)
    private let directories = Atomic<Int>(0)
    private let bytes = Atomic<Int64>(0)
    private let current = Mutex<String>("")
    private let seenDirectories = Mutex<Set<FileID>>([])

    init(links: LinkRegistry = LinkRegistry()) {
        self.links = links
    }

    var fileCount: Int { files.load(ordering: .relaxed) }
    var directoryCount: Int { directories.load(ordering: .relaxed) }
    var byteCount: Int64 { bytes.load(ordering: .relaxed) }
    var currentPath: String { current.withLock { $0 } }

    func didVisitDirectory(_ path: String) {
        directories.add(1, ordering: .relaxed)
        current.withLock { $0 = path }
    }
    func didFindFiles(count: Int, size: Int64) {
        files.add(count, ordering: .relaxed)
        bytes.add(size, ordering: .relaxed)
    }

    /// Returns `true` the first time a directory is seen in this scan, so a folder reachable
    /// through several paths (firmlink, directory hard link) is scanned once.
    func claimDirectory(_ id: FileID) -> Bool {
        seenDirectories.withLock { $0.insert(id).inserted }
    }
}

/// Walks a folder tree and measures allocated sizes.
///
/// Directories are read with `getattrlistbulk(2)`, which returns the name, type, size, link
/// count and flags of many entries in one system call, instead of one or more calls per file.
/// It works on every file system macOS mounts (APFS and HFS+ answer it natively; for others
/// the kernel fills in what it can, and anything missing is fetched with `fstatat`).
nonisolated enum DiskScanner {
    /// Special entries at the top of an APFS/HFS volume that mirror the whole volume
    /// (`/.nofollow`, `/.resolve`) or expose files by ID (`/.vol`). Entering them
    /// would count the disk twice.
    private static let volumeRootAliases: Set<String> = [".nofollow", ".resolve", ".vol"]

    /// Directories shallower than this are scanned in parallel.
    private static let parallelDepth = 4

    /// `SF_DATALESS`: the item's contents live only in the cloud. Listing such a directory
    /// makes the file provider download its contents, which is slow and pointless here:
    /// nothing inside it uses local disk space.
    private static let datalessFlag: UInt32 = 0x4000_0000

    private static let bulkBufferSize = 128 * 1024

    /// Object types as reported by `ATTR_CMN_OBJTYPE` (`enum vtype`).
    private static let vnodeRegular: UInt32 = 1
    private static let vnodeDirectory: UInt32 = 2
    private static let vnodeSymlink: UInt32 = 5

    /// Scans `root` recursively off the main actor.
    ///
    /// Symbolic links are never followed, and other mounted volumes (e.g. `/Volumes/*`,
    /// `/System/Volumes/Data`, `/dev`) are not entered, so nothing is counted twice.
    /// Cloud-only folders are not entered either (see `datalessFlag`).
    @concurrent
    static func scan(_ root: URL, progress: ScanProgress) async -> FileNode {
        await scanDirectory(path(of: root), name: displayName(for: root), fileID: nil, depth: 0,
                            isVolumeRoot: isVolume(root), progress: progress)
    }

    /// Brings the tree `previous` (an earlier result for `root`) up to date by re-reading only
    /// the folders in `changes`. Subtrees without changes are reused as they are.
    ///
    /// `progress` must carry the same `LinkRegistry` that was used to build `previous`.
    @concurrent
    static func update(_ previous: FileNode, at root: URL, changes: ChangeTree,
                       progress: ScanProgress) async -> FileNode {
        // Give up the hard-link claims of everything about to be re-read first, so a link that
        // moved from one changed folder to another is still counted exactly once.
        let links = progress.links
        let path = path(of: root), isVolumeRoot = isVolume(root)
        releaseClaims(of: previous, changes: changes, links: links)
        var tree = await update(previous, path: path, changes: changes, depth: 0,
                                isVolumeRoot: isVolumeRoot, progress: progress)

        // If the counted link of a hard-linked file went away, re-read the folders holding its
        // other links (wherever they are) so one of them is counted instead.
        let orphans = links.takeOrphans()
        if !orphans.isEmpty, !Task.isCancelled {
            var more = ChangeTree()
            var components: [Substring] = []
            markFolders(holding: orphans, in: tree, at: &components, in: &more)
            if !more.isEmpty {
                releaseClaims(of: tree, changes: more, links: links)
                tree = await update(tree, path: path, changes: more, depth: 0,
                                    isVolumeRoot: isVolumeRoot, progress: ScanProgress(links: links))
            }
        }
        return tree
    }

    private static func markFolders(holding ids: Set<FileID>, in node: FileNode,
                                    at components: inout [Substring], in changes: inout ChangeTree) {
        var isMarked = false
        for child in node.children {
            if child.kind == .directory {
                components.append(Substring(child.name))
                markFolders(holding: ids, in: child, at: &components, in: &changes)
                components.removeLast()
            } else if !isMarked, child.kind == .file, let id = child.fileID, ids.contains(id) {
                changes.mark(components[...], deep: false)
                isMarked = true
            }
        }
    }

    static func displayName(for url: URL) -> String {
        if let name = try? url.resourceValues(forKeys: [.localizedNameKey]).localizedName, !name.isEmpty {
            return name
        }
        return url.path(percentEncoded: false) == "/" ? "/" : url.lastPathComponent
    }

    private static func path(of url: URL) -> String {
        var path = url.path(percentEncoded: false)
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    private static func isVolume(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isVolumeKey]).isVolume) ?? false
    }

    // MARK: Walking the tree

    /// Work left to do for one subdirectory after its parent has been read.
    private enum Job: Sendable {
        case scan(name: String, id: FileID)
        case update(FileNode, ChangeTree)
    }

    private static func scanDirectory(_ path: String, name: String, fileID: FileID?, depth: Int,
                                      isVolumeRoot: Bool = false, progress: ScanProgress) async -> FileNode {
        guard !Task.isCancelled else { return FileNode(directoryNamed: name, fileID: fileID, children: []) }

        switch list(path, isRoot: depth == 0, isVolumeRoot: isVolumeRoot, progress: progress) {
        case .unreadable:
            return FileNode(name: name, kind: .unreadableDirectory, size: 0, fileCount: 0, fileID: fileID)
        case .alreadyScanned:
            return FileNode(directoryNamed: name, fileID: fileID, children: [])
        case .contents(let nodes, let files, let subdirectories):
            let children = await run(subdirectories.map { .scan(name: $0.name, id: $0.id) }, in: path,
                                     depth: depth, progress: progress)
            return FileNode(directoryNamed: name, fileID: fileID, children: nodes + children, files: files)
        }
    }

    private static func update(_ old: FileNode, path: String, changes: ChangeTree, depth: Int,
                               isVolumeRoot: Bool = false, progress: ScanProgress) async -> FileNode {
        guard !Task.isCancelled else { return old }
        if changes.isDeep {
            return await scanDirectory(path, name: old.name, fileID: old.fileID, depth: depth,
                                       isVolumeRoot: isVolumeRoot, progress: progress)
        }

        let oldDirectories = directories(in: old)
        var children: [FileNode] = []
        var files = old.files
        var jobs: [Job] = []

        if needsListing(changes, oldDirectories) {
            switch list(path, isRoot: depth == 0, isVolumeRoot: isVolumeRoot, progress: progress) {
            case .unreadable:
                progress.links.releaseAll(in: old)
                return FileNode(name: old.name, kind: .unreadableDirectory, size: 0, fileCount: 0, fileID: old.fileID)
            case .alreadyScanned:
                progress.links.releaseAll(in: old)
                return FileNode(directoryNamed: old.name, fileID: old.fileID, children: [])
            case .contents(let nodes, let listedFiles, let subdirectories):
                children = nodes
                files = listedFiles
                var kept: Set<String> = []
                for (name, id) in subdirectories {
                    // Same name but a different folder (replaced, or moved over) is scanned afresh.
                    if let existing = oldDirectories[name], existing.fileID == id {
                        kept.insert(name)
                        if let below = changes.children[name] {
                            jobs.append(.update(existing, below))
                        } else {
                            children.append(existing)
                        }
                    } else {
                        jobs.append(.scan(name: name, id: id))
                    }
                }
                for (name, gone) in oldDirectories where !kept.contains(name) {
                    progress.links.releaseAll(in: gone)
                }
            }
        } else {
            for child in old.children {
                if child.kind == .directory, let below = changes.children[child.name] {
                    jobs.append(.update(child, below))
                } else {
                    children.append(child)
                }
            }
        }

        children += await run(jobs, in: path, depth: depth, progress: progress)
        return FileNode(directoryNamed: old.name, fileID: old.fileID, children: children, files: files)
    }

    private static func run(_ jobs: [Job], in path: String, depth: Int, progress: ScanProgress) async -> [FileNode] {
        let prefix = path == "/" ? "/" : path + "/"
        @Sendable func run(_ job: Job) async -> FileNode {
            switch job {
            case .scan(let name, let id):
                await scanDirectory(prefix + name, name: name, fileID: id, depth: depth + 1, progress: progress)
            case .update(let old, let changes):
                await update(old, path: prefix + old.name, changes: changes, depth: depth + 1, progress: progress)
            }
        }

        var results: [FileNode] = []
        results.reserveCapacity(jobs.count)
        if depth < parallelDepth && jobs.count > 1 {
            await withTaskGroup(of: FileNode.self) { group in
                for job in jobs { group.addTask { await run(job) } }
                for await node in group { results.append(node) }
            }
        } else {
            for job in jobs { results.append(await run(job)) }
        }
        return results
    }

    private static func directories(in node: FileNode) -> [String: FileNode] {
        var result: [String: FileNode] = [:]
        for child in node.children where child.kind == .directory { result[child.name] = child }
        return result
    }

    /// Whether a folder has to be read again: something directly in it changed, or a change was
    /// reported below a subfolder the tree doesn't know (so the tree is out of date here).
    private static func needsListing(_ changes: ChangeTree, _ oldDirectories: [String: FileNode]) -> Bool {
        changes.isChanged || changes.children.keys.contains { oldDirectories[$0] == nil }
    }

    private static func releaseClaims(of old: FileNode, changes: ChangeTree, links: LinkRegistry) {
        if changes.isDeep { return links.releaseAll(in: old) }
        let oldDirectories = directories(in: old)
        if needsListing(changes, oldDirectories) {
            for child in old.children { links.release(child) }
        }
        for (name, below) in changes.children {
            if let directory = oldDirectories[name] { releaseClaims(of: directory, changes: below, links: links) }
        }
    }

    // MARK: Reading one directory

    private enum Listing {
        /// Nodes for the entries that need one and no further scanning, the ordinary files, and
        /// the subdirectories still to scan.
        case contents(nodes: [FileNode], files: PackedFiles, subdirectories: [(name: String, id: FileID)])
        case unreadable
        /// A folder already scanned through another path (firmlink, directory hard link);
        /// left out so its contents are never counted twice.
        case alreadyScanned
    }

    private static func list(_ path: String, isRoot: Bool, isVolumeRoot: Bool, progress: ScanProgress) -> Listing {
        // Entries are known not to be symlinks, so only the root (picked by the user) may be one.
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | (isRoot ? 0 : O_NOFOLLOW))
        guard fd >= 0 else { return .unreadable }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0 else { return .unreadable }
        guard progress.claimDirectory(FileID(device: info.st_dev, inode: UInt64(info.st_ino))) else {
            return .alreadyScanned
        }
        progress.didVisitDirectory(path)

        var nodes: [FileNode] = []
        var files: [(name: String, size: Int64)] = []
        var subdirectories: [(name: String, id: FileID)] = []
        var totalSize: Int64 = 0

        func add(name: String, type: UInt32, flags: UInt32, isMountPoint: Bool,
                 linkCount: UInt32, fileID: UInt64, allocatedSize: Int64) {
            if isVolumeRoot && volumeRootAliases.contains(name) { return }
            let id = FileID(device: info.st_dev, inode: fileID)
            if type == vnodeDirectory {
                // A directory that is a mount point belongs to a different volume.
                if isMountPoint { return }
                if flags & datalessFlag != 0 {
                    nodes.append(FileNode(name: name, kind: .cloudOnlyDirectory, size: 0, fileCount: 0, fileID: id))
                } else {
                    subdirectories.append((name, id))
                }
            } else {
                let isHardLinked = linkCount > 1 && type != vnodeSymlink
                var size = allocatedSize
                if isHardLinked && !progress.links.claim(id) {
                    size = 0 // another link to this file is already counted
                }
                totalSize += size
                if isHardLinked {
                    // Kept as a node so its file ID stays known (see `LinkRegistry`).
                    nodes.append(FileNode(name: name, kind: .file, size: size, fileCount: 1, fileID: id))
                } else {
                    files.append((name, size))
                }
            }
        }

        let ok = listBulk(fd, add: add) || listWithReaddir(fd, add: add)
        guard ok else { return .unreadable }
        progress.didFindFiles(count: nodes.count + files.count, size: totalSize)
        return .contents(nodes: nodes, files: PackedFiles(files), subdirectories: subdirectories)
    }

    private typealias AddEntry = (_ name: String, _ type: UInt32, _ flags: UInt32, _ isMountPoint: Bool,
                                  _ linkCount: UInt32, _ fileID: UInt64, _ allocatedSize: Int64) -> Void

    /// Reads the directory with `getattrlistbulk`. Returns `false` if the very first call fails,
    /// so the caller can fall back to `readdir`.
    private static func listBulk(_ fd: Int32, add: AddEntry) -> Bool {
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_ERROR)
            | attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_FLAGS) | attrgroup_t(ATTR_CMN_FILEID)
        request.dirattr = attrgroup_t(ATTR_DIR_MOUNTSTATUS)
        request.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT) | attrgroup_t(ATTR_FILE_ALLOCSIZE)

        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bulkBufferSize, alignment: 8)
        defer { buffer.deallocate() }

        var isFirstCall = true
        while true {
            let count = getattrlistbulk(fd, &request, buffer, bulkBufferSize, 0)
            if count < 0 {
                if errno == EINTR { continue }
                return !isFirstCall
            }
            if count == 0 { return true }
            isFirstCall = false

            // Each entry is a 4-byte length followed by the returned attributes, packed in the
            // order documented in getattrlist(2).
            var entry = UnsafeRawPointer(buffer)
            for _ in 0..<count {
                let length = Int(entry.loadUnaligned(as: UInt32.self))
                defer { entry += length }
                var field = entry + MemoryLayout<UInt32>.size

                let returned = field.loadUnaligned(as: attribute_set_t.self)
                field += MemoryLayout<attribute_set_t>.size
                func has(_ group: attrgroup_t, _ bit: Int32) -> Bool { group & attrgroup_t(bit) != 0 }
                func next<T>(_ type: T.Type) -> T {
                    defer { field += MemoryLayout<T>.size }
                    return field.loadUnaligned(as: type)
                }

                let error = has(returned.commonattr, ATTR_CMN_ERROR) ? next(UInt32.self) : 0
                guard has(returned.commonattr, ATTR_CMN_NAME) else { continue }
                let nameReference = field.loadUnaligned(as: attrreference_t.self)
                let name = String(cString: (field + Int(nameReference.attr_dataoffset))
                    .assumingMemoryBound(to: CChar.self))
                field += MemoryLayout<attrreference_t>.size

                var type = has(returned.commonattr, ATTR_CMN_OBJTYPE) ? next(UInt32.self) : nil
                var flags = has(returned.commonattr, ATTR_CMN_FLAGS) ? next(UInt32.self) : nil
                var fileID = has(returned.commonattr, ATTR_CMN_FILEID) ? next(UInt64.self) : nil
                var isMountPoint = false
                var linkCount: UInt32?
                var allocatedSize: Int64?
                if type == vnodeDirectory {
                    if has(returned.dirattr, ATTR_DIR_MOUNTSTATUS) {
                        isMountPoint = next(UInt32.self) & UInt32(DIR_MNTSTATUS_MNTPOINT) != 0
                    }
                } else {
                    if has(returned.fileattr, ATTR_FILE_LINKCOUNT) { linkCount = next(UInt32.self) }
                    if has(returned.fileattr, ATTR_FILE_ALLOCSIZE) { allocatedSize = next(Int64.self) }
                }

                // The file system couldn't supply everything in bulk; ask for this entry directly.
                let isDirectory = type == vnodeDirectory
                if error != 0 || type == nil || flags == nil
                    || (!isDirectory && (fileID == nil || linkCount == nil || allocatedSize == nil)) {
                    var info = stat()
                    // The entry vanished or can't be stat'ed; skip it.
                    guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                    type = type ?? vnodeType(ofMode: info.st_mode)
                    flags = flags ?? info.st_flags
                    fileID = fileID ?? UInt64(info.st_ino)
                    linkCount = linkCount ?? UInt32(info.st_nlink)
                    allocatedSize = allocatedSize ?? Int64(info.st_blocks) * 512
                }
                add(name, type ?? vnodeRegular, flags ?? 0, isMountPoint,
                    linkCount ?? 1, fileID ?? 0, allocatedSize ?? 0)
            }
        }
    }

    /// The portable way: `readdir` plus one `fstatat` per entry.
    private static func listWithReaddir(_ fd: Int32, add: AddEntry) -> Bool {
        var directoryInfo = stat()
        guard fstat(fd, &directoryInfo) == 0 else { return false }
        // `closedir` closes its descriptor, so give it a duplicate.
        let copy = dup(fd)
        guard copy >= 0, let directory = fdopendir(copy) else {
            if copy >= 0 { close(copy) }
            return false
        }
        defer { closedir(directory) }
        rewinddir(directory)

        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            if name == "." || name == ".." { continue }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            add(name, vnodeType(ofMode: info.st_mode), info.st_flags, info.st_dev != directoryInfo.st_dev,
                UInt32(info.st_nlink), UInt64(info.st_ino), Int64(info.st_blocks) * 512)
        }
        return true
    }

    private static func vnodeType(ofMode mode: mode_t) -> UInt32 {
        switch mode & S_IFMT {
        case S_IFDIR: vnodeDirectory
        case S_IFLNK: vnodeSymlink
        default: vnodeRegular
        }
    }
}
