import Foundation

/// Identifies a file or folder on disk independently of its name.
nonisolated struct FileID: Hashable, Sendable {
    let device: Int32
    let inode: UInt64
}

/// The ordinary files directly inside a folder, stored as one block of bytes.
///
/// A drive holds millions of files, and almost all of them are too small to ever be drawn or
/// looked at. Keeping a `FileNode` for each would cost several times more memory than this, so
/// a folder keeps them packed and makes nodes only for the ones that are asked for
/// (see `FileNode.items(atLeast:)`).
nonisolated struct PackedFiles: Sendable {
    static let empty = PackedFiles(bytes: [], count: 0, size: 0)

    /// Per file, largest first: the size and the name's length as variable-length integers,
    /// then the name in UTF-8.
    let bytes: ContiguousArray<UInt8>
    let count: Int
    /// Total size of all the files.
    let size: Int64

    private init(bytes: ContiguousArray<UInt8>, count: Int, size: Int64) {
        self.bytes = bytes
        self.count = count
        self.size = size
    }

    init(_ files: [(name: String, size: Int64)]) {
        guard !files.isEmpty else { self = .empty; return }
        let sorted = files.sorted { FileNode.isOrdered($0.size, $0.name, before: $1.size, $1.name) }
        var length = 0
        for file in sorted {
            let nameLength = file.name.utf8.count
            length += Self.encodedLength(UInt64(max(0, file.size))) + Self.encodedLength(UInt64(nameLength)) + nameLength
        }
        var bytes = ContiguousArray<UInt8>()
        bytes.reserveCapacity(length)
        var total: Int64 = 0
        for file in sorted {
            let size = max(0, file.size)
            total += size
            Self.append(UInt64(size), to: &bytes)
            Self.append(UInt64(file.name.utf8.count), to: &bytes)
            bytes.append(contentsOf: file.name.utf8)
        }
        self.init(bytes: bytes, count: sorted.count, size: total)
    }

    /// Takes over a block written earlier (by the cache), or returns `nil` if it isn't well formed.
    init?(stored: UnsafeRawBufferPointer, count: Int) {
        guard count >= 0, count <= stored.count else { return nil }
        let candidate = PackedFiles(bytes: ContiguousArray(stored), count: count, size: 0)
        var entries = candidate.entries
        var found = 0
        var total: Int64 = 0
        while let entry = entries.next() {
            found += 1
            let (sum, overflow) = total.addingReportingOverflow(entry.size)
            guard !overflow else { return nil }
            total = sum
        }
        guard found == count, entries.isAtEnd else { return nil }
        self.init(bytes: candidate.bytes, count: count, size: total)
    }

    var isEmpty: Bool { count == 0 }
    var entries: Entries { Entries(bytes: bytes) }

    func name(of entry: Entry) -> String {
        String(decoding: bytes[entry.name], as: UTF8.self)
    }

    /// A copy without the file called `name`, or `nil` if there is no such file.
    func removing(named name: String) -> PackedFiles? {
        let wanted = Array(name.utf8)
        var entries = entries
        var start = 0
        while let entry = entries.next() {
            if bytes[entry.name].elementsEqual(wanted) {
                var remaining = ContiguousArray<UInt8>()
                remaining.reserveCapacity(bytes.count - (entries.offset - start))
                remaining.append(contentsOf: bytes[..<start])
                remaining.append(contentsOf: bytes[entries.offset...])
                return PackedFiles(bytes: remaining, count: count - 1, size: size - entry.size)
            }
            start = entries.offset
        }
        return nil
    }

    struct Entry {
        let size: Int64
        /// Where the name's UTF-8 bytes are in `bytes`.
        let name: Range<Int>
    }

    /// Walks the files, largest first. Stops early (leaving `isAtEnd` false) at anything malformed.
    struct Entries: IteratorProtocol {
        let bytes: ContiguousArray<UInt8>
        fileprivate(set) var offset = 0

        var isAtEnd: Bool { offset == bytes.count }

        mutating func next() -> Entry? {
            var position = offset
            guard let size = readInteger(at: &position), size <= UInt64(Int64.max),
                  let length = readInteger(at: &position), length <= UInt64(bytes.count - position) else { return nil }
            let name = position..<position + Int(length)
            offset = name.upperBound
            return Entry(size: Int64(size), name: name)
        }

        private func readInteger(at position: inout Int) -> UInt64? {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            while position < bytes.count, shift < 64 {
                let byte = bytes[position]
                position += 1
                value |= UInt64(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return value }
                shift += 7
            }
            return nil
        }
    }

    private static func encodedLength(_ value: UInt64) -> Int {
        var value = value, length = 1
        while value >= 0x80 { value >>= 7; length += 1 }
        return length
    }

    private static func append(_ value: UInt64, to bytes: inout ContiguousArray<UInt8>) {
        var value = value
        while value >= 0x80 {
            bytes.append(UInt8(truncatingIfNeeded: value) | 0x80)
            value >>= 7
        }
        bytes.append(UInt8(value))
    }
}

