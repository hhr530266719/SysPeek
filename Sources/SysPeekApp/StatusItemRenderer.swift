import AppKit

/// Draws the menu bar label as a template image so it adapts to light and
/// dark menu bars.
///
/// The layout is two columns:
///
///     speedometer   14/ 72    ↓2.2M ↑77K
///                             R3.3M W12K
///
/// CPU/memory sits vertically centred on the left; network and disk are two
/// symmetric rows on the right. Every field has a fixed width derived from the
/// widest possible value (`100` for CPU/memory, four characters for rates).
/// The right column uses a monospaced font so all four-character rates (and
/// the symbol cells) have the same advance, and values are left-aligned in
/// their cells. The status item therefore keeps one constant width: digits
/// never push neighbouring items around as readings change.
struct StatusItemRenderer {
    static let leftFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
    static let rightFont = NSFont.monospacedSystemFont(ofSize: 9, weight: .regular)

    private let iconWidth: CGFloat = 14
    private let iconGap: CGFloat = 3
    private let columnGap: CGFloat = 5
    private let pairGap: CGFloat = 4
    private let pad: CGFloat = 3
    private let height: CGFloat = 22

    /// Fixed field geometry. Every value is derived from font metrics and
    /// templates, never from the current readings.
    private struct Layout {
        let leftFieldWidth: CGFloat
        let slashWidth: CGFloat
        let leftWidth: CGFloat
        let symbolCellWidth: CGFloat
        let rateFieldWidth: CGFloat
        let rightWidth: CGFloat
        let width: CGFloat
    }

    private var layout: Layout {
        let leftFieldWidth = measure("100", font: Self.leftFont)
        let slashWidth = measure("/", font: Self.leftFont)
        let leftWidth = leftFieldWidth * 2 + slashWidth
        let symbolCellWidth = ["↓", "↑", "R", "W"]
            .map { measure($0, font: Self.rightFont) }
            .max() ?? 8
        var rateFieldWidth: CGFloat = 0
        for unit in ["B", "K", "M", "G", "T"] {
            for template in ["0.0" + unit, "000" + unit] {
                rateFieldWidth = max(rateFieldWidth, measure(template, font: Self.rightFont))
            }
        }
        let rightWidth = (symbolCellWidth + rateFieldWidth) * 2 + pairGap
        let width = pad + iconWidth + iconGap + leftWidth + columnGap + rightWidth + pad
        return Layout(
            leftFieldWidth: leftFieldWidth,
            slashWidth: slashWidth,
            leftWidth: leftWidth,
            symbolCellWidth: symbolCellWidth,
            rateFieldWidth: rateFieldWidth,
            rightWidth: rightWidth,
            width: width
        )
    }

    /// The image width for any input. It depends only on the fonts and the
    /// field templates, never on the current readings.
    var imageWidth: CGFloat { layout.width }

    /// Splits `MonitorModel`'s three-line title into its parts.
    static func split(_ title: String) -> (cpuMemory: String, network: String, disk: String) {
        let lines = title.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        return (
            cpuMemory: lines.count > 0 ? lines[0] : "",
            network: lines.count > 1 ? lines[1] : "",
            disk: lines.count > 2 ? lines[2] : ""
        )
    }

