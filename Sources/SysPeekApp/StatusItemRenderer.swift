import AppKit

/// Draws the menu bar label as a template image so it adapts to light and
/// dark menu bars.
///
/// Both sides are two aligned rows in one 10.5 pt medium SF Mono grid:
///
///     speedometer   CPU 14   ↓2.2M ↑77K
///                   MEM 72   R3.3M W12K
///
/// CPU and memory sit on the left with explicit labels, network (top) and
/// disk (bottom) on the right. Labels, values and symbols share baselines and
/// start at fixed x positions. Every field has a fixed width derived from the
/// widest possible value (`CPU`/`MEM` labels, `000` values, four-character
/// rates), so the status item keeps one constant width.
struct StatusItemRenderer {
    let font: NSFont

    init(font: NSFont = .monospacedSystemFont(ofSize: 10.5, weight: .medium)) {
        self.font = font
    }

    private let iconWidth: CGFloat = 14
    private let iconGap: CGFloat = 3
    private let columnGap: CGFloat = 5
    private let pairGap: CGFloat = 4
    private let labelGap: CGFloat = 3
    private let pad: CGFloat = 3
    private let height: CGFloat = 22

    /// Fixed field geometry. Every value is derived from font metrics and
    /// templates, never from the current readings.
    private struct Layout {
        let labelCellWidth: CGFloat
        let valueCellWidth: CGFloat
        let leftWidth: CGFloat
        let symbolCellWidth: CGFloat
        let rateFieldWidth: CGFloat
        let rightWidth: CGFloat
        let width: CGFloat
    }

    private var layout: Layout {
        let labelCellWidth = ["CPU", "MEM"].map { measure($0, font: font) }.max() ?? 20
        let valueCellWidth = measure("000", font: font)
        let leftWidth = labelCellWidth + labelGap + valueCellWidth
        let symbolCellWidth = ["↓", "↑", "R", "W"].map { measure($0, font: font) }.max() ?? 8
        var rateFieldWidth: CGFloat = 0
        for unit in ["B", "K", "M", "G", "T"] {
            for template in ["0.0" + unit, "000" + unit] {
                rateFieldWidth = max(rateFieldWidth, measure(template, font: font))
            }
        }
        let rightWidth = (symbolCellWidth + rateFieldWidth) * 2 + pairGap
        let width = pad + iconWidth + iconGap + leftWidth + columnGap + rightWidth + pad
        return Layout(
            labelCellWidth: labelCellWidth,
            valueCellWidth: valueCellWidth,
            leftWidth: leftWidth,
            symbolCellWidth: symbolCellWidth,
            rateFieldWidth: rateFieldWidth,
            rightWidth: rightWidth,
            width: width
        )
    }

    /// The image width for any input. It depends only on the font and the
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
        let font = self.font
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.black,
        ]

        // Draw origins are snapped to whole points so glyphs land on the
        // Retina pixel grid instead of being blurred by fractional offsets.
        func drawLeft(_ text: String, x: CGFloat, y: CGFloat) {
            NSAttributedString(string: text, attributes: attributes)
                .draw(at: NSPoint(x: x.rounded(), y: y))
        }

        func drawCentered(_ text: String, x: CGFloat, width: CGFloat, y: CGFloat) {
            let textWidth = measure(text, font: font)
            NSAttributedString(string: text, attributes: attributes)
                .draw(at: NSPoint(x: (x + (width - textWidth) / 2).rounded(), y: y))
        }

        let rowOrigins = rowOrigins()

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
            let valueX = leftX + layout.labelCellWidth + labelGap
            drawLeft("CPU", x: leftX, y: rowOrigins.first)
            drawLeft(cpuText, x: valueX, y: rowOrigins.first)
            drawLeft("MEM", x: leftX, y: rowOrigins.second)
            drawLeft(memoryText, x: valueX, y: rowOrigins.second)

            let rightX = leftX + layout.leftWidth + columnGap
            let secondSymbolX = rightX + layout.symbolCellWidth + layout.rateFieldWidth + pairGap

            func drawRow(symbol1: String, value1: String, symbol2: String, value2: String, y: CGFloat) {
                drawCentered(symbol1, x: rightX, width: layout.symbolCellWidth, y: y)
                drawLeft(value1, x: rightX + layout.symbolCellWidth, y: y)
                drawCentered(symbol2, x: secondSymbolX, width: layout.symbolCellWidth, y: y)
                drawLeft(value2, x: secondSymbolX + layout.symbolCellWidth, y: y)
            }
            drawRow(symbol1: down.symbol, value1: down.value, symbol2: up.symbol, value2: up.value, y: rowOrigins.first)
            drawRow(symbol1: read.symbol, value1: read.value, symbol2: write.symbol, value2: write.value, y: rowOrigins.second)
            return true
        }
        image.isTemplate = true
        return image
    }

    /// Draw origin y that centres a line's cap-height band on `centerY`.
    private func originY(centeringCapAt centerY: CGFloat) -> CGFloat {
        // Text drawn at origin y has its baseline at y + font.ascender.
        (centerY + font.capHeight / 2 - font.ascender).rounded()
    }

    /// Draw origins for the upper and lower rows, balanced so both columns
    /// are symmetric about the 22 pt status item and share baselines.
    private func rowOrigins() -> (first: CGFloat, second: CGFloat) {
        let cap = font.capHeight
        let available = height - 2 * cap
        let margin = available * 0.22
        return (
            first: originY(centeringCapAt: margin + cap / 2),
            second: originY(centeringCapAt: height - margin - cap / 2)
        )
    }

    private func splitToken(_ token: String?, fallback: String) -> (symbol: String, value: String) {
        guard let token, let first = token.first else { return (fallback, "0") }
        return (String(first), String(token.dropFirst()))
    }

    private func measure(_ text: String, font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }
}
