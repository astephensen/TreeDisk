#if DEBUG && os(macOS)
import AppKit

/// Debug builds only: `--demo --screenshot <file.png>` saves a full-resolution picture of the
/// app's window and quits. An app may capture its own windows without Screen Recording permission.
enum DemoScreenshot {
    static let launchArgument = "--screenshot"

    static func saveIfRequested() async {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: launchArgument) else { return }
        let path = index + 1 < arguments.count
            ? arguments[index + 1]
            : NSTemporaryDirectory() + "TreeDisk.png"

        // Let the window appear and become the active one, so it is drawn focused.
        NSApp.activate()
        try? await Task.sleep(for: .seconds(1.5))
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }),
              let image = capture(window),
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
