import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let size = 1024
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let canvas = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                       space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

func color(_ value: UInt32, opacity: CGFloat = 1) -> CGColor {
    let red = CGFloat((value >> 16) & 255) / 255
    let green = CGFloat((value >> 8) & 255) / 255
    let blue = CGFloat(value & 255) / 255
    return CGColor(srgbRed: red, green: green, blue: blue, alpha: opacity)
}

func rounded(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: CGRect(x: x, y: y, width: width, height: height),
           cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func fill(_ path: CGPath, _ color: CGColor) {
    canvas.setFillColor(color)
    canvas.addPath(path)
    canvas.fillPath()
}

func stroke(_ path: CGPath, _ color: CGColor, width: CGFloat) {
    canvas.setStrokeColor(color)
    canvas.setLineWidth(width)
    canvas.addPath(path)
    canvas.strokePath()
}

func shade(_ path: CGPath, from top: UInt32, to bottom: UInt32) {
    let bounds = path.boundingBoxOfPath
    canvas.saveGState()
    canvas.addPath(path)
    canvas.clip()
    let gradient = CGGradient(colorsSpace: space, colors: [color(top), color(bottom)] as CFArray,
                              locations: [0, 1])!
    canvas.drawLinearGradient(gradient, start: CGPoint(x: bounds.minX, y: bounds.maxY),
                              end: CGPoint(x: bounds.maxX, y: bounds.minY), options: [])
    canvas.restoreGState()
}

let tile = rounded(108, 108, 808, 808, 186)
canvas.saveGState()
canvas.setShadow(offset: CGSize(width: 0, height: -15), blur: 29, color: color(0x072B4A, opacity: 0.38))
fill(tile, color(0x18499C))
canvas.restoreGState()
shade(tile, from: 0x27D1B1, to: 0x1745A5)
stroke(rounded(113, 113, 798, 798, 181), color(0xE2FFF8, opacity: 0.35), width: 7)

// Offset cards carry the folder motif into the split window.
canvas.saveGState()
canvas.translateBy(x: 498, y: 548)
canvas.rotate(by: 0.14)
shade(rounded(-215, -18, 430, 206, 40), from: 0xD6FFF0, to: 0x64DEDC)
canvas.restoreGState()
canvas.saveGState()
canvas.translateBy(x: 563, y: 535)
canvas.rotate(by: -0.13)
shade(rounded(-212, -35, 424, 234, 45), from: 0xF1FFFC, to: 0xA4E8FF)
canvas.restoreGState()

let window = rounded(208, 263, 608, 398, 66)
canvas.saveGState()
canvas.setShadow(offset: CGSize(width: 0, height: -20), blur: 34, color: color(0x062768, opacity: 0.58))
fill(window, color(0x124788))
canvas.restoreGState()
shade(window, from: 0xD1FFF4, to: 0x7DBAFF)
stroke(rounded(212, 267, 600, 390, 62), color(0xF3FFFE, opacity: 0.8), width: 6)

let left = rounded(243, 299, 253, 317, 38)
let right = rounded(528, 299, 253, 317, 38)
shade(left, from: 0x07638A, to: 0x10477F)
shade(right, from: 0x2474B7, to: 0x194E9A)

fill(rounded(286, 519, 156, 36, 18), color(0xE5FFF9))
fill(rounded(286, 448, 111, 28, 14), color(0x89EBD9))
fill(rounded(286, 388, 131, 28, 14), color(0x56AECB))
shade(rounded(574, 384, 162, 169, 35), from: 0xB4FFF0, to: 0x73D3FE)
fill(rounded(606, 427, 98, 23, 11), color(0x1E6CA8, opacity: 0.56))

let output = URL(fileURLWithPath: CommandLine.arguments[1])
let png = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(png, canvas.makeImage()!, nil)
guard CGImageDestinationFinalize(png) else { exit(1) }
