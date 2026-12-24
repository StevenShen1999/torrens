// Draws the app's placeholder icon: a route from one stop to another, in
// white on a blue-green ground. Run it to write the file again:
//
//     swift tools/make-icon.swift App/Assets.xcassets/AppIcon.appiconset/icon-1024.png
//
// App Store Connect wants one square image of 1024 by 1024 with no
// transparency; the system rounds the corners itself. The drawing is here,
// not only the image, so the icon can be changed and made again. Replace the
// image with a designed one whenever there is one: nothing else depends on
// this file.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let side = 1024
guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: swift tools/make-icon.swift <png file to write>\n".utf8))
    exit(2)
}
let target = URL(fileURLWithPath: CommandLine.arguments[1])

let colors = CGColorSpace(name: CGColorSpace.sRGB)!
// No alpha channel: the store refuses an icon that has one.
guard
    let context = CGContext(
        data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: colors,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
else {
    FileHandle.standardError.write(Data("could not make a drawing surface\n".utf8))
    exit(1)
}

func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> CGColor {
    CGColor(colorSpace: colors, components: [red, green, blue, 1])!
}

// The ground: lighter at the top, like water in daylight, darker below.
let top = color(0.07, 0.50, 0.58)
let bottom = color(0.03, 0.19, 0.34)
let ground = CGGradient(colorsSpace: colors, colors: [top, bottom] as CFArray, locations: [0, 1])!
context.drawLinearGradient(ground, start: CGPoint(x: 0, y: side), end: CGPoint(x: 0, y: 0), options: [])

// The route: one bend each way, from the stop at the lower left to the one
// at the upper right. The origin is the lower left corner.
let from = CGPoint(x: 268, y: 286)
let to = CGPoint(x: 756, y: 738)
let white = color(1, 1, 1)
context.setStrokeColor(white)
context.setLineWidth(70)
context.setLineCap(.round)
context.move(to: from)
context.addCurve(to: to, control1: CGPoint(x: 700, y: 262), control2: CGPoint(x: 324, y: 762))
context.strokePath()

// Where the journey starts: a ring, as the app draws a stop to board at.
let ring: CGFloat = 92
context.setFillColor(color(0.03, 0.22, 0.37))
context.fillEllipse(in: CGRect(x: from.x - ring, y: from.y - ring, width: ring * 2, height: ring * 2))
context.setLineWidth(46)
context.strokeEllipse(in: CGRect(x: from.x - ring + 23, y: from.y - ring + 23, width: (ring - 23) * 2, height: (ring - 23) * 2))

// Where it ends: a solid dot.
context.setFillColor(white)
context.fillEllipse(in: CGRect(x: to.x - ring, y: to.y - ring, width: ring * 2, height: ring * 2))

guard let image = context.makeImage(),
    let file = CGImageDestinationCreateWithURL(target as CFURL, UTType.png.identifier as CFString, 1, nil)
else {
    FileHandle.standardError.write(Data("could not write \(target.path)\n".utf8))
    exit(1)
}
CGImageDestinationAddImage(file, image, nil)
guard CGImageDestinationFinalize(file) else {
    FileHandle.standardError.write(Data("could not write \(target.path)\n".utf8))
    exit(1)
}
print("wrote \(target.path)")
