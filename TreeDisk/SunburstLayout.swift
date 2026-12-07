import Foundation

/// One annular wedge of the sunburst chart.
nonisolated struct SunburstSegment: Identifiable {
    enum Content {
        /// A real file or folder. `path` runs from a child of the centre node down to this node.
        case node(FileNode, path: [FileNode])
        /// Several items too small to draw individually, merged into one grey wedge.
        case smallItems(count: Int, size: Int64, parentPath: [FileNode])
    }

    let id: Int
    let content: Content
    /// Ring index, 1 = innermost ring around the centre disc.
    let ring: Int
    /// Angles in radians, 0 at 12 o'clock, increasing clockwise.
    let startAngle: Double
    let endAngle: Double

    var node: FileNode? {
        if case .node(let node, _) = content { return node }
        return nil
    }

    var path: [FileNode] {
        switch content {
        case .node(_, let path): path
        case .smallItems(_, _, let parentPath): parentPath
        }
    }

    var size: Int64 {
        switch content {
        case .node(let node, _): node.size
        case .smallItems(_, let size, _): size
        }
    }

    var midAngle: Double { (startAngle + endAngle) / 2 }
    var span: Double { endAngle - startAngle }
}

/// The sunburst wedges for one centre node, computed once per navigation step.
nonisolated struct SunburstLayout {
    static let ringCount = 6
    /// Wedges narrower than this (radians, ≈0.4°) are merged into a "small items" wedge.
    static let minimumSpan = 0.007

    let center: FileNode
    let segments: [SunburstSegment]
    private let segmentsByRing: [Int: [SunburstSegment]]

    /// `items` are the centre's contents (`center.items()`), passed in so the innermost ring
    /// is made of the same nodes as the list beside the chart.
    init(center: FileNode, items: [FileNode]) {
        self.center = center
        var segments: [SunburstSegment] = []
        if center.size > 0 {
            Self.layOut(center, items: items, path: [], start: 0, end: 2 * .pi, ring: 1, into: &segments)
        }
        self.segments = segments
        self.segmentsByRing = Dictionary(grouping: segments, by: \.ring)
    }

    private static func layOut(_ parent: FileNode, items: [FileNode]? = nil, path: [FileNode],
                               start: Double, end: Double, ring: Int, into segments: inout [SunburstSegment]) {
        guard ring <= ringCount, parent.size > 0 else { return }
        let scale = (end - start) / Double(parent.size)
        var angle = start
        // Only files big enough for a wedge are worth making nodes for; the rest stay packed.
        let contents = items.map { (items: $0, rest: (count: 0, size: Int64(0))) }
            ?? parent.items(atLeast: max(1, Int64((minimumSpan / scale).rounded(.down))))
        var smallCount = contents.rest.count
        var smallSize = contents.rest.size

        for child in contents.items where child.size > 0 {
            let span = Double(child.size) * scale
            if span < minimumSpan {
                // Children are sorted largest-first, so everything after this is small too.
                smallCount += 1
                smallSize += child.size
                continue
            }
            let childPath = path + [child]
            segments.append(SunburstSegment(
                id: segments.count, content: .node(child, path: childPath),
                ring: ring, startAngle: angle, endAngle: angle + span))
            if child.isDirectory {
                layOut(child, path: childPath, start: angle, end: angle + span, ring: ring + 1, into: &segments)
            }
            angle += span
        }

        if smallCount > 0 {
            let span = Double(smallSize) * scale
            if span >= minimumSpan / 2 {
                segments.append(SunburstSegment(
                    id: segments.count,
                    content: .smallItems(count: smallCount, size: smallSize, parentPath: path),
                    ring: ring, startAngle: angle, endAngle: min(angle + span, end)))
            }
        }
    }

    /// The segment in `ring` covering `angle` (radians, 0 at top, clockwise), if any.
    func segment(ring: Int, angle: Double) -> SunburstSegment? {
        segmentsByRing[ring]?.first { angle >= $0.startAngle && angle < $0.endAngle }
    }
}
