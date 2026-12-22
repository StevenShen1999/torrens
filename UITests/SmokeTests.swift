import XCTest

/// One pass through the app's main path, on the real reader and store, against
/// the mini timetable (see `Packages/TorrensKit/Tests/Fixtures/README.md`).
final class SmokeTests: XCTestCase {
    @MainActor
    func testSaveATripSeeDeparturesAndOpenAService() throws {
        let stateDirectory = FileManager.default.temporaryDirectory
            .appending(path: "torrens-uitest-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: stateDirectory) }
        let timetable = try XCTUnwrap(Bundle(for: SmokeTests.self).url(forResource: "mini", withExtension: "sqlite"))

        let app = XCUIApplication()
        app.launchEnvironment = [
            "TORRENS_STATE_DIR": stateDirectory.path,
            "TORRENS_BUNDLE_PATH": timetable.path,
            // Monday 4 January 2027, 07:15 in Adelaide.
            "TORRENS_NOW": "2027-01-03T20:45:00Z",
        ]
        app.launch()

        // Save a trip: City Station to Hilltop Station.
        tap("trips.add", in: app)
        let search = element("editor.search", in: app)
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("City")
        tap("editor.place.100", in: app)
        tap("editor.place.501", in: app)
        tap("editor.save", in: app)

        // Its board lists the 07:30 train first, then 08:00 and 17:00.
        tap("trips.row.0", in: app)
        let first = element("board.row.0", in: app)
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertTrue(first.label.contains("HILL"), first.label)
        // 07:30 or 7:30 am, whatever the simulator's locale.
        XCTAssertTrue(first.label.contains(":30"), first.label)
        XCTAssertTrue(element("board.row.2", in: app).exists)

        // The service shows all three of its stops.
        first.tap()
        XCTAssertTrue(element("detail.call.0", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(element("detail.call.2", in: app).exists)
    }

    @MainActor
    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    @MainActor
    private func tap(_ identifier: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let target = element(identifier, in: app)
        XCTAssertTrue(target.waitForExistence(timeout: 5), "\(identifier) did not appear", file: file, line: line)
        target.tap()
    }
}
