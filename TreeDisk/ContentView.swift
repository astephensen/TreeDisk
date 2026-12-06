import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @State private var model = ScanModel()
    @State private var isPickingFolder = false
    @State private var isDropTargeted = false

    var body: some View {
        Group {
            switch model.phase {
            case .idle:
                WelcomeView(isDropTargeted: isDropTargeted) { isPickingFolder = true }
                    .modifier(BareWindow())
            case .scanning(let progress):
                ScanningView(progress: progress, url: model.rootURL) { model.cancelScan() }
                    .modifier(BareWindow())
            case .finished:
                if let current = model.current, let layout = model.layout {
                    ResultsView(model: model, current: current, layout: layout) { isPickingFolder = true }
                } else {
                    WelcomeView(isDropTargeted: isDropTargeted) { isPickingFolder = true }
                        .modifier(BareWindow())
                }
            }
        }
        .frame(minWidth: 820, minHeight: 560)
        .task {
            if CommandLine.arguments.contains(DemoData.launchArgument) { model.showDemo() }
            #if DEBUG && os(macOS)
            await DemoScreenshot.saveIfRequested()
            #endif
        }
        .fileImporter(isPresented: $isPickingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { model.scan(url) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, url.hasDirectoryPath, !model.isScanning else { return false }
            model.scan(url)
            return true
        } isTargeted: { isDropTargeted = $0 }
    }
}

/// Hides the window toolbar and title so only the traffic lights remain over the content.
private struct BareWindow: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()
            #if os(macOS)
            .toolbar(removing: .title)
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            #endif
    }
}

private struct ResultsView: View {
    @Bindable var model: ScanModel
    let current: FileNode
    let layout: SunburstLayout
    let chooseFolder: () -> Void

    var body: some View {
        NavigationSplitView {
            ItemList(folder: current, model: model)
                .navigationSplitViewColumnWidth(min: 260, ideal: 320, max: 480)
        } detail: {
            VStack(spacing: 0) {
                if model.stack.count > 1 {
                    Breadcrumbs(model: model)
                }
                SunburstView(layout: layout, model: model)
                    .id(model.navigationID)
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                SummaryBar(model: model)
            }
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button("Up", systemImage: "chevron.up") { withAnimation(.snappy) { model.goUp() } }
                        .disabled(model.stack.count < 2)
                        .keyboardShortcut(.upArrow, modifiers: .command)
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("Rescan", systemImage: "arrow.clockwise") { model.rescan() }
                        .help("Scan everything again from scratch")
                        .keyboardShortcut("r")
                    Button("Choose Folder…", systemImage: "folder.badge.plus", action: chooseFolder)
                        .keyboardShortcut("o")
                }
            }
        }
        .navigationTitle(model.stack.first?.name ?? "TreeDisk")
        .confirmationDialog(
            "Move “\(model.trashCandidate?.last?.name ?? "")” to the Trash?",
            isPresented: Binding(get: { model.trashCandidate != nil },
                                 set: { if !$0 { model.trashCandidate = nil } }),
            titleVisibility: .visible
        ) {
            Button("Move to Trash", role: .destructive) { model.confirmTrash() }
            Button("Cancel", role: .cancel) { model.trashCandidate = nil }
        } message: {
            if let node = model.trashCandidate?.last {
                Text("This frees \(node.size.formatted(.byteCount(style: .file))) once the Trash is emptied. "
                     + "You can put it back from the Trash until then.")
            }
        }
        .alert("Couldn’t Move to Trash",
               isPresented: Binding(get: { model.trashError != nil },
                                    set: { if !$0 { model.trashError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.trashError ?? "")
        }
    }
}

private struct Breadcrumbs: View {
    let model: ScanModel

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 4) {
                ForEach(Array(model.stack.enumerated()), id: \.offset) { index, node in
                    if index > 0 {
                        Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary)
                    }
                    Button(node.name) { withAnimation(.snappy) { model.goTo(depth: index) } }
                        .buttonStyle(.plain)
                        .fontWeight(index == model.stack.count - 1 ? .semibold : .regular)
                        .foregroundStyle(index == model.stack.count - 1 ? .primary : .secondary)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
        .scrollIndicators(.hidden)
        .defaultScrollAnchor(.trailing, for: .alignment)
        .defaultScrollAnchor(.leading, for: .initialOffset)
    }
}

private struct SummaryBar: View {
    let model: ScanModel

