// Adds a soft shadow around the website screenshot, for the README, where no CSS can add one.
// Usage: swift scripts/readme-screenshot.swift website/screenshot.png docs/screenshot.png
// The background stays transparent, so it works on GitHub's light and dark themes.
import AppKit
let args = CommandLine.arguments
let window = NSBitmapImageRep(data: try! Data(contentsOf: URL(filePath: args[1])))!.cgImage!
let margin = 140
let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
let context = CGContext(data: nil, width: window.width + margin * 2, height: window.height + margin * 2,
                        bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
context.setShadow(offset: CGSize(width: 0, height: -36), blur: 80,
                  color: CGColor(colorSpace: sRGB, components: [0, 0, 0, 0.3])!)
context.draw(window, in: CGRect(x: margin, y: margin, width: window.width, height: window.height))
try! NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
    .write(to: URL(filePath: args[2]))
