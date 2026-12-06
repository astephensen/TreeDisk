// Places a window capture on the gradient backdrop used for App Store screenshots.
// Usage: swift compose-screenshot.swift <window.png> <output.png>
// The output is 2880×1800 with no transparency, which is what App Store Connect accepts.
import AppKit
let args = CommandLine.arguments
let win = NSBitmapImageRep(data: try! Data(contentsOf: URL(filePath: args[1])))!.cgImage!
let W = 2880, H = 1800
let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
func c(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(colorSpace: sRGB, components: [r/255, g/255, b/255, a])! }
let grad = CGGradient(colorsSpace: sRGB, colors: [c(124, 92, 255), c(64, 132, 255), c(54, 214, 190)] as CFArray, locations: [0, 0.55, 1])!
ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: H), end: CGPoint(x: W, y: 0), options: [])
let r = CGRect(x: (W - win.width) / 2, y: (H - win.height) / 2, width: win.width, height: win.height)
ctx.setShadow(offset: CGSize(width: 0, height: -36), blur: 90, color: c(10, 10, 40, 0.45))
ctx.draw(win, in: r)
try! NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!.write(to: URL(filePath: args[2]))
