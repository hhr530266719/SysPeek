import AppKit
import SwiftUI

/// Menu bar entry point.
///
/// The status item is managed directly with AppKit instead of SwiftUI's
/// `MenuBarExtra`. The label then lives in a plain `NSStatusItem` button that is
/// only touched when its text changes, and the popover's SwiftUI tree is driven
/// by `MonitorModel` without the `App` scene re-evaluating on every tick.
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
        statusBar = StatusBarController()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

@MainActor
final class StatusBarController: NSObject, NSPopoverDelegate {
    private let model: MonitorModel
    private let statusItem: NSStatusItem
    private let popover: NSPopover
    private let hosting: NSHostingController<PopoverView>
    private var lastClose = Date.distantPast
    private let titleFont = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)

    override init() {
        model = MonitorModel()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        popover = NSPopover()
        hosting = NSHostingController(rootView: PopoverView(model: model))
        super.init()

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "speedometer", accessibilityDescription: "SysPeek")
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.setAccessibilityLabel("SysPeek")
        }

        popover.contentViewController = hosting
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        // Size the popover explicitly when it opens instead of letting
        // NSHostingController propagate a new preferredContentSize on every
        // tick. The layout is stable while the popover is visible, and this
        // keeps AppKit from re-running its window-resize path once a second.
        hosting.sizingOptions = []

        model.onMenuBarTitleChange = { [weak self] title in
            self?.applyTitle(title)
        }
        applyTitle(model.menuBarTitle)
    }

    private func applyTitle(_ title: String) {
        statusItem.button?.attributedTitle = NSAttributedString(
            string: title,
            attributes: [.font: titleFont]
        )
    }

    @objc private func togglePopover(_ sender: Any?) {
        if popover.isShown {
            popover.performClose(sender)
            return
        }
        // Clicking the status item while the transient popover is open makes
        // AppKit close the popover on mouse-down; by the time the action fires
        // it already reads as closed. Don't immediately reopen in that case.
        if Date().timeIntervalSince(lastClose) < 0.25 { return }
        guard let button = statusItem.button else { return }
        // Switch the engine to full sampling and publish one pass before the
        // popover appears, then fit the content once. Later ticks keep the same
        // structure, so there is no need to resize on every update.
        model.setExpanded(true)
        let fit = hosting.sizeThatFits(in: NSSize(width: 380, height: CGFloat.greatestFiniteMagnitude))
        popover.contentSize = NSSize(width: 380, height: ceil(fit.height))
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    func popoverDidShow(_ notification: Notification) {
        model.setExpanded(true)
    }

    func popoverDidClose(_ notification: Notification) {
        lastClose = Date()
        model.setExpanded(false)
    }
}
