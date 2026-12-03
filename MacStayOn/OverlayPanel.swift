import AppKit

/// A borderless panel for anything that must be seen on whichever desktop is
/// on screen: every Space, including on top of another app's full-screen window.
///
/// macOS only does that for a non-activating panel. A plain `NSWindow` with the
/// very same collection behavior is kept on the app's own desktop: with a
/// full-screen app in front, the lid-closing flash and the dark screen cover
/// were drawn on Desktop 1, where nobody was looking (fixed in 1.5.11). The
/// pull chain always used a panel like this one and was never affected, so
/// all three now share it.
class OverlayPanel: NSPanel {
    /// Non-activating is the part macOS needs before it will put a window on
    /// another app's full-screen desktop.
    static let style: NSWindow.StyleMask = [.borderless, .nonactivatingPanel]

    /// Every Space, over full-screen apps, unmoved by Mission Control, and
    /// left out of the window cycle.
    static let everyDesktop: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle,
    ]

    init(level: NSWindow.Level) {
        super.init(
            contentRect: .zero,
            styleMask: Self.style,
            backing: .buffered,
            defer: false
        )
        self.level = level
        isReleasedWhenClosed = false
        // A panel hides when its app is not the active one unless told otherwise,
        // and these show while the user is working in some other app.
        hidesOnDeactivate = false
        isMovable = false
        animationBehavior = .none
        hasShadow = false
        collectionBehavior = Self.everyDesktop
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// AppKit would push a panel that reaches the top of the screen down below
    /// the menu bar; these cover it or run up behind it.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    /// Covers `screen` exactly. In global coordinates, so it lands on the right
    /// display whichever one that is.
    func cover(_ screen: NSScreen) {
        setFrame(screen.frame, display: false)
    }
}
