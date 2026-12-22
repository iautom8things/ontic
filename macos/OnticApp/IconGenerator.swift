import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Draws Ontic.iconset: the ShellComponents.brand/1 mark on a dark tile,
// inside the rounded square macOS gives every Dock icon. bin/ontic-app-install
// compiles this on its own and runs `IconGenerator <iconset dir>`.

let iconSizes: [(name: String, pixels: Int)] = [
  ("icon_16x16", 16), ("icon_16x16@2x", 32),
  ("icon_32x32", 32), ("icon_32x32@2x", 64),
  ("icon_128x128", 128), ("icon_128x128@2x", 256),
  ("icon_256x256", 256), ("icon_256x256@2x", 512),
  ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]

func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
  CGColor(
    srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
    blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

/// The mark in brand/1's 24-unit viewBox, y pointing down as in the SVG.
func markPath() -> CGPath {
  let path = CGMutablePath()
  path.addEllipse(in: CGRect(x: 7 - 3.2, y: 7.5 - 3.2, width: 6.4, height: 6.4))
  path.addLines(between: [
    CGPoint(x: 17, y: 3.8), CGPoint(x: 20.4, y: 7.2), CGPoint(x: 17, y: 10.6),
    CGPoint(x: 13.6, y: 7.2),
  ])
  path.closeSubpath()
  path.addLines(between: [CGPoint(x: 12, y: 14.2), CGPoint(x: 15.6, y: 20.3), CGPoint(x: 8.4, y: 20.3)])
  path.closeSubpath()
  path.move(to: CGPoint(x: 9.6, y: 9.6))
  path.addLine(to: CGPoint(x: 11.6, y: 13.6))
  path.move(to: CGPoint(x: 15.1, y: 9.3))
  path.addLine(to: CGPoint(x: 13.1, y: 13.5))
  path.move(to: CGPoint(x: 10.2, y: 7.4))
  path.addLine(to: CGPoint(x: 13.6, y: 7.4))
  return path
}

func drawIcon(pixels: Int) -> CGImage {
  let size = CGFloat(pixels)
  let context = CGContext(
    data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpace(name: CGColorSpace.sRGB)!,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  context.setShouldAntialias(true)
  context.interpolationQuality = .high

  // Apple's icon grid: an 824 pt tile on a 1024 pt canvas, corners at
  // 22.37% of the tile.
  let tileSide = size * 824 / 1024
  let tile = CGRect(
    x: (size - tileSide) / 2, y: (size - tileSide) / 2 + size * 0.008, width: tileSide,
    height: tileSide)
  let radius = tileSide * 0.2237
  let tilePath = CGPath(roundedRect: tile, cornerWidth: radius, cornerHeight: radius, transform: nil)

  // A soft drop shadow under the tile, as the Dock draws on system icons.
  context.saveGState()
  context.setShadow(
    offset: CGSize(width: 0, height: -size * 0.01), blur: size * 0.025,
    color: rgb(0x000000, alpha: 0.3))
  context.addPath(tilePath)
  context.setFillColor(rgb(0x141416))
  context.fillPath()
  context.restoreGState()

  // The tile: #22201E at the top to #141416 at the bottom.
  context.saveGState()
  context.addPath(tilePath)
  context.clip()
  let gradient = CGGradient(
    colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [rgb(0x22201E), rgb(0x141416)] as CFArray,
    locations: [0, 1])!
  context.drawLinearGradient(
    gradient, start: CGPoint(x: 0, y: tile.maxY), end: CGPoint(x: 0, y: tile.minY), options: [])

  // shadow-hairline: a thin light along the top edge.
  let hairline = max(1, size / 512)
  let lowered = CGPath(
    roundedRect: tile.offsetBy(dx: 0, dy: -hairline), cornerWidth: radius, cornerHeight: radius,
    transform: nil)
  context.addPath(tilePath)
  context.addPath(lowered)
  context.setFillColor(rgb(0xFFF6EC, alpha: 0.08))
  context.fillPath(using: .evenOdd)
  context.restoreGState()

  // The mark fills a little over half the tile, near brand/1 on its 56 px tile. Small sizes
  // draw a heavier line so the mark survives at 16 and 32 px.
  let markSide = tileSide * (pixels <= 32 ? 0.62 : 0.56)
  let scale = markSide / 24
  let lineWidth: CGFloat = pixels <= 16 ? 2.4 : pixels <= 32 ? 2.1 : pixels <= 64 ? 1.8 : 1.6

  context.saveGState()
  context.translateBy(x: tile.midX - markSide / 2, y: tile.midY + markSide / 2)
  context.scaleBy(x: scale, y: -scale)
  context.addPath(markPath())
  context.setStrokeColor(rgb(0xF3EFEA))
  context.setLineWidth(lineWidth)
  context.setLineCap(.round)
  context.setLineJoin(.round)
  context.strokePath()
  context.restoreGState()

  return context.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) throws {
  guard
    let destination = CGImageDestinationCreateWithURL(
      url as CFURL, UTType.png.identifier as CFString, 1, nil)
  else { throw CocoaError(.fileWriteUnknown) }

  CGImageDestinationAddImage(destination, image, nil)
  guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
}

let arguments = CommandLine.arguments
guard arguments.count == 2 else {
  FileHandle.standardError.write(Data("usage: IconGenerator <dir>.iconset\n".utf8))
  exit(2)
}

let iconset = URL(fileURLWithPath: arguments[1], isDirectory: true)

do {
  try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
  for (name, pixels) in iconSizes {
    try writePNG(drawIcon(pixels: pixels), to: iconset.appendingPathComponent("\(name).png"))
  }
} catch {
  FileHandle.standardError.write(Data("IconGenerator: \(error)\n".utf8))
  exit(1)
}
