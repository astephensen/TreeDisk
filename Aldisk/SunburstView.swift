import SwiftUI

/// Interactive radial (sunburst) chart of the model's current folder.
struct SunburstView: View {
    let layout: SunburstLayout
    @Bindable var model: ScanModel

    /// The wedge under the pointer (nil when the pointer is elsewhere).
    @State private var hovered: SunburstSegment?

    var body: some View {
        GeometryReader { proxy in
            let geometry = ChartGeometry(size: proxy.size)
            ZStack {
                Canvas { context, _ in draw(in: &context, geometry: geometry) }
                    .compositingGroup()
                CenterLabel(layout: layout, hovered: hovered, highlightedPath: model.highlightedPath)
                    .frame(width: geometry.centerRadius * 1.6, height: geometry.centerRadius * 1.6)
                    .position(geometry.center)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    let hit = hitTest(location, geometry: geometry)
                    guard hit?.id != hovered?.id else { return }
                    hovered = hit
                    model.highlightedPath = hit?.node == nil ? nil : hit?.path
                case .ended:
                    hovered = nil
                    model.highlightedPath = nil
                }
            }
            .onTapGesture { location in
                if geometry.isInCenter(location) {
                    withAnimation(.snappy) { model.goUp() }
                } else if let segment = hitTest(location, geometry: geometry), segment.node?.canOpen == true {
                    withAnimation(.snappy) { model.open(segment.path) }
                }
            }
            .contextMenu {
                if let segment = hovered, segment.node != nil {
                    ItemActions(model: model, path: segment.path)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Disk usage chart of \(layout.center.name)")
            .accessibilityValue(layout.center.size.formatted(.byteCount(style: .file)))
        }
        .aspectRatio(1, contentMode: .fit)
        .padding(24)
    }

    // MARK: Drawing

    private func draw(in context: inout GraphicsContext, geometry: ChartGeometry) {
        let highlightedPath = model.highlightedPath
        let hoveredSmallItemsID = hovered?.node == nil ? hovered?.id : nil
        let isAnythingHighlighted = highlightedPath != nil || hoveredSmallItemsID != nil
        var outlined: Path?
        for segment in layout.segments {
            let path = geometry.wedge(for: segment)
            let color = Self.color(for: segment)
            let isExactMatch = segment.id == hoveredSmallItemsID
                || (segment.node != nil && highlightedPath.map { Self.isSamePath(segment.path, $0) } == true)
            let isInside = isExactMatch
                || highlightedPath.map { Self.segment(segment, isInside: $0) } == true
            if isExactMatch { outlined = path }
            // The hovered item (and anything inside it) keeps full colour; everything else fades back.
            context.fill(path, with: .color(isAnythingHighlighted && !isInside ? color.opacity(0.25) : color))
        }
        // Punch thin gaps between wedges so they read as separate shapes.
        context.blendMode = .destinationOut
        for segment in layout.segments {
            context.stroke(geometry.wedge(for: segment), with: .color(.black), lineWidth: 1)
        }
        context.blendMode = .normal
        if let outlined {
            context.stroke(outlined, with: .color(.primary), style: StrokeStyle(lineWidth: 2, lineJoin: .round))
        }
        context.fill(geometry.centerDisc, with: .color(.secondary.opacity(0.12)))
    }

    private static func isSamePath(_ a: [FileNode], _ b: [FileNode]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { $0 === $1 }
    }

    /// True if the wedge is the item at `path`, or lies inside it.
    private static func segment(_ segment: SunburstSegment, isInside path: [FileNode]) -> Bool {
        switch segment.content {
        case .node(_, let segmentPath):
            return segmentPath.count >= path.count && zip(segmentPath, path).allSatisfy { $0 === $1 }
        case .smallItems(_, _, let parentPath):
            // Small items inside a highlighted folder are part of it.
            return parentPath.count >= path.count && !path.isEmpty
                && zip(parentPath, path).allSatisfy { $0 === $1 }
        }
    }

    static func color(for segment: SunburstSegment) -> Color {
        guard let node = segment.node else { return Color.gray.opacity(0.45) }
        let hue = segment.midAngle / (2 * .pi)
        let depthFade = Double(segment.ring - 1) / Double(SunburstLayout.ringCount)
        switch node.kind {
        case .directory:
            return Color(hue: hue, saturation: 0.72 - depthFade * 0.3, brightness: 0.95 - depthFade * 0.25)
        case .file:
            return Color(hue: hue, saturation: 0.28, brightness: 0.80 - depthFade * 0.2)
        case .unreadableDirectory, .cloudOnlyDirectory:
            return Color.gray.opacity(0.3)
        }
    }

    private func hitTest(_ point: CGPoint, geometry: ChartGeometry) -> SunburstSegment? {
        guard let (ring, angle) = geometry.polar(point) else { return nil }
        return layout.segment(ring: ring, angle: angle)
    }
}

/// Converts between chart rings/angles and view coordinates.
private struct ChartGeometry {
    let center: CGPoint
    let centerRadius: CGFloat
    let ringWidth: CGFloat

