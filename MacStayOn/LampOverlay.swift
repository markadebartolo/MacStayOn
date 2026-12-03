import AppKit
import Combine
import SwiftUI

/// Plays the on/off confirmation. Split out so the On/Off logic in
/// `LampOverlayController` can be tested without windows.
protocol LampPresenting: AnyObject {
    /// Chain drops, gets a tug, the glow flickers on — then it all tucks away.
    func turnOn()
    /// Chain drops with the glow lit, gets a tug, the glow goes out — then it tucks away.
    func turnOff()
    /// Stop anything that is playing (the user switched the glow off).
    func hide()
}

/// A quick confirmation that Stay Awake really turned on or off — handy with
/// the keyboard shortcut, where there is no menu open to look at. A pull chain
/// drops from under the menu bar, gets a tug, and a warm glow comes on (or
/// goes out); then it tucks away. It is a signal only: nothing stays on
/// screen, there is nothing to click, and it makes no sound.
final class LampOverlayController: ObservableObject {
    static let showLampKey = "macStayOnShowLamp"

    @Published private(set) var showLamp: Bool

    private let presenter: LampPresenting
    private let defaults: UserDefaults
    private var isStayAwakeOn = false
    private var subscription: AnyCancellable?

    init(presenter: LampPresenting = LampWindowPresenter(), defaults: UserDefaults = .standard) {
        self.presenter = presenter
        self.defaults = defaults
        showLamp = defaults.object(forKey: Self.showLampKey) as? Bool ?? true
    }

    /// Follow Stay Awake. `isEnabled` only turns true once Turn On has fully
    /// succeeded, so the glow never confirms a canceled or failed attempt.
    func bind(isEnabled: AnyPublisher<Bool, Never>) {
        subscription = isEnabled
            .removeDuplicates()
            .sink { [weak self] on in self?.stayAwakeChanged(on) }
    }

    func setShowLamp(_ show: Bool) {
        guard show != showLamp else { return }
        showLamp = show
        defaults.set(show, forKey: Self.showLampKey)
        if !show {
            presenter.hide()
        }
    }

    private func stayAwakeChanged(_ on: Bool) {
        let wasOn = isStayAwakeOn
        isStayAwakeOn = on
        guard showLamp, on != wasOn else { return }
        if on {
            presenter.turnOn()
        } else {
            presenter.turnOff()
        }
    }
}

// MARK: - Window

/// A borderless, click-through panel at the top right of the screen that
/// floats above full-screen apps and follows every Space (`OverlayPanel`).
/// It is only on screen while a confirmation plays.
final class LampWindowPresenter: LampPresenting {
    /// How long the lit glow stays after turning on, before it tucks away.
    static let holdAfterOn: TimeInterval = 1.2
    /// How long the dark chain stays after turning off.
    static let holdAfterOff: TimeInterval = 0.35

    private let model = LampModel()
    private var geometry = LampGeometry(topInset: 30)
    private var panel: NSPanel?
    /// Bumped by every turnOn/turnOff/hide so steps from an older sequence never run.
    private var generation = 0
    private var screenObserver: NSObjectProtocol?
    private var desktopObserver: NSObjectProtocol?
    /// Set while the chain hangs there before it goes away: how long that wait
    /// is and what ends it.
    private var holding: (duration: TimeInterval, end: () -> Void)?
    /// Bumped each time the wait starts over, so the earlier wait ends nothing.
    private var holdSerial = 0

