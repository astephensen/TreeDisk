import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Context-menu actions for an item, given by its path relative to the chart centre.
struct ItemActions: View {
    let model: ScanModel
    let path: [FileNode]

    var body: some View {
        if let node = path.last {
            if node.canOpen {
                Button("Open Folder", systemImage: "arrow.down.right.circle") {
                    withAnimation(.snappy) { model.open(path) }
                }
            }
            if let url = model.url(for: path) {
                #if os(macOS)
                Button("Reveal in Finder", systemImage: "finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                #endif
                Button("Copy Path", systemImage: "doc.on.doc") {
                    copy(url.path(percentEncoded: false))
                }
                Divider()
                Button("Move to Trash…", systemImage: "trash", role: .destructive) {
                    model.requestTrash(path)
                }
            }
        }
    }

    private func copy(_ string: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        #else
        UIPasteboard.general.string = string
        #endif
    }
}