    func image(cpuMemory: String, network: String, disk: String) -> NSImage {
        let leftParts = cpuMemory.split(separator: "/", maxSplits: 1).map(String.init)
        let cpuText = leftParts.first ?? ""
        let memoryText = leftParts.count > 1 ? leftParts[1] : ""

        let networkParts = network.split(separator: " ").map(String.init)
        let down = splitToken(networkParts.first, fallback: "↓")
        let up = splitToken(networkParts.count > 1 ? networkParts[1] : nil, fallback: "↑")
        let diskParts = disk.split(separator: " ").map(String.init)
        let read = splitToken(diskParts.first, fallback: "R")
        let write = splitToken(diskParts.count > 1 ? diskParts[1] : nil, fallback: "W")

        let layout = layout
        let leftFont = Self.leftFont
        let rightFont = Self.rightFont
        let leftAttributes: [NSAttributedString.Key: Any] = [
            .font: leftFont,
            .foregroundColor: NSColor.black,
        ]
        let rightAttributes: [NSAttributedString.Key: Any] = [
            .font: rightFont,
            .foregroundColor: NSColor.black,
        ]

        func drawRightAligned(_ text: String, x: CGFloat, width: CGFloat, y: CGFloat, attributes: [NSAttributedString.Key: Any], font: NSFont) {
            let textWidth = measure(text, font: font)
            NSAttributedString(string: text, attributes: attributes)
                .draw(at: NSPoint(x: x + width - textWidth, y: y))
        }

        func drawLeftAligned(_ text: String, x: CGFloat, y: CGFloat, attributes: [NSAttributedString.Key: Any]) {
            NSAttributedString(string: text, attributes: attributes)
                .draw(at: NSPoint(x: x, y: y))
        }

        func drawCentered(_ text: String, x: CGFloat, width: CGFloat, y: CGFloat, attributes: [NSAttributedString.Key: Any], font: NSFont) {
            let textWidth = measure(text, font: font)
            NSAttributedString(string: text, attributes: attributes)
                .draw(at: NSPoint(x: x + (width - textWidth) / 2, y: y))
        }

        let image = NSImage(size: NSSize(width: layout.width, height: height), flipped: true) { rect in
            NSColor.clear.setFill()
            rect.fill()
            if let base = NSImage(systemSymbolName: "speedometer", accessibilityDescription: nil) {
                let configuration = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
                let symbol = base.withSymbolConfiguration(configuration) ?? base
                let symbolRect = NSRect(x: pad, y: (height - 14) / 2, width: iconWidth, height: 14)
                symbol.draw(in: symbolRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }

            let leftX = pad + iconWidth + iconGap
            drawRightAligned(cpuText, x: leftX, width: layout.leftFieldWidth, y: 4.5, attributes: leftAttributes, font: leftFont)
            let slashX = leftX + layout.leftFieldWidth
            drawCentered("/", x: slashX, width: layout.slashWidth, y: 4.5, attributes: leftAttributes, font: leftFont)
            let memoryX = slashX + layout.slashWidth
            drawRightAligned(memoryText, x: memoryX, width: layout.leftFieldWidth, y: 4.5, attributes: leftAttributes, font: leftFont)

            let rightX = leftX + layout.leftWidth + columnGap
            let secondSymbolX = rightX + layout.symbolCellWidth + layout.rateFieldWidth + pairGap

            func drawRow(symbol1: String, value1: String, symbol2: String, value2: String, y: CGFloat) {
                drawCentered(symbol1, x: rightX, width: layout.symbolCellWidth, y: y, attributes: rightAttributes, font: rightFont)
                drawLeftAligned(value1, x: rightX + layout.symbolCellWidth, y: y, attributes: rightAttributes)
                drawCentered(symbol2, x: secondSymbolX, width: layout.symbolCellWidth, y: y, attributes: rightAttributes, font: rightFont)
                drawLeftAligned(value2, x: secondSymbolX + layout.symbolCellWidth, y: y, attributes: rightAttributes)
            }
            drawRow(symbol1: down.symbol, value1: down.value, symbol2: up.symbol, value2: up.value, y: 0.5)
            drawRow(symbol1: read.symbol, value1: read.value, symbol2: write.symbol, value2: write.value, y: 11.5)
            return true
        }
        image.isTemplate = true
        return image
    }

    private func splitToken(_ token: String?, fallback: String) -> (symbol: String, value: String) {
        guard let token, let first = token.first else { return (fallback, "0") }
        return (String(first), String(token.dropFirst()))
    }

    private func measure(_ text: String, font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }
}
