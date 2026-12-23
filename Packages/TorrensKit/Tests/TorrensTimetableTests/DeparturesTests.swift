import Foundation
import Testing
import TorrensCore

@testable import TorrensTimetable

@Suite struct DeparturesTests {
    let timetable: SQLiteTimetable

    init() throws {
        timetable = try Mini.timetable()
    }

    // MARK: Worked examples from Tests/Fixtures/README.md

    @Test func mondayMorningRollsOverIntoTuesday() async throws {
        let found = try await timetable.departures(from: Mini.city, to: Mini.hilltop, routes: nil, after: adelaide(20270104, 7, 15), limit: 4)

        #expect(found.map(\.tripID) == [1002, 1003, 1004, 1001])
        #expect(found.map(\.serviceDate) == [day(20270104), day(20270104), day(20270104), day(20270105)])
        #expect(found.map(\.departure) == [adelaide(20270104, 7, 30), adelaide(20270104, 8, 0), adelaide(20270104, 17, 0), adelaide(20270105, 7, 0)])
        #expect(found.map(\.arrival) == [adelaide(20270104, 7, 50), adelaide(20270104, 8, 20), adelaide(20270104, 17, 20), adelaide(20270105, 7, 20)])
        #expect(found.map(\.id) == ["20270104-1002", "20270104-1003", "20270104-1004", "20270105-1001"])
    }

    @Test func aServiceThatLeftAMomentAgoIsNotListed() async throws {
        let onTheDot = try await timetable.departures(from: Mini.city, to: Mini.hilltop, routes: nil, after: adelaide(20270104, 7, 30), limit: 1)
        #expect(onTheDot.map(\.tripID) == [1002])
        let justAfter = try await timetable.departures(
            from: Mini.city, to: Mini.hilltop, routes: nil, after: adelaide(20270104, 7, 30).addingTimeInterval(0.5), limit: 1)
        #expect(justAfter.map(\.tripID) == [1003])
    }

    @Test func departureCarriesRouteHeadsignAndStops() async throws {
        let found = try await timetable.departures(from: Mini.city, to: Mini.hilltop, routes: nil, after: adelaide(20270104, 7, 15), limit: 1)

        // 07:30 in Adelaide in January (UTC+10:30) is 21:00 UTC the day before.
        let departure = try Date("2027-01-03T21:00:00Z", strategy: .iso8601)
        let expected = Departure(
            tripID: 1002, serviceDate: day(20270104), route: Mini.hill, headsign: "Hilltop",
            departure: departure, arrival: departure.addingTimeInterval(20 * 60),
            boardStop: StopRef(id: 100, name: "City Station", detail: "1 North Tce, City", code: 10100),
            alightStop: StopRef(id: 203, name: "Hilltop Station", detail: "3 Up St, Hilltop", code: 10203),
            boardSequence: 0, alightSequence: 2)
        #expect(found == [expected])
    }

    @Test func departureCarriesItsStopSequences() async throws {
        // Midway is the middle stop of City, Midway, Hilltop.
        let found = try await timetable.departures(from: Mini.midway, to: Mini.hilltop, routes: nil, after: adelaide(20270104, 7, 0), limit: 1)
        #expect(found.map(\.boardSequence) == [1])
        #expect(found.map(\.alightSequence) == [2])
    }

    @Test func stationBoardsAtThePlatformForTheDirection() async throws {
        let outbound = try await timetable.departures(from: Mini.midway, to: Mini.hilltop, routes: nil, after: adelaide(20270104, 7, 0), limit: 1)
        #expect(outbound.map(\.tripID) == [1001])
        #expect(outbound.map(\.boardStop.id) == [201])
        #expect(outbound.map(\.alightStop.id) == [203])
        // The train arrives at Midway at 07:10 and leaves at 07:11.
        #expect(outbound.map(\.departure) == [adelaide(20270104, 7, 11)])
        #expect(outbound.map(\.arrival) == [adelaide(20270104, 7, 20)])

        let inbound = try await timetable.departures(from: Mini.hilltop, to: Mini.midway, routes: nil, after: adelaide(20270104, 7, 0), limit: 1)
        #expect(inbound.map(\.tripID) == [2001])
        #expect(inbound.map(\.boardStop.id) == [204])
        #expect(inbound.map(\.alightStop.id) == [202])
        #expect(inbound.map(\.departure) == [adelaide(20270104, 7, 5)])
        #expect(inbound.map(\.arrival) == [adelaide(20270104, 7, 15)])
    }

