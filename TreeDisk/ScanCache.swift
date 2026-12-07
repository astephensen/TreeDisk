import Compression
import CryptoKit
import Foundation

/// Saves scan results on disk so a folder scanned before can be shown immediately next time.
///
/// Each scanned folder gets one compressed file in the app's Caches directory. Together with a
/// `ResumePoint`, a cached tree can be brought up to date by replaying only what changed since.
nonisolated enum ScanCache {
    struct Entry: Sendable {
        let root: FileNode
        let date: Date
        /// Where to pick up the event log from; `nil` if the tree can only be refreshed by a full scan.
        let resume: ResumePoint?
    }

    private static let magic: UInt32 = 0x4545_5254 // "TREE"
    private static let version: UInt8 = 2
    private static let maximumAge: TimeInterval = 30 * 24 * 3600

    @concurrent
    static func load(for url: URL) async -> Entry? {
        guard let file = fileURL(for: url),
              let compressed = try? Data(contentsOf: file, options: .mappedIfSafe),
              let data = try? (compressed as NSData).decompressed(using: .lzfse) as Data else { return nil }
        let entry = data.withUnsafeBytes { bytes -> Entry? in
            var reader = Reader(bytes: bytes)
            return try? reader.readEntry(expectedPath: url.path(percentEncoded: false))
        }
        if entry == nil { try? FileManager.default.removeItem(at: file) }
        return entry
    }

    @concurrent
    static func save(_ root: FileNode, for url: URL, resume: ResumePoint?) async {
        guard let file = fileURL(for: url) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        // Written under another name first, so a save that is interrupted leaves the old file intact.
        let unfinished = file.appendingPathExtension("saving")
        guard let output = CompressedOutput(unfinished) else { return }
        var writer = Writer(output: output)
        writer.write(magic)
        writer.write(version)
        writer.write(url.path(percentEncoded: false))
        writer.write(Date.now.timeIntervalSinceReferenceDate.bitPattern)
        writer.write(UInt8(resume == nil ? 0 : 1))
        if let resume {
            writer.write(resume.eventID)
            writer.write(resume.logID)
        }
        writer.write(root)
        if output.finish(with: writer.bytes), rename(unfinished.path(percentEncoded: false),
                                                     file.path(percentEncoded: false)) == 0 {
        } else {
            try? FileManager.default.removeItem(at: unfinished)
        }
        removeOldFiles(in: file.deletingLastPathComponent())
    }

    static func remove(for url: URL) {
        if let file = fileURL(for: url) { try? FileManager.default.removeItem(at: file) }
    }

    private static func fileURL(for url: URL) -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let digest = SHA256.hash(data: Data(url.path(percentEncoded: false).utf8))
        let name = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return caches.appending(path: "Scans", directoryHint: .isDirectory).appending(path: name + ".treedisk")
    }

    private static func removeOldFiles(in directory: URL) {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files {
            let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if let modified, modified.timeIntervalSinceNow < -maximumAge {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    // MARK: Format
    //
    // Header, then the tree in depth-first order. Per node: kind, name, optional file ID, then
    // the size (files) or the children and packed files (directories; their sizes are sums, so
    // not stored).

    private static let hasFileID: UInt8 = 0x80

    /// A file that compresses what is written to it. The tree of a whole drive is hundreds of
    /// megabytes when written out, so it is compressed and saved a piece at a time instead of
    /// being built up in memory first.
    private final class CompressedOutput {
        private static let capacity = 256 * 1024
        private let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        private let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        private let handle: FileHandle
        private var hasFailed = false

        init?(_ url: URL) {
            guard FileManager.default.createFile(atPath: url.path(percentEncoded: false), contents: nil),
                  let handle = try? FileHandle(forWritingTo: url),
                  compression_stream_init(stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_LZFSE) == COMPRESSION_STATUS_OK
            else {
                stream.deallocate()
                buffer.deallocate()
                return nil
            }
            self.handle = handle
        }

        deinit {
            compression_stream_destroy(stream)
            stream.deallocate()
            buffer.deallocate()
            try? handle.close()
        }

        func write(_ bytes: [UInt8]) {
            process(bytes, isLast: false)
        }

        /// Writes the last piece. Returns `false` if anything went wrong along the way.
        func finish(with bytes: [UInt8]) -> Bool {
            process(bytes, isLast: true)
            return !hasFailed
        }

        private func process(_ bytes: [UInt8], isLast: Bool) {
            guard !hasFailed else { return }
            bytes.withUnsafeBufferPointer { source in
                stream.pointee.src_ptr = source.baseAddress ?? UnsafePointer(buffer)
                stream.pointee.src_size = source.count
                while true {
                    stream.pointee.dst_ptr = buffer
                    stream.pointee.dst_size = Self.capacity
                    let status = compression_stream_process(stream, isLast ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                    let produced = Self.capacity - stream.pointee.dst_size
                    do {
                        if produced > 0 { try handle.write(contentsOf: UnsafeBufferPointer(start: buffer, count: produced)) }
                    } catch {
                        hasFailed = true
                    }
                    if status == COMPRESSION_STATUS_ERROR { hasFailed = true }
                    if hasFailed || status == COMPRESSION_STATUS_END { return }
                    // Done with this piece once it is all taken in and the output wasn't cut short.
                    if !isLast, stream.pointee.src_size == 0, produced < Self.capacity { return }
                }
            }
        }
    }

    private struct Writer {
        /// What has been written but not yet passed on to `output`.
        var bytes: [UInt8] = []
        let output: CompressedOutput

        mutating func write<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
        }

        mutating func writeVariableLength(_ value: UInt64) {
            var value = value
            while value >= 0x80 {
                bytes.append(UInt8(truncatingIfNeeded: value) | 0x80)
                value >>= 7
            }
            bytes.append(UInt8(value))
        }

        mutating func write(_ string: String) {
            var string = string
            string.withUTF8 {
                writeVariableLength(UInt64($0.count))
                bytes.append(contentsOf: $0)
            }
        }

        mutating func write(_ node: FileNode) {
            if bytes.count >= 256 * 1024 {
                output.write(bytes)
                bytes.removeAll(keepingCapacity: true)
            }
            let kind: UInt8 = switch node.kind {
            case .file: 0
            case .directory: 1
            case .unreadableDirectory: 2
            case .cloudOnlyDirectory: 3
            }
            write(kind | (node.fileID == nil ? 0 : hasFileID))
            write(node.name)
            if let id = node.fileID {
                write(id.device)
                write(id.inode)
            }
            switch node.kind {
            case .file:
                writeVariableLength(UInt64(max(0, node.size)))
            case .directory:
                writeVariableLength(UInt64(node.children.count))
                for child in node.children { write(child) }
                writeVariableLength(UInt64(node.files.count))
                writeVariableLength(UInt64(node.files.bytes.count))
                bytes.append(contentsOf: node.files.bytes)
            case .unreadableDirectory, .cloudOnlyDirectory:
                break
            }
        }
    }

    private struct Reader {
        struct Malformed: Error {}

        let bytes: UnsafeRawBufferPointer
        var offset = 0

        mutating func read<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
            guard bytes.count - offset >= MemoryLayout<T>.size else { throw Malformed() }
            defer { offset += MemoryLayout<T>.size }
            return T(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: type))
        }

        mutating func readVariableLength() throws -> UInt64 {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            while true {
                let byte = try read(UInt8.self)
                value |= UInt64(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return value }
                shift += 7
                guard shift < 64 else { throw Malformed() }
            }
        }

        mutating func readString() throws -> String {
            let count = Int(try readVariableLength())
            guard count >= 0, bytes.count - offset >= count else { throw Malformed() }
            defer { offset += count }
            return String(decoding: UnsafeRawBufferPointer(rebasing: bytes[offset..<offset + count]), as: UTF8.self)
        }

        mutating func readEntry(expectedPath: String) throws -> Entry {
            guard try read(UInt32.self) == magic, try read(UInt8.self) == version,
                  try readString() == expectedPath else { throw Malformed() }
            let date = Date(timeIntervalSinceReferenceDate: Double(bitPattern: try read(UInt64.self)))
            var resume: ResumePoint?
            if try read(UInt8.self) != 0 {
                resume = ResumePoint(eventID: try read(UInt64.self), logID: try readString())
            }
            return Entry(root: try readNode(), date: date, resume: resume)
        }

        mutating func readNode() throws -> FileNode {
            let tag = try read(UInt8.self)
            let name = try readString()
            var fileID: FileID?
            if tag & hasFileID != 0 {
                fileID = FileID(device: try read(Int32.self), inode: try read(UInt64.self))
            }
            switch tag & ~hasFileID {
            case 0:
                let size = Int64(clamping: try readVariableLength())
                return FileNode(name: name, kind: .file, size: size, fileCount: 1, fileID: fileID)
            case 1:
                let count = Int(clamping: try readVariableLength())
                guard count <= bytes.count - offset else { throw Malformed() }
                var children: [FileNode] = []
                children.reserveCapacity(count)
                for _ in 0..<count { children.append(try readNode()) }
                // Children were written in sorted order.
                let fileCount = Int(clamping: try readVariableLength())
                let length = Int(clamping: try readVariableLength())
                guard length <= bytes.count - offset,
                      let files = PackedFiles(stored: UnsafeRawBufferPointer(rebasing: bytes[offset..<offset + length]),
                                              count: fileCount) else { throw Malformed() }
                offset += length
                return FileNode(directoryNamed: name, fileID: fileID, sortedChildren: children, files: files)
            case 2:
                return FileNode(name: name, kind: .unreadableDirectory, size: 0, fileCount: 0, fileID: fileID)
            case 3:
                return FileNode(name: name, kind: .cloudOnlyDirectory, size: 0, fileCount: 0, fileID: fileID)
            default:
                throw Malformed()
            }
        }
    }
}
