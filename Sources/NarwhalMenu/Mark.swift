import AppKit

enum Mark {
    @MainActor static let normalStatus = image(21, template: true)
    @MainActor static let dimmedStatus = image(21, template: true, opacity: 0.45)

    static func image(_ size: CGFloat, template: Bool = false, opacity: CGFloat = 1) -> NSImage {
        let image = NSImage(size: .init(width: size, height: size), flipped: false) { _ in
            let inset: CGFloat = template ? 0 : 10
            let tx = NSAffineTransform()
            tx.scale(by: size / 100)
            tx.concat()
            if !template {
                let square = NSBezierPath(roundedRect: NSRect(x: inset, y: inset, width: 80, height: 80), xRadius: 19, yRadius: 19)
                NSGradient(starting: NSColor(srgbRed: 0.08, green: 0.80, blue: 0.78, alpha: 1),
                           ending: NSColor(srgbRed: 0.02, green: 0.32, blue: 0.66, alpha: 1))!.draw(in: square, angle: -65)
                let inner = NSAffineTransform()
                inner.translateX(by: 17, yBy: 17)
                inner.scale(by: 0.66)
                inner.concat()
            }
            let p = NSBezierPath()
            p.move(to: .init(x: 22, y: 43))
            p.curve(to: .init(x: 0, y: 56), controlPoint1: .init(x: 8, y: 41), controlPoint2: .init(x: 2, y: 46))
            p.curve(to: .init(x: 18, y: 52), controlPoint1: .init(x: 7, y: 57), controlPoint2: .init(x: 13, y: 56))
            p.curve(to: .init(x: 15, y: 72), controlPoint1: .init(x: 14, y: 60), controlPoint2: .init(x: 13, y: 66))
            p.curve(to: .init(x: 28, y: 49), controlPoint1: .init(x: 25, y: 68), controlPoint2: .init(x: 30, y: 61))
            p.curve(to: .init(x: 48, y: 62), controlPoint1: .init(x: 38, y: 41), controlPoint2: .init(x: 39, y: 54))
            p.curve(to: .init(x: 77, y: 67), controlPoint1: .init(x: 56, y: 70), controlPoint2: .init(x: 68, y: 72))
            p.line(to: .init(x: 99, y: 91))
            p.line(to: .init(x: 85, y: 61))
            p.curve(to: .init(x: 63, y: 18), controlPoint1: .init(x: 101, y: 45), controlPoint2: .init(x: 87, y: 21))
            p.curve(to: .init(x: 22, y: 43), controlPoint1: .init(x: 40, y: 14), controlPoint2: .init(x: 27, y: 29))
            p.close()
            p.appendOval(in: .init(x: 69, y: 44, width: 9, height: 9))
            p.windingRule = .evenOdd
            (template ? NSColor.black.withAlphaComponent(opacity) : NSColor.white).setFill()
            p.fill()
            if !template {
                let fin = NSBezierPath()
                fin.move(to: .init(x: 59, y: 37))
                fin.curve(to: .init(x: 38, y: 13), controlPoint1: .init(x: 59, y: 22), controlPoint2: .init(x: 49, y: 15))
                fin.curve(to: .init(x: 59, y: 37), controlPoint1: .init(x: 40, y: 28), controlPoint2: .init(x: 48, y: 37))
                NSColor(srgbRed: 0.57, green: 0.94, blue: 1, alpha: 1).setFill()
                fin.fill()
            }
            return true
        }
        image.isTemplate = template
        return image
    }
}
