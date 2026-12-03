import AppKit

/// Full-screen black cover while Stay Awake keeps the Mac running.
/// Does **not** allow display sleep — overlays only. Key or click dismisses.
/// On every display and whichever desktop is showing, full-screen apps included (`OverlayPanel`).
enum DisplayDarkenOverlay {
    /// Above the lid-closing flash.
    static let level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 2)
    private static var windows: [NSWindow] = []
    private static var localMonitor: Any?
    private static var globalMonitor: Any?
    private static var isActive = false
    private static var onDismiss: (() -> Void)?

    static var isDarkened: Bool { isActive }

    /// Paint black over all displays immediately. `onDismiss` runs once on key/click.
    static func activate(onDismiss: @escaping () -> Void) {
        if Thread.isMainThread {
            activateLocked(onDismiss: onDismiss)
        } else {
            DispatchQueue.main.async { activateLocked(onDismiss: onDismiss) }
        }
    }

    static func deactivate() {
        if Thread.isMainThread {
            deactivateLocked()
        } else {
            DispatchQueue.main.async(execute: deactivateLocked)
        }
    }

    private static func activateLocked(onDismiss: @escaping () -> Void) {
        self.onDismiss = onDismiss
        if isActive {
            // Already up — refresh screens (docked display change).
            tearDownWindows()
            buildWindows()
            return
        }
        isActive = true
        buildWindows()
        installMonitors()
    }

    private static func deactivateLocked() {
        guard isActive || !windows.isEmpty else { return }
        isActive = false
        removeMonitors()
        tearDownWindows()
        onDismiss = nil
    }

    private static func buildWindows() {
        var created: [DismissPanel] = []
        for screen in NSScreen.screens {
            let win = DismissPanel(level: level)
            win.cover(screen)
            win.isOpaque = true
            win.backgroundColor = .black
            win.ignoresMouseEvents = false
            win.acceptsMouseMovedEvents = true
            win.alphaValue = 1
            win.onDismissRequest = { requestDismiss() }
            win.orderFrontRegardless()
            win.makeKey()
            created.append(win)
        }
        windows = created
        // Ensure first window can receive key events.
        created.first?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private static func tearDownWindows() {
        for win in windows {
            win.orderOut(nil)
            win.close()
        }
        windows.removeAll()
    }

    private static func installMonitors() {
        removeMonitors()
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [
            .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
        ]) { event in
            requestDismiss()
            return nil
        }
        // Mouse works globally without Accessibility; keyDown may require trust — local covers our windows.
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [
            .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown,
        ]) { _ in
            requestDismiss()
        }
    }

    private static func removeMonitors() {
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
    }

    private static func requestDismiss() {
        guard isActive else { return }
        let callback = onDismiss
        deactivateLocked()
        callback?()
    }

    /// Black panel that dismisses on a click or a key. It takes keyboard focus
    /// without the app having to come forward.
    private final class DismissPanel: OverlayPanel {
        var onDismissRequest: (() -> Void)?

        override var canBecomeKey: Bool { true }

        override func mouseDown(with event: NSEvent) {
            onDismissRequest?()
        }

        override func keyDown(with event: NSEvent) {
            onDismissRequest?()
        }

        override func rightMouseDown(with event: NSEvent) {
            onDismissRequest?()
        }
    }
}