    @Test func trainAfterMidnightBelongsToThePreviousServiceDay() async throws {
        let found = try await timetable.departures(from: Mini.city, to: Mini.hilltop, routes: nil, after: adelaide(20270109, 0, 5), limit: 2)

        #expect(found.map(\.tripID) == [1201, 1101])
        #expect(found.map(\.serviceDate) == [day(20270108), day(20270109)])
        #expect(found.map(\.departure) == [adelaide(20270109, 0, 10), adelaide(20270109, 9, 0)])
        #expect(found.map(\.arrival) == [adelaide(20270109, 0, 30), adelaide(20270109, 9, 20)])
    }

    @Test func trainAfterMidnightIsFoundFromTheEveningBefore() async throws {
        let found = try await timetable.departures(from: Mini.city, to: Mini.hilltop, routes: nil, after: adelaide(20270108, 23, 0), limit: 1)

        #expect(found.map(\.tripID) == [1201])
        #expect(found.map(\.serviceDate) == [day(20270108)])
        #expect(found.map(\.departure) == [adelaide(20270109, 0, 10)])
    }

    @Test func publicHolidayRunsOnlyTheHolidayService() async throws {
        let found = try await timetable.departures(from: Mini.city, to: Mini.hilltop, routes: nil, after: adelaide(20270126, 0, 0), limit: 10)

        let holiday = found.filter { $0.serviceDate == day(20270126) }
        #expect(holiday.map(\.tripID) == [1301])
        #expect(holiday.map(\.departure) == [adelaide(20270126, 10, 0)])
        // Wednesday is an ordinary weekday again.
        #expect(found.prefix(3).map(\.tripID) == [1301, 1001, 1002])
        #expect(found.count == 10)
    }

    @Test func publicHolidayIsReachedFromTheDayBefore() async throws {
        let found = try await timetable.departures(from: Mini.city, to: Mini.hilltop, routes: nil, after: adelaide(20270125, 17, 30), limit: 1)

        #expect(found.map(\.tripID) == [1301])
        #expect(found.map(\.serviceDate) == [day(20270126)])
    }

    @Test func setDownOnlyStopCannotBeBoarded() async throws {
        // B1X only sets down at stop 304, so from there only B1 is offered.
        let fromSetDownStop = try await timetable.departures(from: Mini.stop(304), to: Mini.stop(305), routes: nil, after: adelaide(20270104, 7, 0), limit: 3)
        #expect(fromSetDownStop.map(\.tripID) == [3001, 3002, 3001])
        #expect(fromSetDownStop.map(\.route.id) == ["B1", "B1", "B1"])
        #expect(fromSetDownStop.map(\.departure) == [adelaide(20270104, 7, 21), adelaide(20270104, 7, 51), adelaide(20270105, 7, 21)])
        #expect(fromSetDownStop.map(\.arrival) == [adelaide(20270104, 7, 25), adelaide(20270104, 7, 55), adelaide(20270105, 7, 25)])

        // Setting down there is fine, so both routes go to it.
        let toSetDownStop = try await timetable.departures(from: Mini.stop(301), to: Mini.stop(304), routes: nil, after: adelaide(20270104, 7, 0), limit: 3)
        #expect(toSetDownStop.map(\.tripID) == [3001, 4001, 3002])
        #expect(toSetDownStop.map(\.route.id) == ["B1", "B1X", "B1"])
        #expect(toSetDownStop.map(\.arrival) == [adelaide(20270104, 7, 21), adelaide(20270104, 7, 27), adelaide(20270104, 7, 51)])
    }

    @Test func weekdayBusesComeInDepartureOrderAcrossRoutes() async throws {
        let found = try await timetable.departures(from: Mini.stop(301), to: Mini.stop(305), routes: nil, after: adelaide(20270104, 6, 0), limit: 3)

        #expect(found.map(\.tripID) == [3001, 4001, 3002])
        #expect(found.map(\.route) == [Mini.b1, Mini.b1x, Mini.b1])
        #expect(found.map(\.headsign) == ["Hilltop Interchange", "Hilltop Interchange", "Hilltop Interchange"])
        #expect(found.map(\.departure) == [adelaide(20270104, 7, 10), adelaide(20270104, 7, 20), adelaide(20270104, 7, 40)])
        #expect(found.map(\.arrival) == [adelaide(20270104, 7, 25), adelaide(20270104, 7, 30), adelaide(20270104, 7, 55)])
    }