/// An immutable node in the scanned file tree.
///
/// Nodes are built bottom-up on a background task, so every property is a `let`
/// and the type is safely `Sendable`. Children are sorted largest-first.
nonisolated final class FileNode: Identifiable, Sendable {
    enum Kind: Sendable {
        case file
        case directory
        /// A directory whose contents could not be read (permissions, TCC, etc.).
        case unreadableDirectory
        /// A directory whose contents exist only in the cloud; it uses no local space and isn't scanned.
        case cloudOnlyDirectory
    }

    let name: String
    let kind: Kind
    /// Allocated (on-disk) size in bytes, including the whole subtree for directories.
    let size: Int64
    /// Number of files in the subtree (1 for a file).
    let fileCount: Int
    /// Subfolders, and the few files that need a node of their own (those with several hard
    /// links). Sorted largest-first.
    let children: [FileNode]
    /// The folder's other files. `items(atLeast:)` gives them as nodes.
    let files: PackedFiles
    /// Set for directories, and for files that have several hard links. Lets a later update
    /// tell whether a folder is still the same one, and which hard link's size was counted.
    let fileID: FileID?
    /// Number of folders in the subtree that couldn't be read / exist only in the cloud.
    let unreadableCount: Int32
    let cloudOnlyCount: Int32

    init(name: String, kind: Kind, size: Int64, fileCount: Int, fileID: FileID? = nil) {
        self.name = name
        self.kind = kind
        self.size = size
        self.fileCount = fileCount
        self.children = []
        self.files = .empty
        self.fileID = fileID
        unreadableCount = kind == .unreadableDirectory ? 1 : 0
        cloudOnlyCount = kind == .cloudOnlyDirectory ? 1 : 0
    }

    /// Builds a directory node from its children, summing sizes and sorting largest-first.
    convenience init(directoryNamed name: String, fileID: FileID? = nil, children: [FileNode],
                     files: PackedFiles = .empty) {
        let sorted = children.sorted { Self.isOrdered($0.size, $0.name, before: $1.size, $1.name) }
        self.init(directoryNamed: name, fileID: fileID, sortedChildren: sorted, files: files)
    }

    /// The order items are kept and shown in: largest first, then by name as Finder would.
    static func isOrdered(_ size: Int64, _ name: String, before otherSize: Int64, _ otherName: String) -> Bool {
        size != otherSize ? size > otherSize : name.localizedStandardCompare(otherName) == .orderedAscending
    }

    /// Builds a directory node from children that are already sorted largest-first.
    init(directoryNamed name: String, fileID: FileID?, sortedChildren sorted: [FileNode],
         files: PackedFiles = .empty) {
        self.name = name
        self.kind = .directory
        self.fileID = fileID
        self.children = sorted
        self.files = files
        size = sorted.reduce(files.size) { $0 + $1.size }
        fileCount = sorted.reduce(files.count) { $0 + $1.fileCount }
        unreadableCount = sorted.reduce(0) { $0 + $1.unreadableCount }
        cloudOnlyCount = sorted.reduce(0) { $0 + $1.cloudOnlyCount }
    }

    /// A copy of this tree with the node at the end of `path` (a chain of descendants,
    /// starting with one of this node's children) removed and all sizes along the way updated.
    /// Returns `self` unchanged if the path doesn't match.
    func removing(_ path: ArraySlice<FileNode>) -> FileNode {
        guard let first = path.first else { return self }
        guard let index = children.firstIndex(where: { $0 === first }) else {
            // A packed file has no node in the tree (the one in `path` was made for display),
            // so it is found by name.
            guard path.count == 1, first.kind == .file, let remaining = files.removing(named: first.name) else {
                return self
            }
            return FileNode(directoryNamed: name, fileID: fileID, sortedChildren: children, files: remaining)
        }
        var newChildren = children
        if path.count == 1 {
            newChildren.remove(at: index)
        } else {
            let updated = first.removing(path.dropFirst())
            guard updated !== first else { return self }
            newChildren[index] = updated
        }
        return FileNode(directoryNamed: name, fileID: fileID, children: newChildren, files: files)
    }

    /// Everything directly inside this folder as nodes, largest first: `children` together with
    /// a node for each packed file of at least `minimumSize` bytes. Smaller files are left
    /// packed and only counted in `rest`.
    ///
    /// The file nodes are made on each call, so they are not the same objects from one call to the next.
    func items(atLeast minimumSize: Int64 = 0) -> (items: [FileNode], rest: (count: Int, size: Int64)) {
        var unpacked: [FileNode] = []
        var unpackedSize: Int64 = 0
        var entries = files.entries
        while let entry = entries.next(), entry.size >= minimumSize {
            unpacked.append(FileNode(name: files.name(of: entry), kind: .file, size: entry.size, fileCount: 1))
            unpackedSize += entry.size
        }
        let rest = (files.count - unpacked.count, files.size - unpackedSize)
        if unpacked.isEmpty { return (children, rest) }
        if children.isEmpty { return (unpacked, rest) }

        // Both lists are already in order; merge them.
        var items: [FileNode] = []
        items.reserveCapacity(children.count + unpacked.count)
        var next = 0
        for child in children {
            while next < unpacked.count,
                  Self.isOrdered(unpacked[next].size, unpacked[next].name, before: child.size, child.name) {
                items.append(unpacked[next])
                next += 1
            }
            items.append(child)
        }
        items.append(contentsOf: unpacked[next...])
        return (items, rest)
    }

    var isDirectory: Bool { kind != .file }
    var canOpen: Bool { kind == .directory && !(children.isEmpty && files.isEmpty) }
}
