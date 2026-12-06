// tel-build (debug-telemetry spec §3.4, D-119): the telemetry build's icon is the normal icon with
// an orange badge, so it can't be mistaken for the normal app in the Dock or Finder.
//   swift Scripts/badge-icon.swift branding/icon-1024.png out.png
import AppKit
import CoreGraphics
import Foundation

let args = CommandLine.arguments
guard args.count == 3 else {
    FileHandle.standardError.write(Data("usage: badge-icon.swift <in.png> <out.png>\n".utf8))
    exit(2)
}
guard let source = NSImage(contentsOfFile: args[1]),
    let base = source.cgImage(forProposedRect: nil, context: nil, hints: nil)
else {
    FileHandle.standardError.write(Data("error: can't read \(args[1])\n".utf8))
    exit(1)
}
let size = 1024
guard
    let context = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
else { exit(1) }
let full = CGRect(x: 0, y: 0, width: size, height: size)
context.draw(base, in: full)
// A recording dot: white ring, orange disc, bottom right (origin is bottom left).
let badge = CGRect(x: 600, y: 90, width: 340, height: 340)
context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
context.fillEllipse(in: badge)
context.setFillColor(CGColor(red: 0.96, green: 0.45, blue: 0.05, alpha: 1))
context.fillEllipse(in: badge.insetBy(dx: 26, dy: 26))
context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
context.fillEllipse(in: badge.insetBy(dx: 115, dy: 115))
guard let image = context.makeImage(),
    let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
else { exit(1) }
try data.write(to: URL(fileURLWithPath: args[2]))