    // MARK: Route filter

    @Test func routeFilterStillFillsTheLimit() async throws {
        let onlyB1 = try await timetable.departures(from: Mini.stop(301), to: Mini.stop(305), routes: ["B1"], after: adelaide(20270104, 7, 0), limit: 3)
        #expect(onlyB1.map(\.tripID) == [3001, 3002, 3001])
        #expect(onlyB1.map(\.serviceDate) == [day(20270104), day(20270104), day(20270105)])

        let onlyExpress = try await timetable.departures(
            from: Mini.stop(301), to: Mini.stop(305), routes: ["B1X"], after: adelaide(20270104, 7, 0), limit: 2)
        #expect(onlyExpress.map(\.tripID) == [4001, 4001])
        #expect(onlyExpress.map(\.departure) == [adelaide(20270104, 7, 20), adelaide(20270105, 7, 20)])
    }

    @Test func routeFilterWithEveryRouteMatchesNoFilter() async throws {
        let after = adelaide(20270104, 7, 0)
        let filtered = try await timetable.departures(from: Mini.stop(301), to: Mini.stop(305), routes: ["B1", "B1X"], after: after, limit: 5)
        let unfiltered = try await timetable.departures(from: Mini.stop(301), to: Mini.stop(305), routes: nil, after: after, limit: 5)

        #expect(filtered == unfiltered)
        #expect(filtered.count == 5)
    }

    @Test func routeFilterWithoutAMatchingRouteGivesNothing() async throws {
        let after = adelaide(20270104, 7, 0)
        #expect(try await timetable.departures(from: Mini.stop(301), to: Mini.stop(305), routes: ["HILL"], after: after, limit: 3).isEmpty)
        #expect(try await timetable.departures(from: Mini.stop(301), to: Mini.stop(305), routes: [], after: after, limit: 3).isEmpty)
    }

    // MARK: Edges

    @Test func departureAtTheExactTimeIsIncluded() async throws {
        let onTime = try await timetable.departures(from: Mini.city, to: Mini.hilltop, routes: nil, after: adelaide(20270104, 7, 30), limit: 1)
        #expect(onTime.map(\.tripID) == [1002])

        let oneSecondLate = try await timetable.departures(from: Mini.city, to: Mini.hilltop, routes: nil, after: adelaide(20270104, 7, 30, 1), limit: 1)
        #expect(oneSecondLate.map(\.tripID) == [1003])
    }

    @Test func nonPositiveLimitGivesNothing() async throws {
        let after = adelaide(20270104, 7, 0)
        #expect(try await timetable.departures(from: Mini.city, to: Mini.hilltop, routes: nil, after: after, limit: 0).isEmpty)
        #expect(try await timetable.departures(from: Mini.city, to: Mini.hilltop, routes: nil, after: after, limit: -1).isEmpty)
    }

    @Test func wrongDirectionAndUnknownPlacesGiveNothing() async throws {
        let after = adelaide(20270104, 7, 0)
        #expect(try await timetable.departures(from: Mini.stop(305), to: Mini.stop(301), routes: nil, after: after, limit: 3).isEmpty)
        #expect(try await timetable.departures(from: Mini.stop(9999), to: Mini.stop(305), routes: nil, after: after, limit: 3).isEmpty)
        #expect(try await timetable.departures(from: Mini.stop(301), to: Mini.stop(9999), routes: nil, after: after, limit: 3).isEmpty)
    }

    @Test func weeklyServiceIsFoundSixDaysAhead() async throws {
        // The coach runs on Fridays only. From Saturday the next one is on the
        // last of the seven days searched.
        let found = try await timetable.departures(from: Mini.city, to: Mini.farville, routes: nil, after: adelaide(20270109, 8, 0), limit: 3)

        #expect(found.map(\.tripID) == [5001])
        #expect(found.map(\.route) == [Mini.c9])
        #expect(found.map(\.serviceDate) == [day(20270115)])
        #expect(found.map(\.departure) == [adelaide(20270115, 15, 0)])
        #expect(found.map(\.arrival) == [adelaide(20270115, 18, 30)])
    }

