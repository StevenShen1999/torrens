import Foundation
import Testing
import TorrensCore

@testable import TorrensTimetable

/// Measures the planner on a real bundle and prints what it finds. It checks
/// nothing about speed: the numbers are for a person to read.
///
/// Skipped unless `TORRENS_JOURNEY_TIMING` names a bundle file. Run it on a
/// release build:
///
///     TORRENS_JOURNEY_TIMING=/path/to/published.sqlite swift test -c release -Xswiftc -enable-testing --package-path Packages/TorrensKit --filter JourneyTiming
@Suite(.enabled(if: JourneyTiming.bundle != nil), .serialized)
struct JourneyTimingTests {
    @Test func loadingAndBoards() async throws {
        let bundle = try #require(JourneyTiming.bundle)
        let clock = ContinuousClock()

        // Loading the network, five times over.
        var loads: [Duration] = []
        var bytes = 0
        for _ in 0..<5 {
            let database = try SQLiteDatabase(readingFileAt: bundle)
            var network: JourneyNetwork?
            loads.append(try clock.measure { network = try JourneyNetwork(reading: database) })
            bytes = network?.byteCount ?? 0
        }
        print("Journey timing: loading the network takes \(JourneyTiming.spread(loads)); it holds \(JourneyTiming.megabytes(bytes)).")

        // One day's trips.
        let database = try SQLiteDatabase(readingFileAt: bundle)
        let network = try JourneyNetwork(reading: database)
        var day: JourneyDay?
        let builds = (0..<5).map { _ in
            clock.measure { day = JourneyDay(network: network, date: ServiceDate(yyyymmdd: 20270210), lastDay: ServiceDate(yyyymmdd: 20270409)) }
        }
        print(
            "Journey timing: one day's trips take \(JourneyTiming.spread(builds)) to set up and hold \(JourneyTiming.megabytes(day?.byteCount ?? 0)), "
                + "in \(day?.laneCount ?? 0) lanes.")

        // Boards between random pairs of places.
        let timetable = try SQLiteTimetable(url: bundle)
        let places = try await timetable.servedPlaces()
        var random = JourneyTiming.Random(seed: 20270210)
        let pairs = (0..<JourneyTiming.pairCount).map { _ in
            (places[random.next(below: places.count)], places[random.next(below: places.count)])
        }
        for (name, after) in JourneyTiming.moments {
            // The first call of a day pays for setting up its trips.
            let first = try await clock.measure {
                _ = try await timetable.journeys(from: Place(id: pairs[0].0, name: ""), to: Place(id: pairs[0].1, name: ""), after: after, limit: 10)
            }
            for limit in [10, 20] {
                var times: [Duration] = []
                var rows = 0
                var empty = 0
                for (origin, destination) in pairs where origin != destination {
                    var found: [Journey] = []
                    times.append(
                        try await clock.measure {
                            found = try await timetable.journeys(
                                from: Place(id: origin, name: ""), to: Place(id: destination, name: ""), after: after, limit: limit)
                        })
                    rows += found.count
                    if found.isEmpty { empty += 1 }
                }
                print(
                    "Journey timing: \(name), \(limit) rows, \(times.count) pairs: \(JourneyTiming.spread(times)). "
                        + "\(rows) rows in all, \(empty) pairs with none. First call of the day \(JourneyTiming.milliseconds(first)).")
            }
        }
    }
}

enum JourneyTiming {
    static var bundle: URL? {
        ProcessInfo.processInfo.environment["TORRENS_JOURNEY_TIMING"].map { URL(filePath: $0) }
    }

    static let pairCount = 200

    static let moments: [(String, Date)] = [
        ("Wednesday 16:30", adelaide(20270210, 16, 30)),
        ("Wednesday 23:40", adelaide(20270210, 23, 40)),
        ("Saturday 00:15", adelaide(20270213, 0, 15)),
    ]

    static func milliseconds(_ duration: Duration) -> String {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        return String(format: "%.2f ms", seconds * 1000)
    }

    static func megabytes(_ bytes: Int) -> String {
        String(format: "%.2f MB", Double(bytes) / 1_048_576)
    }

    /// The median, the 95th percentile and the worst of some times.
    static func spread(_ times: [Duration]) -> String {
        let sorted = times.sorted()
        guard let worst = sorted.last else { return "nothing" }
        let median = sorted[sorted.count / 2]
        let high = sorted[min(sorted.count - 1, Int((Double(sorted.count) * 0.95).rounded(.up)) - 1)]
        return "median \(milliseconds(median)), 95th percentile \(milliseconds(high)), worst \(milliseconds(worst))"
    }

    /// A small fixed sequence of numbers, so that every run measures the
    /// same pairs.
    struct Random {
        var state: UInt64

        init(seed: UInt64) {
            state = seed
        }

        mutating func next(below bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
    }
}

extension SQLiteTimetable {
    /// The ids of every place a service calls at, in order.
    func servedPlaces() throws -> [Int] {
        try database.rows("SELECT id FROM stop WHERE parent IS NULL AND modes <> 0 ORDER BY id") { $0.int(0) }
    }
}
