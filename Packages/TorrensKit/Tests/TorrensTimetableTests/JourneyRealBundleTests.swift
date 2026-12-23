import Foundation
import Testing
import TorrensCore

@testable import TorrensTimetable

/// Journeys on a real compiled timetable, named by `TORRENS_REAL_BUNDLE` as
/// for `GeometryRealBundleTests`. The places and moments are chosen for feed
/// 1734 (valid 2026-12-22 to 2027-04-09): each is a case the planner once
/// got wrong, and that the reference planner got wrong with it.
@Suite(.enabled(if: RealBundle.url != nil, "set TORRENS_REAL_BUNDLE to the path of a bundle to run these"), .serialized)
struct JourneyRealBundleTests {
    let timetable: SQLiteTimetable

    init() throws {
        timetable = try SQLiteTimetable(url: try #require(RealBundle.url))
    }

    private func journeys(_ origin: Int, _ destination: Int, after: Date, limit: Int) async throws -> [Journey] {
        try await timetable.journeys(from: Place(id: origin, name: ""), to: Place(id: destination, name: ""), after: after, limit: limit)
    }

    /// A board that starts late in the evening reaches the small hours two
    /// days on, and has to have that day's trips.
    @Test func theSmallHoursTwoDaysOnAreSearched() async throws {
        let found = try await journeys(6440, 6208, after: adelaide(20270213, 23, 45), limit: 20)
        let monday = found.filter { AdelaideCalendar.serviceDate(for: $0.departure) == ServiceDate(yyyymmdd: 20270215) }
        #expect(monday.first?.departure == adelaide(20270215, 4, 47))
        #expect(monday.first?.rides.first?.tripID == 925908)
        // Every direct service `departures` lists up to the last row is there.
        let last = try #require(found.last?.departure)
        let direct = try await timetable.departures(
            from: Place(id: 6440, name: ""), to: Place(id: 6208, name: ""), routes: nil, after: adelaide(20270213, 23, 45), limit: 200)
        let listed = Set(found.filter { $0.changes == 0 }.compactMap { $0.rides.first?.id })
        for service in direct where service.departure <= last {
            #expect(listed.contains(service.id), "\(service.tripID) on \(service.serviceDate.yyyymmdd)")
        }
    }

    /// Two places within a walk of each other: no walking to the
    /// destination's stop to board there, no riding back to the origin's
    /// stop to walk from it.
    @Test func placesAWalkApartGetNoJourneyThroughEachOthersStops() async throws {
        for (origin, destination) in [(101794, 1857), (1857, 101794)] {
            let found = try await journeys(origin, destination, after: adelaide(20270210, 10, 0), limit: 20)
            for journey in found {
                let rides = journey.rides
                #expect(rides.first?.boardStop.id != destination, "\(legs(journey))")
                #expect(rides.last?.alightStop.id != origin, "\(legs(journey))")
                for leg in journey.legs {
                    guard case .walk(let walk) = leg else { continue }
                    #expect(!(walk.from.id == origin && walk.to.id == destination), "\(legs(journey))")
                }
            }
        }
    }

    /// Where one 30-hour board ends and the next begins, a row is not
    /// beaten by the row after it.
    @Test func noRowIsBeatenByALaterOneAcrossBoards() async throws {
        // 02:30 for the second time on the day the clocks go back.
        let after = adelaide(20270404, 1, 30).addingTimeInterval(2 * 3600)
        let found = try await journeys(103306, 103315, after: after, limit: 20)
        #expect(found.count > 1)
        for (index, journey) in found.enumerated() {
            for later in found[(index + 1)...] where later.departure >= journey.departure {
                let beaten = later.arrival <= journey.arrival && later.rides.count <= journey.rides.count
                #expect(!beaten, "\(legs(journey)) is beaten by \(legs(later))")
            }
        }
    }

    /// Asking for more rows adds rows at the end and takes none away.
    @Test func aLongerListStartsWithTheShorterOne() async throws {
        let after = adelaide(20270212, 21, 30)
        var previous: [String] = []
        for limit in [5, 10, 20, 40] {
            let found = try await journeys(5099, 5499, after: after, limit: limit).map(\.id)
            #expect(Array(found.prefix(previous.count)) == previous, "limit \(limit)")
            previous = found
        }
        #expect(previous.count > 5)
    }
}
