import AppKit

/// Menu bar entry point.
///
/// The status item and popover are managed directly with AppKit. The popover
/// content is a single custom-drawn `NSView`, so the app does not link or
/// initialize SwiftUI at all.
@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusBar: StatusBarController?

    static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        // Belt and braces: the bundled Info.plist sets LSUIElement, but this
        // also keeps a `swift run` invocation out of the Dock.
        application.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) {
            application.run()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Finder / LaunchServices picks up CFBundleIconFile from the bundle.
        // Don't eagerly load the 1024 px icon into NSApplication: that alone
        // adds ~8 MB to the fresh-launch footprint for an LSUIElement app.
        statusBar = StatusBarController()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

/// Borderless non-activating panel used instead of `NSPopover`.
///
/// `NSPopover`'s vibrancy/backdrop window pulls in tens of megabytes of
/// IOSurface and window-server graphics buffers. A plain transparent panel
/// with a shadow has one backing store, and the rounded background is drawn by
/// `PopoverView` itself.
@MainActor
final class PopoverPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class StatusBarController: NSObject {
    private let model: MonitorModel
    private let statusItem: NSStatusItem
    private var panel: PopoverPanel?
    private var hosting: PopoverViewController?
    private var lastClose = Date.distantPast
    private var eventMonitor: Any?
    private var keyMonitor: Any?
    // 11 pt instead of the 13 pt system size trims the status item width by
    // another ~15% while staying legible for monospaced digits.
    // Two stacked 9 pt lines fit in the 22 pt status item while making the
    // whole item ~129 pt wide instead of ~220 pt.
    private let titleFont = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular)

    override init() {
        model = MonitorModel()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "speedometer", accessibilityDescription: "SysPeek")
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.setAccessibilityLabel("SysPeek")
            button.toolTip = "第一行：CPU/内存 · 网络 ↓下行 ↑上行\n第二行：磁盘 R读 W写"
        }

        model.onMenuBarTitleChange = { [weak self] title in
            self?.applyTitle(title)
        }
        applyTitle(model.menuBarTitle)
    }

    private func applyTitle(_ title: String) {
        let lines = title.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let line1 = lines.first ?? title
        let line2 = lines.count > 1 ? lines[1] : ""
        guard let button = statusItem.button else { return }
        button.image = makeStatusImage(line1: line1, line2: line2)
        button.imagePosition = .imageOnly
        button.title = ""
        button.setAccessibilityValue([line1, line2].filter { !$0.isEmpty }.joined(separator: "  "))
    }

    /// Draws the compact two-row menu-bar label (plus the speedometer glyph)
    /// as a template NSImage so it adapts to light/dark menu bars.
    private func makeStatusImage(line1: String, line2: String) -> NSImage {
        let textWidth = max(measureStatusText(line1), measureStatusText(line2))
        let iconWidth: CGFloat = 14
        let gap: CGFloat = 3
        let pad: CGFloat = 3
        let height: CGFloat = 22
        let width = pad * 2 + iconWidth + gap + textWidth
        let attributes: [NSAttributedString.Key: Any] = [
            .font: titleFont,
            .foregroundColor: NSColor.black,
        ]

        let image = NSImage(size: NSSize(width: width, height: height), flipped: true) { rect in
            NSColor.clear.setFill()
            rect.fill()
            if let base = NSImage(systemSymbolName: "speedometer", accessibilityDescription: nil) {
                let configuration = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
                let symbol = base.withSymbolConfiguration(configuration) ?? base
                let symbolRect = NSRect(x: pad, y: (height - 14) / 2, width: iconWidth, height: 14)
                symbol.draw(in: symbolRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            let textX = pad + iconWidth + gap
            NSAttributedString(string: line1, attributes: attributes).draw(at: NSPoint(x: textX, y: 0))
            if !line2.isEmpty {
                NSAttributedString(string: line2, attributes: attributes).draw(at: NSPoint(x: textX, y: 11))
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    private func measureStatusText(_ text: String) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: titleFont]).width)
    }

    @objc private func togglePopover(_ sender: Any?) {
        if let panel, panel.isVisible {
            closePopover()
            return
        }
        // Clicking the status item while the panel is open makes it resign
        // key/visibility on mouse-down; by the time the action fires it already
        // reads as closed. Don't immediately reopen in that case.
        if Date().timeIntervalSince(lastClose) < 0.25 { return }
        guard let button = statusItem.button else { return }

        let hosting = PopoverViewController(model: model)
        let content = hosting.content
        content.onPreferredHeightChange = { [weak self] height in
            self?.resizePanel(toHeight: height)
        }

        let size = content.preferredSize
        // Deliberately no `.nonactivatingPanel`: on macOS 27 that style makes a
        // live-updating panel fall onto a separate GPU composition path that
        // adds ~50 MB of IOSurface/graphics buffers. A normal borderless panel
        // is key-capable via PopoverPanel and stays at ~26 MB while open.
        let panel = PopoverPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovable = false
        panel.isMovableByWindowBackground = false
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        // Do not set hidesOnDeactivate = false: on macOS 27 that makes a
        // borderless panel switch to a GPU-backed composition path (+50 MB of
        // IOSurface/owned graphics buffers). The panel still closes via the
        // didResignActive observer below, and the default hide-on-deactivate
        // is consistent with that.
        panel.animationBehavior = .none
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.contentViewController = hosting

        self.hosting = hosting
        self.panel = panel

        // Switch the engine to full sampling and publish one pass before the
        // panel appears, then size it once to the measured content height.
        model.setExpanded(true)
        let finalSize = content.preferredSize
        panel.setContentSize(finalSize)
        positionPanel(panel, size: finalSize)

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        // Status item clicks can race with the app activation; the panel is
        // already on screen by now, so make sure it actually becomes key.
        DispatchQueue.main.async { [weak self, weak panel] in
            guard let self, let panel, self.panel === panel, panel.isVisible else { return }
            panel.makeKey()
        }
        installMonitors()
    }

    private func positionPanel(_ panel: NSPanel, size: NSSize? = nil) {
        let width = size?.width ?? panel.frame.width
        let height = size?.height ?? panel.frame.height
        guard let button = statusItem.button,
              let buttonWindow = button.window,
              let screen = buttonWindow.screen ?? NSScreen.main
        else { return }
        let buttonRect = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = screen.visibleFrame
        var x = buttonRect.midX - width / 2
        x = min(max(x, visible.minX + 8), visible.maxX - width - 8)
        let y = buttonRect.minY - height - 6
        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }

    private func resizePanel(toHeight height: CGFloat) {
        guard let panel, panel.isVisible else { return }
        let size = NSSize(width: PopoverView.preferredWidth, height: ceil(height))
        if abs(panel.frame.height - size.height) > 0.5 || abs(panel.frame.width - size.width) > 0.5 {
            panel.setContentSize(size)
            positionPanel(panel, size: size)
        }
    }

    private func installMonitors() {
        removeMonitors()
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.closePopover()
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                self?.closePopover()
                return nil
            }
            return event
        }
    }

    private func removeMonitors() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    private func closePopover() {
        guard let panel, panel.isVisible else { return }
        lastClose = Date()
        panel.orderOut(nil)
        model.setExpanded(false)
        removeMonitors()

        let closing = panel
        DispatchQueue.main.async { [weak self] in
            guard let self, self.panel === closing else { return }
            self.hosting?.content.onPreferredHeightChange = nil
            closing.contentViewController = nil
            self.panel = nil
            self.hosting = nil
        }
    }
}
