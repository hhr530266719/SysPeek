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
    /// Created on demand and torn down again when the popover closes. SwiftUI's
    /// AttributeGraph, display lists and the popover's CoreAnimation/IOSurface
    /// backing store add ~80 MB while the panel is open; keeping the hosting
    /// controller alive after the first open left ~50 MB resident instead of
    /// the ~22 MB fresh-launch baseline.
    private var popover: NSPopover?
    private var hosting: NSHostingController<PopoverView>?
    private var lastClose = Date.distantPast
    private let titleFont = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)

    override init() {
        model = MonitorModel()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "speedometer", accessibilityDescription: "SysPeek")
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.setAccessibilityLabel("SysPeek")
        }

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
        if let popover, popover.isShown {
            popover.performClose(sender)
            return
        }
        // Clicking the status item while the transient popover is open makes
        // AppKit close the popover on mouse-down; by the time the action fires
        // it already reads as closed. Don't immediately reopen in that case.
        if Date().timeIntervalSince(lastClose) < 0.25 { return }
        guard let button = statusItem.button else { return }

        let hosting = NSHostingController(rootView: PopoverView(model: model))
        // Size the popover explicitly when it opens instead of letting
        // NSHostingController propagate a new preferredContentSize on every
        // tick. The layout is stable while the popover is visible, and this
        // keeps AppKit from re-running its window-resize path once a second.
        hosting.sizingOptions = []

        let popover = NSPopover()
        popover.contentViewController = hosting
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self

        // Publish these before showing: the delegate callbacks and any layout
        // pass during the first frame read them.
        self.hosting = hosting
        self.popover = popover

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

        // Don't tear the popover down from inside its own delegate callback;
        // do it on the next run-loop turn so AppKit is done with the window.
        let closing = notification.object as? NSPopover ?? popover
        DispatchQueue.main.async { [weak self] in
            guard let self, self.popover === closing else { return }
            self.popover?.delegate = nil
            self.popover?.contentViewController = nil
            self.popover = nil
            self.hosting = nil
        }
    }
}
