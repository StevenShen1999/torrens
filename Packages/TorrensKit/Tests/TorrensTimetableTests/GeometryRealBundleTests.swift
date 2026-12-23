import Foundation
import Testing
import TorrensCore

@testable import TorrensTimetable

/// A published bundle to check the line reader against, named by the
/// environment variable `TORRENS_REAL_BUNDLE`. Without it these tests are
/// skipped. To run them, with the timings of a release build:
///
///     TORRENS_REAL_BUNDLE=/path/to/bundle.sqlite swift test -c release -Xswiftc -enable-testing \
///         --package-path Packages/TorrensKit --filter GeometryRealBundleTests
///
/// The bundle is only read. Lines that start with `[geometry]` in the output
/// are the report.
enum RealBundle {
    static let variable = "TORRENS_REAL_BUNDLE"

    static var url: URL? {
        guard let path = ProcessInfo.processInfo.environment[variable], !path.isEmpty else { return nil }
        return URL(filePath: path)
    }

    /// The repository's reference decoder, written from the schema alone.
    static let referenceDecoder = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "pipeline/tests/line_decoder.py")

    static func report(_ text: String) {
        print("[geometry] \(text)")
    }
}

@Suite(.enabled(if: RealBundle.url != nil, "set TORRENS_REAL_BUNDLE to the path of a bundle to run these"), .serialized)
struct GeometryRealBundleTests {
    let url: URL

    init() throws {
        url = try #require(RealBundle.url)
    }

    /// Every (pattern, line) pair in use: each pattern's own line, and the
    /// lines of the trips listed one by one.
    private static let uses = """
        SELECT pattern_id, shape_id FROM pattern_shape
        UNION
        SELECT t.pattern, x.shape_id FROM trip_shape x JOIN trip t ON t.id = x.trip_id
        """

    private func lines(in database: SQLiteDatabase) throws -> [Int: RouteLine] {
        var failures: [String] = []
        var lines: [Int: RouteLine] = [:]
        let rows = try database.rows("SELECT id, points, stops FROM shape") { (id: $0.int(0), points: $0.data(1), stops: $0.data(2)) }
        for row in rows {
            guard let line = RouteLine(points: row.points, stops: row.stops) else {
                failures.append("shape \(row.id) does not decode")
                continue
            }
            if line.points.count < 2 { failures.append("shape \(row.id) has \(line.points.count) points") }
            lines[row.id] = line
        }
        #expect(failures.isEmpty, "\(failures.count) lines, the first: \(failures.prefix(5))")
        #expect(!lines.isEmpty)
        return lines
    }

    // MARK: Every line

    @Test func everyLineDecodesAndCoversItsPattern() throws {
        let database = try SQLiteDatabase(readingFileAt: url)
        let lines = try lines(in: database)
        let stopCounts = Dictionary(
            uniqueKeysWithValues: try database.rows("SELECT pattern_id, COUNT(*) FROM pattern_stop GROUP BY pattern_id") { ($0.int(0), $0.int(1)) })
        let uses = try database.rows(Self.uses) { (pattern: $0.int(0), shape: $0.int(1)) }

        var failures: [String] = []
        for use in uses {
            guard let line = lines[use.shape] else {
                failures.append("pattern \(use.pattern): no shape \(use.shape)")
                continue
            }
            let name = "pattern \(use.pattern), shape \(use.shape)"
            if line.stops.count != stopCounts[use.pattern] {
                failures.append("\(name): \(line.stops.count) indexes for \(stopCounts[use.pattern] ?? 0) stops")
            }
            if zip(line.stops, line.stops.dropFirst()).contains(where: { $0 > $1 }) { failures.append("\(name): the indexes go down") }
            if let last = line.stops.last, last >= line.points.count { failures.append("\(name): index \(last) of \(line.points.count) points") }
        }
        #expect(failures.isEmpty, "\(failures.count) pairs, the first: \(failures.prefix(5))")

        let patternsWithALine = Set(uses.map(\.pattern)).count
        let sharedIndexes = lines.values.filter { line in zip(line.stops, line.stops.dropFirst()).contains { $0 == $1 } }.count
        let startsLate = lines.values.filter { ($0.stops.first ?? 0) > 0 }.count
        RealBundle.report("\(lines.count) lines decode; \(uses.count) pattern-line pairs over \(patternsWithALine) patterns are covered")
        RealBundle.report("\(sharedIndexes) lines have two stops at one index; \(startsLate) start before their first stop")
    }