    var body: some View {
        HStack(spacing: 16) {
            if let root = model.root {
                Label("\(root.size.formatted(.byteCount(style: .file))) in \(root.fileCount.formatted()) files",
                      systemImage: "chart.pie")
            }
            if let volume = model.volume {
                Label("\(volume.name): \(volume.used.formatted(.byteCount(style: .file))) used, "
                      + "\(volume.available.formatted(.byteCount(style: .file))) available "
                      + "of \(volume.total.formatted(.byteCount(style: .file)))",
                      systemImage: "internaldrive")
                    .help(volume.isScanRootTheVolume
                          ? "Space used but not shown in the chart belongs to other volumes in the container, "
                            + "snapshots, purgeable data, or folders that couldn’t be read."
                          : "")
            }
            Spacer()
            if model.cloudOnlyCount > 0 {
                Label("\(model.cloudOnlyCount.formatted()) cloud-only folders skipped", systemImage: "icloud")
                    .foregroundStyle(.secondary)
                    .help("These folders are stored in iCloud or another cloud service and take up no space on this disk.")
            }
            if model.unreadableCount > 0 {
                Label("\(model.unreadableCount.formatted()) folders couldn’t be read", systemImage: "lock")
                    .foregroundStyle(.orange)
                    .help("Grant TreeDisk Full Disk Access in System Settings › Privacy & Security to include them.")
            }
            if model.isRefreshing {
                ProgressView()
                    .controlSize(.small)
                Text("Updating…")
                    .foregroundStyle(.secondary)
                    .help("Showing saved results while changes since the last scan are picked up.")
            } else if let duration = model.scanDuration {
                Text("Scanned in \(duration.formatted(.units(allowed: [.minutes, .seconds], width: .narrow)))")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .labelStyle(.titleAndIcon)
        .lineLimit(1)
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

private struct WelcomeView: View {
    let isDropTargeted: Bool
    let choose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            AppIconImage()
                .frame(width: 160, height: 160)
                .scaleEffect(isDropTargeted ? 1.08 : 1)
                .animation(.spring(duration: 0.3, bounce: 0.5), value: isDropTargeted)
                .padding(.bottom, 12)
            Text("TreeDisk")
                .font(.largeTitle.weight(.bold))
            Text("See what’s taking up space on your Mac.")
                .font(.title3)
                .foregroundStyle(.secondary)
                .padding(.top, 4)
            Button(action: choose) {
                Text("Choose Folder or Disk…").padding(.horizontal, 8)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.extraLarge)
            .keyboardShortcut("o")
            .padding(.top, 28)
            Text("or drop a folder anywhere in this window")
                .font(.callout)
                .foregroundStyle(.tertiary)
                .padding(.top, 10)
            Spacer()
            Label {
                Text("To scan your whole Mac, choose **Macintosh HD** in the open panel’s sidebar. For complete results, allow Full Disk Access in System Settings › Privacy & Security.")
            } icon: {
                Image(systemName: "info.circle")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: 520)
            .padding(.bottom, 28)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 18)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
                    .background(Color.accentColor.opacity(0.06), in: .rect(cornerRadius: 18))
                    .padding(14)
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeOut(duration: 0.15), value: isDropTargeted)
    }
}

/// The app's own icon, as the system renders it (so it always matches `AppIcon.icon`).
private struct AppIconImage: View {
    var body: some View {
        #if os(macOS)
        Image(nsImage: NSApplication.shared.applicationIconImage)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .accessibilityHidden(true)
        #else
        Image(systemName: "chart.pie.fill")
            .resizable()
            .aspectRatio(contentMode: .fit)
            .padding(30)
            .accessibilityHidden(true)
        #endif
    }
}

private struct ScanningView: View {
    let progress: ScanProgress
    let url: URL?
    let cancel: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { _ in
            VStack(spacing: 0) {
                Spacer()
                ProgressView()
                    .controlSize(.large)
                    .padding(.bottom, 24)
                Text("Scanning \(url.map(DiskScanner.displayName(for:)) ?? "")…")
                    .font(.title.weight(.semibold))
                Text(progress.byteCount.formatted(.byteCount(style: .file)))
                    .font(.system(size: 44, weight: .bold, design: .rounded).monospacedDigit())
                    .padding(.top, 12)
                Text("\(progress.fileCount.formatted()) files · \(progress.directoryCount.formatted()) folders")
                    .font(.title3.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
                Text(progress.currentPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 520)
                    .padding(.top, 16)
                Button("Cancel", role: .cancel, action: cancel)
                    .controlSize(.large)
                    .keyboardShortcut(.cancelAction)
                    .padding(.top, 28)
                Spacer()
            }
            .padding(.horizontal, 40)
        }
    }
}

#Preview {
    ContentView()
}
