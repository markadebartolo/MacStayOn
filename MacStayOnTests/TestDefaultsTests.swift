import XCTest

/// Running the tests must not leave files in the user's Library.
///
/// They used to: each test that needed settings made a new named suite, which
/// lives in ~/Library/Preferences and stays there as an empty file once it is
/// emptied. By December 2026 that had left 1,116 files behind.
final class TestDefaultsTests: XCTestCase {
    private var preferencesFolder: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Preferences", isDirectory: true)
    }

    func testKeepsItsFileOutOfTheLibrary() throws {
        let store = TestDefaults()
        defer { store.remove() }
        store.defaults.set(true, forKey: "flag")
        store.defaults.set("1.5.10", forKey: "version")
        CFPreferencesAppSynchronize(store.suiteName as CFString)

        XCTAssertTrue(store.defaults.bool(forKey: "flag"))
        XCTAssertEqual(
            UserDefaults(suiteName: store.suiteName)?.string(forKey: "version"), "1.5.10",
            "a second handle, like a relaunch, reads the same values")
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.fileURL.path), "stored in its own folder")
        let inLibrary = try FileManager.default.contentsOfDirectory(atPath: preferencesFolder.path)
            .filter { $0.contains(store.identifier) }
        XCTAssertEqual(inLibrary, [], "nothing in ~/Library/Preferences")
    }

    func testStartsEmptyAndRemoveTakesEverythingAway() {
        let store = TestDefaults()
        XCTAssertNil(store.defaults.object(forKey: "count"))
        store.defaults.set(1, forKey: "count")
        CFPreferencesAppSynchronize(store.suiteName as CFString)

        store.remove()

        XCTAssertNil(store.defaults.object(forKey: "count"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.folderURL.path))
    }

    func testNoTestNamesASuiteOfItsOwn() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let allowed = ["TestSupport.swift", "TestDefaultsTests.swift"]
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" && !allowed.contains($0.lastPathComponent) }
        XCTAssertGreaterThan(files.count, 5, "found the test sources")
        for file in files {
            let code = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(
                code.contains("UserDefaults(suiteName"),
                "\(file.lastPathComponent) should use TestDefaults, which keeps its file out of ~/Library/Preferences")
        }
    }
}
