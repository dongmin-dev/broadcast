import AppKit

enum StatusItemRenderer {
    static let symbolName = "dot.radiowaves.left.and.right"
    static let horizontalPadding: CGFloat = 5
    static let symbolTextSpacing: CGFloat = 4
    static let cornerRadius: CGFloat = 4
    static let verticalInset: CGFloat = 2

    static func font() -> NSFont {
        let size = NSFont.menuBarFont(ofSize: 0).pointSize
        return NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
    }

    static func symbolImage(color: NSColor) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: font().pointSize, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        return NSImage(systemSymbolName: symbolName, accessibilityDescription: "Broadcast")?
            .withSymbolConfiguration(config)
    }

    static func textSize(_ text: String) -> CGSize {
        (text as NSString).size(withAttributes: [.font: font()])
    }

    static func size(for text: String?, height: CGFloat) -> CGSize {
        let symbolWidth = symbolImage(color: .black)?.size.width ?? height
        var width = horizontalPadding * 2 + symbolWidth
        if let text, !text.isEmpty {
            width += symbolTextSpacing + ceil(textSize(text).width)
        }
        return CGSize(width: ceil(width), height: height)
    }

    static func image(for display: StatusItemDisplay, redOn: Bool = true, height: CGFloat) -> NSImage {
        let text = display.text
        let red = display.flash != .none && redOn
        let slashed = display.indicator.isSuppressed
        let size = size(for: text, height: height)

        let image = NSImage(size: size, flipped: false) { rect in
            let contentColor: NSColor = red ? .white : .black

            if red {
                let background = NSBezierPath(
                    roundedRect: rect.insetBy(dx: 0, dy: verticalInset),
                    xRadius: cornerRadius, yRadius: cornerRadius
                )
                NSColor.systemRed.setFill()
                background.fill()
            }

            var x = horizontalPadding
            if let symbol = symbolImage(color: contentColor) {
                let y = (rect.height - symbol.size.height) / 2
                let symbolRect = CGRect(x: x, y: y, width: symbol.size.width, height: symbol.size.height)
                if slashed {
                    drawSlashed(symbol, in: symbolRect, color: contentColor)
                } else {
                    symbol.draw(in: symbolRect)
                }
                x += symbol.size.width
            }
            if let text, !text.isEmpty {
                x += symbolTextSpacing
                let attributes: [NSAttributedString.Key: Any] = [.font: font(), .foregroundColor: contentColor]
                let y = (rect.height - textSize(text).height) / 2
                (text as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: attributes)
            }
            return true
        }
        image.isTemplate = !red
        image.accessibilityDescription = display.accessibilityLabel
        return image
    }

    // SF Symbols has no dot.radiowaves.left.and.right.slash.
    private static func drawSlashed(_ symbol: NSImage, in rect: CGRect, color: NSColor) {
        guard let context = NSGraphicsContext.current else { return }
        drawWithoutAffectingBackground(context.cgContext) {
            symbol.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 0.85)
            let inset = rect.insetBy(dx: rect.width * 0.08, dy: 0)
            let slash = NSBezierPath()
            slash.move(to: CGPoint(x: inset.minX, y: inset.maxY))
            slash.line(to: CGPoint(x: inset.maxX, y: inset.minY))
            slash.lineCapStyle = .round
            context.compositingOperation = .clear
            slash.lineWidth = 3.5
            slash.stroke()
            context.compositingOperation = .sourceOver
            color.setStroke()
            slash.lineWidth = 1.5
            slash.stroke()
        }
    }

    private static func drawWithoutAffectingBackground(_ context: CGContext, _ draw: () -> Void) {
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        draw()
        context.endTransparencyLayer()
    }
}
