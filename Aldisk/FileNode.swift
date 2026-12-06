import Foundation

/// Identifies a file or folder on disk independently of its name.
nonisolated struct FileID: Hashable, Sendable {
    let device: Int32
    let inode: UInt64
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
    let children: [FileNode]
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
        self.fileID = fileID
        unreadableCount = kind == .unreadableDirectory ? 1 : 0
        cloudOnlyCount = kind == .cloudOnlyDirectory ? 1 : 0
    }

    /// Builds a directory node from its children, summing sizes and sorting largest-first.
    convenience init(directoryNamed name: String, fileID: FileID? = nil, children: [FileNode]) {
        let sorted = children.sorted {
            $0.size != $1.size ? $0.size > $1.size
                : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        self.init(directoryNamed: name, fileID: fileID, sortedChildren: sorted)
    }

    /// Builds a directory node from children that are already sorted largest-first.
    init(directoryNamed name: String, fileID: FileID?, sortedChildren sorted: [FileNode]) {
        self.name = name
        self.kind = .directory
        self.fileID = fileID
        self.children = sorted
        size = sorted.reduce(0) { $0 + $1.size }
        fileCount = sorted.reduce(0) { $0 + $1.fileCount }
        unreadableCount = sorted.reduce(0) { $0 + $1.unreadableCount }
        cloudOnlyCount = sorted.reduce(0) { $0 + $1.cloudOnlyCount }
    }

    /// A copy of this tree with the node at the end of `path` (a chain of descendants,
    /// starting with one of this node's children) removed and all sizes along the way updated.
    /// Returns `self` unchanged if the path doesn't match.
    func removing(_ path: ArraySlice<FileNode>) -> FileNode {
        guard let first = path.first,
              let index = children.firstIndex(where: { $0 === first }) else { return self }
        var newChildren = children
        if path.count == 1 {
            newChildren.remove(at: index)
        } else {
            let updated = first.removing(path.dropFirst())
            guard updated !== first else { return self }
            newChildren[index] = updated
        }
        return FileNode(directoryNamed: name, fileID: fileID, children: newChildren)
    }

    var isDirectory: Bool { kind != .file }
    var canOpen: Bool { kind == .directory && !children.isEmpty }
}