    @Test func searchEndsWithTheFeed() async throws {
        // The feed ends on Friday 2027-04-30, whose last train leaves at 00:10
        // on Saturday. Nothing follows it.
        let lastTrain = try await timetable.departures(from: Mini.city, to: Mini.hilltop, routes: nil, after: adelaide(20270501, 0, 5), limit: 5)
        #expect(lastTrain.map(\.tripID) == [1201])
        #expect(lastTrain.map(\.serviceDate) == [day(20270430)])

        #expect(try await timetable.departures(from: Mini.city, to: Mini.hilltop, routes: nil, after: adelaide(20270501, 12, 0), limit: 5).isEmpty)
    }

    @Test func nothingIsFoundMoreThanAWeekBeforeTheFeedStarts() async throws {
        #expect(try await timetable.departures(from: Mini.city, to: Mini.hilltop, routes: nil, after: adelaide(20261220, 12, 0), limit: 5).isEmpty)
    }

    // MARK: Cases the mini feed does not have

    @Test func loopPatternGivesOneRowPerTripWithItsEarliestBoarding() async throws {
        // Trip 6001 leaves stop 301 at 06:00, calls at 302 (06:05), comes back
        // to 301 (06:10), then 303 (06:15) and 302 again (06:20).
        let loop = """
            INSERT INTO pattern_stop VALUES (301, 6, 0, 0), (302, 6, 1, 0), (301, 6, 2, 0), (303, 6, 3, 0), (302, 6, 4, 0);
            INSERT INTO timing_offset VALUES (7, 0, 0, 0), (7, 1, 300, 300), (7, 2, 600, 600), (7, 3, 900, 900), (7, 4, 1200, 1200);
            INSERT INTO trip VALUES (6001, 2, 1, 6, 7, 21600, 3, 0);
            """
        try await withChangedBundle(loop) { url in
            let timetable = try SQLiteTimetable(url: url)

            let early = try await timetable.departures(from: Mini.stop(301), to: Mini.stop(302), routes: nil, after: adelaide(20270104, 5, 0), limit: 3)
            #expect(early.map(\.tripID) == [6001, 3001, 3002])
            #expect(early.first?.departure == adelaide(20270104, 6, 0))
            #expect(early.first?.arrival == adelaide(20270104, 6, 5))

            // After its first call the trip can still be caught on its second.
            let later = try await timetable.departures(from: Mini.stop(301), to: Mini.stop(302), routes: nil, after: adelaide(20270104, 6, 1), limit: 3)
            #expect(later.map(\.tripID) == [6001, 3001, 3002])
            #expect(later.first?.departure == adelaide(20270104, 6, 10))
            #expect(later.first?.arrival == adelaide(20270104, 6, 20))

            #expect(try await timetable.calls(tripID: 6001, serviceDate: day(20270104)).map(\.stop.id) == [301, 302, 301, 303, 302])
            // Stop 302 leads back to itself, which is not a destination.
            #expect(try await timetable.destinations(from: Mini.stop(302)).map(\.id) == [301, 303, 304, 305])
        }
    }

    @Test func yesterdaysLateTripDoesNotHideTodaysEarlyOne() async throws {
        // Two more weekday B1 trips: 3900 at 00:05 and 3901 at 24:30. On
        // Tuesday morning Monday's 3901 leaves after Tuesday's 3900.
        let lateAndEarly = "INSERT INTO trip VALUES (3900, 2, 1, 3, 4, 300, 3, 0), (3901, 2, 1, 3, 4, 88200, 3, 0);"
        try await withChangedBundle(lateAndEarly) { url in
            let timetable = try SQLiteTimetable(url: url)
            let after = adelaide(20270104, 23, 0)

            let next = try await timetable.departures(from: Mini.stop(301), to: Mini.stop(305), routes: nil, after: after, limit: 1)
            #expect(next.map(\.tripID) == [3900])
            #expect(next.map(\.serviceDate) == [day(20270105)])

            let nextTwo = try await timetable.departures(from: Mini.stop(301), to: Mini.stop(305), routes: nil, after: after, limit: 2)
            #expect(nextTwo.map(\.tripID) == [3900, 3901])
            #expect(nextTwo.map(\.serviceDate) == [day(20270105), day(20270104)])
            #expect(nextTwo.map(\.departure) == [adelaide(20270105, 0, 5), adelaide(20270105, 0, 30)])
        }
    }
}
