import Foundation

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
    }

    let name: String
    let kind: Kind
    /// Allocated (on-disk) size in bytes, including the whole subtree for directories.
    let size: Int64
    /// Number of files in the subtree (1 for a file).
    let fileCount: Int
    let children: [FileNode]

    init(name: String, kind: Kind, size: Int64, fileCount: Int, children: [FileNode] = []) {
        self.name = name
        self.kind = kind
        self.size = size
        self.fileCount = fileCount
        self.children = children
    }

    /// Builds a directory node from its children, summing sizes and sorting largest-first.
    convenience init(directoryNamed name: String, children: [FileNode]) {
        let sorted = children.sorted {
            $0.size != $1.size ? $0.size > $1.size
                : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        self.init(
            name: name,
            kind: .directory,
            size: sorted.reduce(0) { $0 + $1.size },
            fileCount: sorted.reduce(0) { $0 + $1.fileCount },
            children: sorted
        )
    }

    var isDirectory: Bool { kind != .file }
    var canOpen: Bool { kind == .directory && !children.isEmpty }
}
