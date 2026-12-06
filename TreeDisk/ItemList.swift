import SwiftUI

/// Sidebar list of the centre folder's contents, largest first.
struct ItemList: View {
    let folder: FileNode
    @Bindable var model: ScanModel

    var body: some View {
        List {
            Section {
                ForEach(folder.children) { child in
                    ItemRow(node: child, parentSize: folder.size,
                            isHighlighted: model.highlightedPath?.first === child)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            withAnimation(.snappy) { model.open([child]) }
                        }
                        .onHover { inside in
                            if inside {
                                model.highlightedPath = [child]
                            } else if model.highlightedPath?.first === child {
                                model.highlightedPath = nil
                            }
                        }
                        .contextMenu { ItemActions(model: model, path: [child]) }
                }
            } header: {
                Text("\(folder.children.count.formatted()) items")
            }
        }
        .overlay {
            if folder.children.isEmpty {
                ContentUnavailableView(
                    folder.kind == .unreadableDirectory ? "Couldn’t Read Folder" : "Empty Folder",
                    systemImage: "folder")
            }
        }
    }
}

private struct ItemRow: View {
    let node: FileNode
    let parentSize: Int64
    let isHighlighted: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(node.isDirectory ? Color.accentColor : .secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(node.name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text(node.size.formatted(.byteCount(style: .file)))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .tint(node.isDirectory ? Color.accentColor : .gray)
                    .controlSize(.mini)
            }
            if node.canOpen {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
        .listRowBackground(isHighlighted ? Color.accentColor.opacity(0.15) : nil)
        .help(node.canOpen ? "Double-click to open" : node.name)
    }

    private var fraction: Double {
        parentSize > 0 ? Double(node.size) / Double(parentSize) : 0
    }

    private var icon: String {
        switch node.kind {
        case .directory: "folder.fill"
        case .unreadableDirectory: "lock.fill"
        case .cloudOnlyDirectory: "icloud"
        case .file: "doc.fill"
        }
    }
}
