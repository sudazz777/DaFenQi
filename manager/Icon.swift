import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let canvas = 1024
let space = CGColorSpaceCreateDeviceRGB()
let context = CGContext(data: nil, width: canvas, height: canvas, bitsPerComponent: 8, bytesPerRow: 0,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}
func rounded(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: radius, cornerHeight: radius, transform: nil)
}
func panel(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, fill: UInt32, border: UInt32) {
    context.addPath(rounded(x, y, w, h, 57))
    context.setFillColor(color(fill))
    context.setStrokeColor(color(border))
    context.setLineWidth(8)
    context.drawPath(using: .fillStroke)
}
func stroke(_ points: [CGPoint], ink: UInt32, width: CGFloat) {
    context.addLines(between: points)
    context.setStrokeColor(color(ink))
    context.setLineWidth(width)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    context.strokePath()
}

let tile = rounded(90, 90, 844, 844, 190)
context.saveGState()
context.setShadow(offset: CGSize(width: 0, height: -14), blur: 31, color: color(0x050b22, alpha: 0.38))
context.addPath(tile)
context.setFillColor(color(0x121b35))
context.fillPath()
context.restoreGState()
context.saveGState()
context.addPath(tile)
context.clip()
let gradient = CGGradient(colorsSpace: space, colors: [color(0x395584), color(0x152743), color(0x151d38)] as CFArray,
                          locations: [0, 0.58, 1])!
context.drawLinearGradient(gradient, start: CGPoint(x: 100, y: 960), end: CGPoint(x: 790, y: 100), options: [])
context.restoreGState()

context.saveGState()
context.setShadow(offset: CGSize(width: 0, height: -15), blur: 20, color: color(0x070b20, alpha: 0.4))
panel(310, 538, 453, 193, fill: 0x45658e, border: 0x6883ae)
panel(260, 435, 479, 193, fill: 0x2d5078, border: 0x729bb9)
panel(211, 313, 498, 203, fill: 0x172b46, border: 0x90b4c9)
context.restoreGState()
context.setFillColor(color(0xffc363))
context.fillEllipse(in: CGRect(x: 260, y: 394, width: 32, height: 32))
stroke([CGPoint(x: 324, y: 410), CGPoint(x: 498, y: 410)], ink: 0xaed6e5, width: 18)

context.saveGState()
context.setShadow(offset: CGSize(width: 0, height: -10), blur: 16, color: color(0x061421, alpha: 0.45))
context.setFillColor(color(0x77e5cc))
context.fillEllipse(in: CGRect(x: 617, y: 252, width: 192, height: 192))
context.restoreGState()
stroke([CGPoint(x: 713, y: 306), CGPoint(x: 713, y: 387)], ink: 0x183a52, width: 18)
stroke([CGPoint(x: 678, y: 352), CGPoint(x: 713, y: 387), CGPoint(x: 748, y: 352)], ink: 0x183a52, width: 18)

let output = URL(fileURLWithPath: CommandLine.arguments[1])
let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(destination, context.makeImage()!, nil)
guard CGImageDestinationFinalize(destination) else { fatalError("Unable to write the manager icon.") }
