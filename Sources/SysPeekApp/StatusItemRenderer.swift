import AppKit

/// Draws the menu bar label as a template image so it adapts to light and
/// dark menu bars.
///
/// Two labelled rows sit on the left, a thin divider separates them from the
/// network (top) and disk (bottom) rows on the right:
///
///     speedometer   CPU 14 │ ↓ 2.2M ↑ 77K
///                   MEM 72 │ R 3.3M W 12K
///
/// Typography: smaller 9 pt labels and 10 pt symbols frame 11 pt monospaced
/// numbers, all sharing row baselines. Every column has a fixed width derived
/// from templates (`CPU`/`MEM`, `000`, four-character rates), so the status
/// item keeps one constant width as readings change.
struct StatusItemRenderer {
    let labelFont: NSFont
    let valueFont: NSFont
    let symbolFont: NSFont

    init(
        labelFont: NSFont = .systemFont(ofSize: 9, weight: .medium),
        valueFont: NSFont = .monospacedSystemFont(ofSize: 11, weight: .medium),
        symbolFont: NSFont = .systemFont(ofSize: 10, weight: .medium)
    ) {
        self.labelFont = labelFont
        self.valueFont = valueFont
        self.symbolFont = symbolFont
    }

    private let iconWidth: CGFloat = 14
    private let iconGap: CGFloat = 3
    private let labelGap: CGFloat = 2.5
    private let symbolGap: CGFloat = 1.5
    private let pairGap: CGFloat = 4
    private let dividerGap: CGFloat = 4.5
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
        let labelCellWidth = ["CPU", "MEM"].map { measure($0, font: labelFont) }.max() ?? 20
        let valueCellWidth = measure("000", font: valueFont)
        let leftWidth = labelCellWidth + labelGap + valueCellWidth
        let symbolCellWidth = ["↓", "↑", "R", "W"].map { measure($0, font: symbolFont) }.max() ?? 8
        var rateFieldWidth: CGFloat = 0
        for unit in ["B", "K", "M", "G", "T"] {
            for template in ["0.0" + unit, "000" + unit] {
                rateFieldWidth = max(rateFieldWidth, measure(template, font: valueFont))
            }
        }
        let pairWidth = symbolCellWidth + symbolGap + rateFieldWidth
        let rightWidth = pairWidth * 2 + pairGap
        let dividerSpan = dividerGap * 2 + 1
        let width = pad + iconWidth + iconGap + leftWidth + dividerSpan + rightWidth + pad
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
        let labelFont = self.labelFont
        let valueFont = self.valueFont
        let symbolFont = self.symbolFont
        let rowBaselines = rowBaselines()

        func drawText(_ text: String, font: NSFont, x: CGFloat, baseline: CGFloat) {
            let originY = baseline - font.ascender
            NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.black])
                .draw(at: NSPoint(x: snapHalf(x), y: snapHalf(originY)))
        }

        let image = NSImage(size: NSSize(width: layout.width, height: height), flipped: true) { rect in
            NSColor.clear.setFill()
            rect.fill()
            if let base = NSImage(systemSymbolName: "speedometer", accessibilityDescription: nil) {
                let configuration = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
                let symbol = base.withSymbolConfiguration(configuration) ?? base
                let symbolRect = NSRect(x: pad, y: (height - 14) / 2, width: iconWidth, height: 14)
                symbol.draw(in: symbolRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }

            let leftX = pad + iconWidth + iconGap
            let valueX = leftX + layout.labelCellWidth + labelGap
            drawText("CPU", font: labelFont, x: leftX, baseline: rowBaselines.first)
            drawText(cpuText, font: valueFont, x: valueX, baseline: rowBaselines.first)
            drawText("MEM", font: labelFont, x: leftX, baseline: rowBaselines.second)
            drawText(memoryText, font: valueFont, x: valueX, baseline: rowBaselines.second)

            // Subtle separator between the CPU/MEM group and network/disk.
            let dividerX = snapHalf(leftX + layout.leftWidth + dividerGap)
            NSColor.black.withAlphaComponent(0.25).setFill()
            NSRect(x: dividerX, y: 4, width: 1, height: 14).fill()

            let rightX = leftX + layout.leftWidth + dividerGap * 2 + 1
            let pairWidth = layout.symbolCellWidth + symbolGap + layout.rateFieldWidth

            func drawPair(symbol: String, value: String, index: Int, y: CGFloat) {
                let px = rightX + CGFloat(index) * (pairWidth + pairGap)
                drawText(symbol, font: symbolFont, x: px + (layout.symbolCellWidth - measure(symbol, font: symbolFont)) / 2, baseline: y)
                drawText(value, font: valueFont, x: px + layout.symbolCellWidth + symbolGap, baseline: y)
            }
            drawPair(symbol: down.symbol, value: down.value, index: 0, y: rowBaselines.first)
            drawPair(symbol: up.symbol, value: up.value, index: 1, y: rowBaselines.first)
            drawPair(symbol: read.symbol, value: read.value, index: 0, y: rowBaselines.second)
            drawPair(symbol: write.symbol, value: write.value, index: 1, y: rowBaselines.second)
            return true
        }
        image.isTemplate = true
        return image
    }

    /// Baseline positions for the two rows, centred by cap-height so both
    /// groups balance within the 22 pt status item.
    private func rowBaselines() -> (first: CGFloat, second: CGFloat) {
        let cap = valueFont.capHeight
        let available = height - 2 * cap
        let margin = available * 0.22
        return (first: margin + cap, second: height - margin)
    }

    private func snapHalf(_ value: CGFloat) -> CGFloat {
        (value * 2).rounded() / 2
    }

    private func splitToken(_ token: String?, fallback: String) -> (symbol: String, value: String) {
        guard let token, let first = token.first else { return (fallback, "0") }
        return (String(first), String(token.dropFirst()))
    }

    private func measure(_ text: String, font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }
}
