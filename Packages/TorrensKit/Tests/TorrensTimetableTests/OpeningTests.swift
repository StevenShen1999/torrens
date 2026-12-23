import Foundation
import Testing
import TorrensCore
import TorrensFixtures

@testable import TorrensTimetable

@Suite struct OpeningTests {
    private func expectCorruptBundle(at url: URL, sourceLocation: SourceLocation = #_sourceLocation) {
        let error = #expect(throws: TorrensError.self, sourceLocation: sourceLocation) { _ = try SQLiteTimetable(url: url) }
        guard let error, case .corruptBundle = error else {
            if let error { Issue.record("expected corruptBundle, got \(error)", sourceLocation: sourceLocation) }
            return
        }
    }

    @Test func infoDescribesTheBundle() async throws {
        let info = try await Mini.timetable().info()
        #expect(info == TimetableInfo(feedVersion: 9001, validFrom: day(20270104), validTo: day(20270430), schemaVersion: 2))
        #expect(info.schemaVersion == BundleSchema.supportedVersion)
    }

    @Test func otherSchemaVersionIsRefused() async throws {
        try await withChangedBundle("UPDATE meta SET value = '3' WHERE key = 'schema_version'") { url in
            #expect(throws: TorrensError.unsupportedSchema(found: 3)) { _ = try SQLiteTimetable(url: url) }
        }
    }

    @Test func fileThatIsNotSQLiteIsCorrupt() async throws {
        try await withScratchFolder { folder in
            let url = folder.appending(path: "not-a-bundle.sqlite")
            try Data(String(repeating: "This is not a timetable bundle.\n", count: 200).utf8).write(to: url)
            expectCorruptBundle(at: url)
        }
    }

    @Test func emptyFileIsCorrupt() async throws {
        try await withScratchFolder { folder in
            let url = folder.appending(path: "empty.sqlite")
            try Data().write(to: url)
            expectCorruptBundle(at: url)
        }
    }

    @Test func missingFileIsCorruptAndIsNotCreated() async throws {
        try await withScratchFolder { folder in
            let url = folder.appending(path: "missing.sqlite")
            expectCorruptBundle(at: url)
            #expect(!FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
        }
    }

    @Test func bundleWithoutMetaTableIsCorrupt() async throws {
        try await withChangedBundle("DROP TABLE meta") { url in
            expectCorruptBundle(at: url)
        }
    }

    @Test func bundleWithoutUsableMetaValuesIsCorrupt() async throws {
        try await withChangedBundle("DELETE FROM meta WHERE key = 'schema_version'") { url in
            expectCorruptBundle(at: url)
        }
        try await withChangedBundle("UPDATE meta SET value = 'one' WHERE key = 'schema_version'") { url in
            expectCorruptBundle(at: url)
        }
        try await withChangedBundle("DELETE FROM meta WHERE key = 'feed_end'") { url in
            expectCorruptBundle(at: url)
        }
    }

    @Test func openingAndQueryingLeavesTheBundleUntouched() async throws {
        let before = try Data(contentsOf: Fixtures.miniBundle)
        let timetable = try Mini.timetable()
        _ = try await timetable.departures(from: Mini.city, to: Mini.hilltop, routes: nil, after: adelaide(20270104, 7, 15), limit: 4)
        _ = try await timetable.searchPlaces(matching: "station", limit: 5)
        #expect(try Data(contentsOf: Fixtures.miniBundle) == before)
    }
}
