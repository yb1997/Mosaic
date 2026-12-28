import AppKit
import ImageIO
import UniformTypeIdentifiers

/// A plain color used as a wallpaper. It's stored as an ordinary PNG the size
/// of the screen, so everything that handles images (scaling, fades, profiles,
/// copying to other screens) works for it unchanged, and the same color picked
/// twice for a screen is stored once.
enum SolidColor {
    struct Preset: Identifiable {
        let name: String
        let color: NSColor
        var id: String { name }
    }

    static let presets: [Preset] = [
        Preset(name: "Black", color: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)),
        Preset(name: "Graphite", color: NSColor(srgbRed: 0.18, green: 0.18, blue: 0.20, alpha: 1)),
        Preset(name: "Gray", color: NSColor(srgbRed: 0.50, green: 0.50, blue: 0.52, alpha: 1)),
        Preset(name: "Silver", color: NSColor(srgbRed: 0.80, green: 0.80, blue: 0.82, alpha: 1)),
        Preset(name: "White", color: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)),
        Preset(name: "Navy", color: NSColor(srgbRed: 0.07, green: 0.13, blue: 0.29, alpha: 1)),
        Preset(name: "Blue", color: NSColor(srgbRed: 0.11, green: 0.38, blue: 0.75, alpha: 1)),
        Preset(name: "Teal", color: NSColor(srgbRed: 0.05, green: 0.42, blue: 0.45, alpha: 1)),
        Preset(name: "Green", color: NSColor(srgbRed: 0.16, green: 0.45, blue: 0.25, alpha: 1)),
        Preset(name: "Plum", color: NSColor(srgbRed: 0.33, green: 0.16, blue: 0.38, alpha: 1)),
        Preset(name: "Rose", color: NSColor(srgbRed: 0.75, green: 0.33, blue: 0.42, alpha: 1)),
        Preset(name: "Sand", color: NSColor(srgbRed: 0.84, green: 0.76, blue: 0.62, alpha: 1)),
    ]

    /// The color as 8-bit sRGB components, so equal colors give identical files.
    static func components(of color: NSColor) -> (red: UInt8, green: UInt8, blue: UInt8) {
        let rgb = color.usingColorSpace(.sRGB) ?? NSColor.black
        func byte(_ value: CGFloat) -> UInt8 { UInt8((min(max(value, 0), 1) * 255).rounded()) }
        return (byte(rgb.redComponent), byte(rgb.greenComponent), byte(rgb.blueComponent))
    }

    /// Writes an opaque PNG of `color` at `pixels` (at least 1×1).
    nonisolated static func writePNG(red: UInt8, green: UInt8, blue: UInt8, pixels: CGSize, to url: URL) throws {
        let width = max(1, Int(pixels.width.rounded()))
        let height = max(1, Int(pixels.height.rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw CocoaError(.fileWriteUnknown) }
        context.setFillColor(CGColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255,
                                     blue: CGFloat(blue) / 255, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// A small round swatch for menus.
    static func swatch(_ color: NSColor, size: CGFloat = 14) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let path = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
            color.setFill()
            path.fill()
            NSColor.separatorColor.setStroke()
            path.lineWidth = 1
            path.stroke()
            return true
        }
        image.isTemplate = false
        return image
    }
}
