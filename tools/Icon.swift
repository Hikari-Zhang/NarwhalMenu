import AppKit
@main enum Icon {
    static func main() throws {
        for p in [16,32,128,256,512] {
            for scale in 1...2 {
                let n = p * scale
                let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8,
                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                Mark.image(CGFloat(n)).draw(in: NSRect(x: 0, y: 0, width: n, height: n))
                NSGraphicsContext.restoreGraphicsState()
                let suffix = scale == 2 ? "@2x" : ""
                let path = CommandLine.arguments[1] + "/icon_\(p)x\(p)\(suffix).png"
                try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
            }
        }
    }
}
