import AppKit
import XCTest

/// The pull chain, the lid-closing flash and the dark screen cover must show on
/// whichever desktop is on screen, a full-screen app included.
///
/// Until 1.5.11 the flash and the cover were plain windows. With a full-screen
/// app in front, macOS kept them on Desktop 1: the window server listed them
/// on that one desktop and nothing was drawn where the user was. A
/// non-activating panel with the same settings is put on every desktop, which
/// is what `OverlayPanel` is.
///
/// These check the recipe and that all three overlays use it. A window can't
/// be made inside the test process (AppKit stops it), so how they look on
/// screen was checked by hand: each one captured on Desktop 1, in front of a
/// full-screen app, and while moving between the two.
final class OverlayPanelTests: XCTestCase {
    func testIsTheKindOfWindowMacOSPutsOnEveryDesktop() {
        XCTAssertTrue(
            OverlayPanel.style.contains(.nonactivatingPanel),
            "a plain window stays on the app's own desktop")
        XCTAssertFalse(OverlayPanel.style.contains(.titled))
        XCTAssertTrue(OverlayPanel.everyDesktop.contains(.canJoinAllSpaces))
        XCTAssertTrue(OverlayPanel.everyDesktop.contains(.fullScreenAuxiliary), "over full-screen apps")
        XCTAssertFalse(OverlayPanel.everyDesktop.contains(.moveToActiveSpace))
    }

    func testTheFlashIsAboveTheScreenSaverAndTheCoverAboveTheFlash() {
        XCTAssertGreaterThan(ScreenFlashAlert.level.rawValue, NSWindow.Level.screenSaver.rawValue)
        XCTAssertGreaterThan(DisplayDarkenOverlay.level.rawValue, ScreenFlashAlert.level.rawValue)
    }

    /// A new overlay built as a plain window would look right on Desktop 1 and
    /// be missing in front of a full-screen app, which is easy to never notice.
    func testEveryOverlayIsBuiltOnIt() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("MacStayOn", isDirectory: true)
        for name in ["LampOverlay.swift", "ScreenFlashAlert.swift", "DisplayDarkenOverlay.swift"] {
            let code = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
            XCTAssertTrue(code.contains("OverlayPanel"), "\(name) should use OverlayPanel")
            for plain in ["NSWindow(", "NSPanel(", ": NSWindow {", ": NSPanel {"] {
                XCTAssertFalse(code.contains(plain), "\(name) builds its own window (\(plain)); use OverlayPanel")
            }
        }

        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 20, "found the app sources")
        let namingEveryDesktop = try files
            .filter { try String(contentsOf: $0, encoding: .utf8).contains(".canJoinAllSpaces") }
            .map(\.lastPathComponent)
        XCTAssertEqual(namingEveryDesktop, ["OverlayPanel.swift"], "one place decides what shows on every desktop")
    }
}
