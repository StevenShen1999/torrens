import XCTest

/// One pass through the app's main path, on the real reader and store, against
/// the mini timetable (see `Packages/TorrensKit/Tests/Fixtures/README.md`).
final class SmokeTests: XCTestCase {
    /// Starts the app on the mini timetable with nothing saved, at 07:15 in
    /// Adelaide on Monday 4 January 2027 unless `now` (ISO 8601) says
    /// otherwise. The app's clock ticks on from there.
    @MainActor
    private func launch(at now: String = "2027-01-03T20:45:00Z") throws -> XCUIApplication {
        let stateDirectory = FileManager.default.temporaryDirectory
            .appending(path: "torrens-uitest-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: stateDirectory) }
        let timetable = try XCTUnwrap(Bundle(for: SmokeTests.self).url(forResource: "mini", withExtension: "sqlite"))

        let app = XCUIApplication()
        app.launchEnvironment = [
            "TORRENS_STATE_DIR": stateDirectory.path,
            "TORRENS_BUNDLE_PATH": timetable.path,
            "TORRENS_NOW": now,
            // No update server: the app would otherwise fetch the real
            // timetable and put it in place of the mini one.
            "TORRENS_MANIFEST_URL": "",
        ]
        app.launch()
        return app
    }

    @MainActor
    func testSaveATripSeeDeparturesAndOpenAService() throws {
        let app = try launch()

        // Save a trip: City Station, found as a stop of the HILL line, to
        // Hilltop Station.
        // The + button is a menu: a trip or a collection.
        tap("trips.add", in: app)
        tap("trips.add.trip", in: app)
        let search = element("editor.search", in: app)
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("hill")
        tap("editor.line.HILL", in: app)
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

        // A row opens the journey; its ride lists all three of its stops.
        first.tap()
        tap("journey.stops.0", in: app)
        XCTAssertTrue(element("detail.call.0", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(element("detail.call.2", in: app).exists)
    }

    @MainActor
    func testSaveATripThatNeedsAChangeAndOpenItsMap() throws {
        let app = try launch()

        // From a bus stop in King St, found with its street type written
        // out, to Midway Station, which no service from there reaches.
        // The + button is a menu: a trip or a collection.
        tap("trips.add", in: app)
        tap("trips.add.trip", in: app)
        let search = element("editor.search", in: app)
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("king street")
        tap("editor.place.301", in: app)
        let destination = element("editor.destinationSearch", in: app)
        XCTAssertTrue(destination.waitForExistence(timeout: 5))
        destination.tap()
        destination.typeText("Midway")
        tap("editor.place.500", in: app)
        tap("editor.save", in: app)

        // The 07:20 bus, a walk, then the 07:35 train: there at 07:47.
        tap("trips.row.0", in: app)
        let first = element("board.row.0", in: app)
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertTrue(first.label.contains("B1X"), first.label)
        XCTAssertTrue(first.label.contains("walk"), first.label)
        XCTAssertTrue(first.label.contains("HILL"), first.label)
        XCTAssertTrue(first.label.contains("1 change"), first.label)
        XCTAssertTrue(first.label.contains(":47"), first.label)

        // The journey lists the bus, the walk and the train.
        first.tap()
        XCTAssertTrue(element("journey.leg.0", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(element("journey.leg.1", in: app).exists)
        // On a short screen the last leg is below the fold, and a list only
        // has the rows near the screen.
        let last = element("journey.leg.2", in: app)
        if !last.exists { app.swipeUp() }
        XCTAssertTrue(last.waitForExistence(timeout: 5))

        // And its map opens. The system may ask about location on top of it.
        tap("journey.map", in: app)
        XCTAssertTrue(element("map.view", in: app).waitForExistence(timeout: 10))
    }

    @MainActor
    func testTheBoardIsCurrentAfterTimeInTheBackground() throws {
        // 07:29:15, 45 seconds before the first train.
        let launched = Date()
        let app = try launch(at: "2027-01-03T20:59:15Z")

        // The + button is a menu: a trip or a collection.
        tap("trips.add", in: app)
        tap("trips.add.trip", in: app)
        let search = element("editor.search", in: app)
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("hill")
        tap("editor.line.HILL", in: app)
        tap("editor.place.100", in: app)
        tap("editor.place.501", in: app)
        tap("editor.save", in: app)
        tap("trips.row.0", in: app)
        XCTAssertTrue(element("board.row.0", in: app).waitForExistence(timeout: 5))

        // Leave the app until the 07:30 train has gone, then come back.
        XCUIDevice.shared.press(.home)
        let remaining = launched.addingTimeInterval(60).timeIntervalSinceNow
        if remaining > 0 { Thread.sleep(forTimeInterval: remaining) }
        app.activate()

        // The board lists what runs now: the 08:00 train first.
        let first = element("board.row.0", in: app)
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        let showsEight = NSPredicate(format: "label CONTAINS '8:00'")
        wait(for: [expectation(for: showsEight, evaluatedWith: first)], timeout: 10)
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
