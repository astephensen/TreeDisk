#if DEBUG
import AppKit

/// Debug builds only: `--demo --screenshot=<file.png>` saves a full-resolution picture of the
/// app's window and quits. Add `--size 1440x900` to resize the window first, in points. An app may capture its own windows without Screen Recording permission.
enum DemoScreenshot {
    static let launchArgument = "--screenshot"
    static let sizeArgument = "--size"

    /// Sets up the view to capture: `--open=Developer/Docker` moves the chart to a folder,
    /// `--highlight=Movies` highlights an item of the folder on show, and `--dark` uses dark mode.
    static func prepare(_ model: ScanModel) {
        if CommandLine.arguments.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if let path = nodes(named: value(of: "--open"), in: model.stack.last) { model.open(path) }
        if let path = nodes(named: value(of: "--highlight"), in: model.stack.last) { model.highlightedPath = path }
    }

    private static func value(of option: String) -> String? {
        CommandLine.arguments.first { $0.hasPrefix(option + "=") }.map { String($0.dropFirst(option.count + 1)) }
    }

    /// The items named by a `/`-separated path below `folder`.
    private static func nodes(named path: String?, in folder: FileNode?) -> [FileNode]? {
        guard let path, var folder else { return nil }
        var nodes: [FileNode] = []
        for name in path.split(separator: "/") {
            guard let match = folder.children.first(where: { $0.name == name }) else { return nil }
            nodes.append(match)
            folder = match
        }
        return nodes.isEmpty ? nil : nodes
    }

    static func saveIfRequested() async {
        let arguments = CommandLine.arguments
        guard let argument = arguments.first(where: { $0.hasPrefix(launchArgument) }) else { return }
        // The file is given as `--screenshot=<file>`. A separate argument would be taken by AppKit
        // as a document to open, and the app would start without its window.
        let given = argument.dropFirst(launchArgument.count).drop(while: { $0 == "=" })
        let path = given.isEmpty ? NSTemporaryDirectory() + "TreeDisk.png" : String(given)

        // Let the window appear and become the active one, so it is drawn focused.
        NSApp.activate()
        try? await Task.sleep(for: .seconds(1.5))
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) else {
            print("Screenshot failed")
            return
        }
        if let size = requestedSize(in: arguments) {
            window.setFrame(NSRect(origin: origin(for: size, on: window.screen), size: size), display: true)
            try? await Task.sleep(for: .seconds(1))
        }
        guard let image = capture(window),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            print("Screenshot failed")
            return
        }
        do {
            try png.write(to: URL(filePath: path))
            print("Screenshot saved to \(path) (\(image.width)×\(image.height))")
        } catch {
            print("Screenshot failed: \(error.localizedDescription)")
        }
        NSApp.terminate(nil)
    }

    /// A place for the window that keeps it away from the pointer, so nothing is drawn hovered.
    private static func origin(for size: NSSize, on screen: NSScreen?) -> NSPoint {
        guard let area = (screen ?? NSScreen.main)?.visibleFrame else { return .zero }
        let pointer = NSEvent.mouseLocation
        let x = pointer.x > area.minX + size.width ? area.minX : area.maxX - size.width
        let y = pointer.y > area.minY + size.height ? area.minY : area.maxY - size.height
        return NSPoint(x: x, y: y)
    }

    private static func requestedSize(in arguments: [String]) -> NSSize? {
        guard let index = arguments.firstIndex(of: sizeArgument), index + 1 < arguments.count else { return nil }
        let parts = arguments[index + 1].split(separator: "x").compactMap { Double($0) }
        return parts.count == 2 ? NSSize(width: parts[0], height: parts[1]) : nil
    }

    /// `CGWindowListCreateImage` is no longer in the SDK headers, so it is looked up at run time.
    private static func capture(_ window: NSWindow) -> CGImage? {
        typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else {
            return nil
        }
        let createImage = unsafeBitCast(symbol, to: CreateImage.self)
        let onlyThisWindow: UInt32 = 1 << 3
        let withoutShadowAtFullResolution: UInt32 = 1 << 0 | 1 << 3
        return createImage(.null, onlyThisWindow, UInt32(window.windowNumber), withoutShadowAtFullResolution)?
            .takeRetainedValue()
    }
}
#endif