    @Test func howFarStopsAreFromTheEndsOfTheirLegs() throws {
        let database = try SQLiteDatabase(readingFileAt: url)
        let lines = try lines(in: database)
        let sql = """
            SELECT u.pattern_id, u.shape_id, ps.seq, s.id, s.lat, s.lon
            FROM (\(Self.uses)) u
            JOIN pattern_stop ps ON ps.pattern_id = u.pattern_id
            JOIN stop s ON s.id = ps.stop_id
            """
        let rows = try database.rows(sql) { row in
            (
                pattern: row.int(0), shape: row.int(1), sequence: row.int(2), stop: row.int(3),
                position: Coordinate(latitude: row.double(4), longitude: row.double(5))
            )
        }
        var distances: [(metres: Double, where: String)] = []
        for row in rows {
            guard let line = lines[row.shape], row.sequence < line.stops.count, line.stops[row.sequence] < line.points.count else { continue }
            let metres = Self.metres(from: row.position, to: line.points[line.stops[row.sequence]])
            distances.append((metres, "stop \(row.stop), sequence \(row.sequence) of pattern \(row.pattern) on shape \(row.shape)"))
        }
        #expect(distances.count == rows.count)
        distances.sort { $0.metres < $1.metres }
        let worst = try #require(distances.last)

        func at(_ fraction: Double) -> String {
            String(format: "%.1f m", distances[min(distances.count - 1, Int(Double(distances.count) * fraction))].metres)
        }
        RealBundle.report("stop to the end of its leg, over \(distances.count) stops of patterns: median \(at(0.5)), 90% \(at(0.9)), 99% \(at(0.99))")
        RealBundle.report("worst: \(String(format: "%.1f m", worst.metres)) (\(worst.where))")
        for limit in [50.0, 100, 250, 500] {
            RealBundle.report("  further than \(Int(limit)) m: \(distances.filter { $0.metres > limit }.count)")
        }
    }

    /// Great-circle distance.
    private static func metres(from a: Coordinate, to b: Coordinate) -> Double {
        let radians = Double.pi / 180
        let dLat = (b.latitude - a.latitude) * radians
        let dLon = (b.longitude - a.longitude) * radians
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(a.latitude * radians) * cos(b.latitude * radians) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * 6_371_008.8 * asin(min(1, sqrt(h)))
    }

    // MARK: Against the reference decoder

    #if os(macOS)
        /// Picks legs and decodes them with `pipeline/tests/line_decoder.py`:
        /// a leg of one trip of every pattern, the whole trip and a leg of
        /// every trip with a line of its own, then legs of trips drawn at
        /// random. Prints `[[trip, from, to, lat, lon, lat, lon, ...], ...]`
        /// in whole 1e-5 degrees.
        private static let referenceScript = """
            import importlib.util, json, pathlib, random, sqlite3, sys

            bundle, decoder, count, seed = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
            spec = importlib.util.spec_from_file_location("line_decoder", decoder)
            line_decoder = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(line_decoder)
            db = sqlite3.connect(pathlib.Path(bundle).resolve().as_uri() + "?mode=ro", uri=True)
            rng = random.Random(seed)
            legs = []

            def add(trip, whole=False):
                line = line_decoder.line_of_trip(db, trip)
                if line is None:
                    return
                points, stops = line
                if len(stops) < 2:
                    return
                if whole:
                    i, j = 0, len(stops) - 1
                elif rng.random() < 0.25:
                    i = rng.randrange(len(stops) - 1)
                    j = i + 1
                else:
                    i, j = sorted(rng.sample(range(len(stops)), 2))
                flat = [n for point in points[stops[i] : stops[j] + 1] for n in point]
                legs.append([trip, i, j, *flat])

            for (trip,) in db.execute("SELECT MIN(id) FROM trip GROUP BY pattern ORDER BY pattern").fetchall():
                add(trip)
            for (trip,) in db.execute("SELECT trip_id FROM trip_shape ORDER BY trip_id").fetchall():
                add(trip, whole=True)
                add(trip)
            trips = [trip for (trip,) in db.execute("SELECT id FROM trip ORDER BY id")]
            attempts = 0
            while len(legs) < count and attempts < 10 * count:
                attempts += 1
                add(rng.choice(trips), whole=rng.random() < 0.1)
            json.dump(legs, sys.stdout)
            """