    init() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.panel?.isVisible == true else { return }
            self.layoutPanel()
        }
        desktopObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.activeDesktopChanged()
        }
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        if let desktopObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(desktopObserver)
        }
    }

    /// The user moved to another desktop (a swipe, a full-screen app) while the
    /// confirmation is up. The panel is on every desktop already, but the
    /// confirmation was timed for someone watching from the start and may be
    /// nearly over on arrival — typically a swipe right after Touch ID. Start
    /// the wait again so it gets its full time where the user now is.
    private func activeDesktopChanged() {
        guard panel?.isVisible == true, let holding else { return }
        panel?.orderFrontRegardless()
        hold(holding.duration, generation, then: holding.end)
    }

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    func turnOn() {
        let token = begin()
        if reduceMotion {
            fadeConfirmation(token, lit: true)
            return
        }
        dropChain(token) {
            self.pullChain(token) {
                // The glow catches, flickers once, then holds.
                withAnimation(.easeOut(duration: 0.05)) { self.model.lit = 1 }
                self.after(0.06, token) {
                    withAnimation(.easeIn(duration: 0.04)) { self.model.lit = 0.45 }
                }
                self.after(0.11, token) {
                    withAnimation(.easeOut(duration: 0.18)) { self.model.lit = 1 }
                    self.hold(Self.holdAfterOn, token) { self.tuckAway(token) }
                }
            }
        }
    }

    func turnOff() {
        let token = begin()
        if reduceMotion {
            fadeConfirmation(token, lit: false)
            return
        }
        // Show it as it was (lit), then tug it off.
        withAnimation(.easeOut(duration: 0.2)) { model.lit = 1 }
        dropChain(token) {
            self.pullChain(token) {
                withAnimation(.easeIn(duration: 0.12)) { self.model.lit = 0 }
                self.hold(Self.holdAfterOff, token) { self.tuckAway(token) }
            }
        }
    }

    func hide() {
        generation &+= 1
        holding = nil
        let token = generation
        guard panel?.isVisible == true else { return }
        withAnimation(.easeIn(duration: 0.2)) { model.opacity = 0 }
        after(0.25, token) { self.orderOut() }
    }

    // MARK: Steps

    /// Starts a new confirmation, cancelling any step still pending from the last one.
    private func begin() -> Int {
        generation &+= 1
        holding = nil
        layoutPanel()
        if panel?.isVisible != true || model.opacity < 0.01 {
            // Start with the chain drawn up behind the menu bar and no glow.
            model.drop = -geometry.dropDistance
            model.lit = 0
            model.pull = 0
            model.sway = 0
            model.opacity = 1
        }
        panel?.orderFrontRegardless()
        return generation
    }

    /// Lower the chain out from under the menu bar (already down: carry on).
    private func dropChain(_ token: Int, then next: @escaping () -> Void) {
        guard model.drop != 0 else {
            after(0.02, token, next)
            return
        }
        // Let the starting state render once so the drop animates from it.
        after(0.02, token) {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.72)) { self.model.drop = 0 }
        }
        after(0.32, token, next)
    }

    /// Chain down (with a slight angle), then spring back and swing. Silent.
    private func pullChain(_ token: Int, atBottom: @escaping () -> Void) {
        withAnimation(.easeIn(duration: 0.08)) {
            model.pull = 1
            model.sway = -4
        }
        after(0.08, token) {
            atBottom()
            withAnimation(.interpolatingSpring(stiffness: 380, damping: 15)) { self.model.pull = 0 }
            withAnimation(.interpolatingSpring(stiffness: 110, damping: 5)) { self.model.sway = 0 }
        }
    }

    /// Glow off and the chain draws back up under the menu bar.
    private func tuckAway(_ token: Int) {
        withAnimation(.easeIn(duration: 0.22)) {
            model.drop = -geometry.dropDistance
            model.lit = 0
        }
        after(0.26, token) { self.orderOut() }
    }

    /// Reduce Motion: no drop or swing, just the glow fading in or out.
    private func fadeConfirmation(_ token: Int, lit: Bool) {
        model.drop = 0
        model.lit = lit ? 0 : 1
        withAnimation(.easeOut(duration: 0.25)) { model.lit = lit ? 1 : 0 }
        hold(lit ? Self.holdAfterOn : Self.holdAfterOff, token) {
            withAnimation(.easeIn(duration: 0.25)) { self.model.opacity = 0 }
            self.after(0.3, token) { self.orderOut() }
        }
    }

    /// Leave the confirmation up for `duration`, then run `end`. Starts over if
    /// the user lands on another desktop meanwhile (`activeDesktopChanged`).
    private func hold(_ duration: TimeInterval, _ token: Int, then end: @escaping () -> Void) {
        holding = (duration, end)
        holdSerial &+= 1
        let serial = holdSerial
        after(duration, token) {
            guard self.holdSerial == serial else { return }
            self.holding = nil
            end()
        }
    }

    private func after(_ delay: TimeInterval, _ token: Int, _ work: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.generation == token else { return }
            work()
        }
    }

    private func orderOut() {
        holding = nil
        panel?.orderOut(nil)
        model.opacity = 0
        model.lit = 0
        model.pull = 0
        model.sway = 0
        model.drop = 0
    }

    // MARK: Layout

    private func layoutPanel() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        // Menu bar (or notch) height, so the chain seems to come out from under it.
        let menuBar = max(24, screen.frame.maxY - screen.visibleFrame.maxY, screen.safeAreaInsets.top)
        let newGeometry = LampGeometry(topInset: menuBar)
        let size = CGSize(width: newGeometry.width, height: newGeometry.height)
        // Top-right, clear of the centered notch and the MacStayOn menu panel.
        let origin = NSPoint(x: screen.frame.maxX - size.width - 44, y: screen.frame.maxY - size.height)

        let panel = self.panel ?? Self.makePanel()
        if self.panel == nil || newGeometry != geometry {
            geometry = newGeometry
            panel.contentView = NSHostingView(rootView: LampView(model: model, geometry: newGeometry))
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: false)
        self.panel = panel
    }

    private static func makePanel() -> NSPanel {
        let panel = OverlayPanel(level: .floating)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // A signal only: every click goes straight through to what's underneath.
        panel.ignoresMouseEvents = true
        panel.setAccessibilityElement(false)
        return panel
    }
}