    init(size: CGSize) {
        let radius = min(size.width, size.height) / 2
        center = CGPoint(x: size.width / 2, y: size.height / 2)
        centerRadius = radius * 0.24
        ringWidth = (radius - centerRadius) / CGFloat(SunburstLayout.ringCount)
    }

    var centerDisc: Path {
        Path(ellipseIn: CGRect(x: center.x - centerRadius, y: center.y - centerRadius,
                               width: centerRadius * 2, height: centerRadius * 2))
    }

    func isInCenter(_ point: CGPoint) -> Bool {
        hypot(point.x - center.x, point.y - center.y) < centerRadius
    }

    /// Ring index and clockwise-from-top angle for a point, or nil outside the rings.
    func polar(_ point: CGPoint) -> (ring: Int, angle: Double)? {
        let dx = point.x - center.x, dy = point.y - center.y
        let distance = hypot(dx, dy)
        guard distance >= centerRadius, ringWidth > 0 else { return nil }
        let ring = Int((distance - centerRadius) / ringWidth) + 1
        guard ring <= SunburstLayout.ringCount else { return nil }
        var angle = atan2(Double(dx), Double(-dy))
        if angle < 0 { angle += 2 * .pi }
        return (ring, angle)
    }

    func wedge(for segment: SunburstSegment) -> Path {
        let inner = centerRadius + CGFloat(segment.ring - 1) * ringWidth
        let outer = inner + ringWidth
        var path = Path()
        if segment.span >= 2 * .pi - 1e-9 {
            // A full ring: two circles filled with the even-odd rule.
            path.addEllipse(in: CGRect(x: center.x - outer, y: center.y - outer, width: outer * 2, height: outer * 2))
            path.addEllipse(in: CGRect(x: center.x - inner, y: center.y - inner, width: inner * 2, height: inner * 2))
            return path.normalized(eoFill: true)
        }
        // Chart angles start at 12 o'clock; Path angles start at 3 o'clock.
        let start = Angle.radians(segment.startAngle - .pi / 2)
        let end = Angle.radians(segment.endAngle - .pi / 2)
        path.addArc(center: center, radius: outer, startAngle: start, endAngle: end, clockwise: false)
        path.addArc(center: center, radius: inner, startAngle: end, endAngle: start, clockwise: true)
        path.closeSubpath()
        return path
    }
}

/// Name and size of the hovered item, or of the centre folder.
private struct CenterLabel: View {
    let layout: SunburstLayout
    let hovered: SunburstSegment?
    let highlightedPath: [FileNode]?

    var body: some View {
        let (title, size, detail) = description
        VStack(spacing: 2) {
            Text(title)
                .font(.headline)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            Text(size.formatted(.byteCount(style: .file)))
                .font(.title3.monospacedDigit().weight(.semibold))
            if let detail {
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .minimumScaleFactor(0.6)
    }

    private var description: (String, Int64, String?) {
        if let hovered, case .smallItems(let count, let size, _) = hovered.content {
            return ("\(count.formatted()) smaller items", size, nil)
        }
        if let node = highlightedPath?.last {
            return (node.name, node.size, Self.detail(for: node))
        }
        return (layout.center.name, layout.center.size, Self.detail(for: layout.center))
    }

    private static func detail(for node: FileNode) -> String? {
        switch node.kind {
        case .file: nil
        case .directory: node.fileCount == 1 ? "1 file" : "\(node.fileCount.formatted()) files"
        case .unreadableDirectory: "Couldn’t be read"
        case .cloudOnlyDirectory: "In the cloud only"
        }
    }
}