        private func referenceLegs(count: Int, seed: Int) throws -> [[Int]] {
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/env")
            // -I keeps Python from importing anything that lies next to the bundle.
            process.arguments = [
                "python3", "-I", "-c", Self.referenceScript, url.path(percentEncoded: false), RealBundle.referenceDecoder.path(percentEncoded: false),
                String(count), String(seed),
            ]
            let output = Pipe()
            process.standardOutput = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw ScratchError(message: "the reference decoder ended with status \(process.terminationStatus)") }
            return try JSONDecoder().decode([[Int]].self, from: data)
        }

        @Test func pathsMatchTheReferenceDecoder() async throws {
            let legs = try referenceLegs(count: 6000, seed: 1734)
            #expect(legs.count >= 2000)
            let timetable = try SQLiteTimetable(url: url)
            let anyDay = try await timetable.info().validFrom

            var mismatches: [String] = []
            var points = 0
            var singlePoints = 0
            for leg in legs {
                let (tripID, from, to) = (leg[0], leg[1], leg[2])
                let expected = stride(from: 3, to: leg.count, by: 2).map { index in
                    Coordinate(latitude: Double(leg[index]) / 100_000, longitude: Double(leg[index + 1]) / 100_000)
                }
                let path = try await timetable.path(tripID: tripID, serviceDate: anyDay, from: from, to: to)
                if path != expected { mismatches.append("trip \(tripID) from \(from) to \(to): \(path.count) points, expected \(expected.count)") }
                points += path.count
                if path.count == 1 { singlePoints += 1 }
            }
            #expect(mismatches.isEmpty, "\(mismatches.count) legs, the first: \(mismatches.prefix(5))")

            let trips = Set(legs.map { $0[0] }).count
            let loads = await timetable.lineLoadCount
            let held = await timetable.heldLineCount
            #expect(held <= GeometryCache.defaultCapacity)
            RealBundle.report(
                "\(legs.count - mismatches.count) of \(legs.count) legs of \(trips) trips equal the reference decoder: \(points) points, \(singlePoints) legs of one point"
            )
            RealBundle.report("\(loads) lines decoded for them; \(held) held at the end")
        }
    #endif

    // MARK: Timings

    @Test func decodingTimes() async throws {
        let database = try SQLiteDatabase(readingFileAt: url)
        let sizes = try lines(in: database).map { (id: $0.key, points: $0.value.points.count) }.sorted { ($0.points, $0.id) < ($1.points, $1.id) }
        let largest = try #require(sizes.last)
        let typical = sizes[sizes.count / 2]
        #if DEBUG
            let build = "debug"
        #else
            let build = "release"
        #endif

        for (name, shape) in [("largest", largest), ("typical", typical)] {
            let blobs = try database.rows("SELECT points, stops FROM shape WHERE id = ?1", [.int(shape.id)]) { ($0.data(0), $0.data(1)) }
            let (points, stops) = try #require(blobs.first)
            let decode = Self.fastest(of: 300) { _ = RouteLine(points: points, stops: stops) }

            // Through the timetable: the first request reads and decodes the
            // line, the second finds it in the cache.
            func firstTrip(_ comparison: String) throws -> (tripID: Int, last: Int) {
                let sql = """
                    SELECT t.id, (SELECT MAX(seq) FROM pattern_stop WHERE pattern_id = t.pattern) FROM trip t
                    WHERE COALESCE((SELECT shape_id FROM trip_shape WHERE trip_id = t.id),
                                   (SELECT shape_id FROM pattern_shape WHERE pattern_id = t.pattern)) \(comparison) ?1
                    ORDER BY t.id LIMIT 1
                    """
                return try #require(try database.rows(sql, [.int(shape.id)]) { ($0.int(0), $0.int(1)) }.first)
            }
            let (tripID, last) = try firstTrip("=")
            let other = try firstTrip("<>")
            let timetable = try SQLiteTimetable(url: url)
            let anyDay = try await timetable.info().validFrom
            // A trip on another line first, so that preparing the tables is not counted.
            _ = try await timetable.path(tripID: other.tripID, serviceDate: anyDay, from: 0, to: other.last)
            #expect(await timetable.lineLoadCount == 1)
            let clock = ContinuousClock()
            var path: [Coordinate] = []
            let first = try await clock.measure { path = try await timetable.path(tripID: tripID, serviceDate: anyDay, from: 0, to: last) }
            var again = Duration.seconds(1)
            for _ in 0..<50 {
                again = min(again, try await clock.measure { path = try await timetable.path(tripID: tripID, serviceDate: anyDay, from: 0, to: last) })
            }
            #expect(path.count > 1)
            #expect(await timetable.lineLoadCount == 2)
            RealBundle.report(
                "\(name) line (shape \(shape.id), \(shape.points) points, \(points.count) bytes), \(build) build: decode \(Self.micros(decode)); "
                    + "whole-trip path \(Self.micros(first)) the first time, \(Self.micros(again)) from the cache")
        }
    }

    private static func fastest(of runs: Int, _ body: () -> Void) -> Duration {
        let clock = ContinuousClock()
        return (0..<runs).map { _ in clock.measure(body) }.min() ?? .zero
    }

    private static func micros(_ duration: Duration) -> String {
        let (seconds, attoseconds) = duration.components
        return String(format: "%.1f µs", Double(seconds) * 1e6 + Double(attoseconds) / 1e12)
    }
}
