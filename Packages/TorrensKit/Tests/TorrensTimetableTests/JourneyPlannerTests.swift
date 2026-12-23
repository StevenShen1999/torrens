import Foundation
import Testing
import TorrensCore

@testable import TorrensTimetable

/// The journey planner on the mini bundle. The worked journeys are the ones
/// in `Tests/Fixtures/README.md`, under "Journeys with a change".
@Suite struct JourneyPlannerTests {
    let timetable: SQLiteTimetable
    /// 07:00 on Monday 2027-01-04.
    let monday = adelaide(20270104, 7, 0)

    init() throws {
        timetable = try Mini.timetable()
    }

    // MARK: Worked journeys

    @Test func busThenAWalkThenATrain() async throws {
        let found = try await timetable.journeys(from: Mini.stop(301), to: Mini.midway, after: monday, limit: 1)

        #expect(
            found.map(legs) == [
                [
                    "ride 4001 on 20270104: 301#0 07:20:00 > 305#2 07:30:00",
                    "walk 129 m: 305 07:30:00 > 204 07:32:09",
                    "ride 2002 on 20270104: 204#0 07:35:00 > 202#1 07:47:00",
                ]
            ])
        let journey = try #require(found.first)
        #expect(journey.departure == adelaide(20270104, 7, 20))
        #expect(journey.arrival == adelaide(20270104, 7, 47))
        #expect(journey.changes == 1)
        #expect(journey.id == "\(Int(adelaide(20270104, 7, 20).timeIntervalSince1970))|20270104-4001+20270104-2002")
    }

    @Test func ridesAreFilledAsDeparturesFillsThem() async throws {
        let journey = try #require(try await timetable.journeys(from: Mini.stop(301), to: Mini.midway, after: monday, limit: 1).first)
        let bus = try await timetable.departures(from: Mini.stop(301), to: Mini.stop(305), routes: ["B1X"], after: monday, limit: 1)
        let train = try await timetable.departures(from: Mini.hilltop, to: Mini.midway, routes: nil, after: adelaide(20270104, 7, 30), limit: 1)

        #expect(journey.rides == bus + train)
        #expect(journey.rides.map(\.route) == [Mini.b1x, Mini.hill])
        #expect(journey.rides.map(\.headsign) == ["Hilltop Interchange", "City"])
    }

    @Test func walkBetweenRidesNamesBothStops() async throws {
        let journey = try #require(try await timetable.journeys(from: Mini.stop(301), to: Mini.midway, after: monday, limit: 1).first)
        guard case .walk(let walk) = journey.legs[1] else {
            Issue.record("the second leg is not a walk")
            return
        }
        #expect(walk.from == StopRef(id: 305, name: "Zone A Hilltop Interchange", detail: "Hilltop Shopping Centre, Hilltop", code: 10305))
        #expect(walk.to == StopRef(id: 204, name: "Hilltop Station", detail: "4 Down St, Hilltop", code: 10204))
        #expect(walk.metres == 129)
        // It starts when the bus arrives and takes a second for each metre.
        #expect(walk.start == adelaide(20270104, 7, 30))
        #expect(walk.end == adelaide(20270104, 7, 32, 9))
    }

    @Test func theSameJourneyComesAgainTheNextDay() async throws {
        let found = try await timetable.journeys(from: Mini.stop(301), to: Mini.midway, after: monday, limit: 2)
        #expect(found.map(\.departure) == [adelaide(20270104, 7, 20), adelaide(20270105, 7, 20)])
        #expect(found.map(\.arrival) == [adelaide(20270104, 7, 47), adelaide(20270105, 7, 47)])
        #expect(found.map { $0.rides.map(\.serviceDate) } == [[day(20270104), day(20270104)], [day(20270105), day(20270105)]])

        let afterItLeft = try await timetable.journeys(from: Mini.stop(301), to: Mini.midway, after: adelaide(20270104, 7, 21), limit: 1)
        #expect(afterItLeft.map(\.departure) == [adelaide(20270105, 7, 20)])
    }

    @Test func busFromAStopTheExpressSkips() async throws {
        let found = try await timetable.journeys(from: Mini.stop(302), to: Mini.city, after: monday, limit: 1)
        #expect(
            found.map(legs) == [
                [
                    "ride 3001 on 20270104: 302#1 07:12:30 > 305#4 07:25:00",
                    "walk 129 m: 305 07:25:00 > 204 07:27:09",
                    "ride 2002 on 20270104: 204#0 07:35:00 > 100#2 08:00:00",
                ]
            ])
    }

    @Test func nobodyWalksTheFourHundredAndFourMetresToTheCity() async throws {
        // Stop 301 is 404 m from City Station, so the way there is by bus and train.
        let found = try await timetable.journeys(from: Mini.stop(301), to: Mini.city, after: monday, limit: 1)
        #expect(
            found.map(legs) == [
                [
                    "ride 4001 on 20270104: 301#0 07:20:00 > 305#2 07:30:00",
                    "walk 129 m: 305 07:30:00 > 204 07:32:09",
                    "ride 2002 on 20270104: 204#0 07:35:00 > 100#2 08:00:00",
                ]
            ])
    }

    @Test func aChangeAtOneStopIsTwoRidesInARow() async throws {
        let found = try await timetable.journeys(from: Mini.midway, to: Mini.farville, after: adelaide(20270108, 7, 0), limit: 3)
        #expect(
            found.map(legs) == [
                [
                    "ride 2002 on 20270108: 202#1 07:47:00 > 100#2 08:00:00",
                    "ride 5001 on 20270108: 100#0 15:00:00 > 401#1 18:30:00",
                ]
            ])
        #expect(found.map(\.changes) == [1])
    }

    @Test func journeysThatEndWithAWalk() async throws {
        let found = try await timetable.journeys(from: Mini.stop(301), to: Mini.hilltop, after: monday, limit: 3)
        #expect(
            found.map(legs) == [
                ["ride 3001 on 20270104: 301#0 07:10:00 > 305#4 07:25:00", "walk 129 m: 305 07:25:00 > 204 07:27:09"],
                ["ride 4001 on 20270104: 301#0 07:20:00 > 305#2 07:30:00", "walk 129 m: 305 07:30:00 > 204 07:32:09"],
                ["ride 3002 on 20270104: 301#0 07:40:00 > 305#4 07:55:00", "walk 129 m: 305 07:55:00 > 204 07:57:09"],
            ])
        #expect(found.map(\.arrival) == [adelaide(20270104, 7, 27, 9), adelaide(20270104, 7, 32, 9), adelaide(20270104, 7, 57, 9)])
        #expect(found.map(\.changes) == [0, 0, 0])
    }

    @Test func journeysThatBeginWithAWalk() async throws {
        let found = try await timetable.journeys(from: Mini.stop(305), to: Mini.city, after: monday, limit: 2)
        // The walk ends exactly when the train leaves.
        #expect(
            found.map(legs) == [
                ["walk 129 m: 305 07:02:51 > 204 07:05:00", "ride 2001 on 20270104: 204#0 07:05:00 > 100#2 07:25:00"],
                ["walk 129 m: 305 07:32:51 > 204 07:35:00", "ride 2002 on 20270104: 204#0 07:35:00 > 100#2 08:00:00"],
            ])
        #expect(found.map(\.departure) == [adelaide(20270104, 7, 2, 51), adelaide(20270104, 7, 32, 51)])
    }

    @Test func aWalkAtTheStartHasToBeSetOffOnInTime() async throws {
        // At 07:02:52 the 129 m to the 07:05 train can no longer be walked.
        let found = try await timetable.journeys(from: Mini.stop(305), to: Mini.city, after: adelaide(20270104, 7, 2, 52), limit: 1)
        #expect(found.map(\.departure) == [adelaide(20270104, 7, 32, 51)])
    }

    @Test func aWeekendWithOnlyAnOvernightWaitGoesOnToMonday() async throws {
        // The only bus reaches stop 305 at 10:15, after Saturday's only train
        // has gone, and Sunday's train is nearly a day's wait. Monday's 27
        // minutes are in sight from the end of Saturday's board, so the
        // overnight wait is left out as drawn out, as the reference planner
        // does, and the list goes on to Monday.
        let found = try await timetable.journeys(from: Mini.stop(301), to: Mini.midway, after: adelaide(20270109, 7, 0), limit: 2)
        #expect(
            found.map(legs) == [
                [
                    "ride 4001 on 20270111: 301#0 07:20:00 > 305#2 07:30:00",
                    "walk 129 m: 305 07:30:00 > 204 07:32:09",
                    "ride 2002 on 20270111: 204#0 07:35:00 > 202#1 07:47:00",
                ],
                [
                    "ride 4001 on 20270112: 301#0 07:20:00 > 305#2 07:30:00",
                    "walk 129 m: 305 07:30:00 > 204 07:32:09",
                    "ride 2002 on 20270112: 204#0 07:35:00 > 202#1 07:47:00",
                ],
            ])
    }

    // MARK: Direct services

    @Test(arguments: [
        (100, 501, 20270104, 7, 15, 4),
        (100, 500, 20270104, 7, 0, 5),
        (500, 501, 20270104, 7, 0, 3),
        (501, 500, 20270104, 7, 0, 3),
        (301, 305, 20270104, 7, 0, 3),
        (301, 304, 20270104, 7, 0, 4),
        (100, 401, 20270106, 12, 0, 1),
        (100, 501, 20270109, 0, 5, 2),
    ])
    func directJourneysAreTheServicesDeparturesLists(origin: Int, destination: Int, date: Int, hour: Int, minute: Int, limit: Int) async throws {
        let after = adelaide(date, hour, minute)
        let direct = try await timetable.departures(from: Mini.stop(origin), to: Mini.stop(destination), routes: nil, after: after, limit: limit)
        let found = try await timetable.journeys(from: Mini.stop(origin), to: Mini.stop(destination), after: after, limit: limit)

        #expect(direct.count == limit)
        #expect(found == direct.map(Journey.init(direct:)))
    }

    @Test func aServiceThatLeftAMomentAgoIsNotListed() async throws {
        let onTheDot = try await timetable.journeys(from: Mini.city, to: Mini.hilltop, after: adelaide(20270104, 7, 30), limit: 1)
        #expect(onTheDot.flatMap(\.rides).map(\.tripID) == [1002])
        let justAfter = try await timetable.journeys(from: Mini.city, to: Mini.hilltop, after: adelaide(20270104, 7, 30).addingTimeInterval(0.5), limit: 1)
        #expect(justAfter.flatMap(\.rides).map(\.tripID) == [1003])
    }

    @Test func aServiceThatCallsTwiceIsListedAsDeparturesListsIt() async throws {
        // B1 made into a loop: stop 301, 302, 301 again, 304, 305. Trip 3001
        // calls at stop 301 at 07:10 and at 07:17. Boarding at 07:17 sets off
        // later and arrives no later, which is what the search prefers, but
        // one ride with no walk is the ride `departures` lists.
        try await withChangedBundle("UPDATE pattern_stop SET stop_id = 301 WHERE pattern_id = 3 AND seq = 2") { url in
            let changed = try SQLiteTimetable(url: url)
            let direct = try await changed.departures(from: Mini.stop(301), to: Mini.stop(304), routes: nil, after: monday, limit: 3)
            let found = try await changed.journeys(from: Mini.stop(301), to: Mini.stop(304), after: monday, limit: 3)
            #expect(found == direct.map(Journey.init(direct:)))
            #expect(
                found.map(legs) == [
                    ["ride 3001 on 20270104: 301#0 07:10:00 > 304#3 07:21:00"],
                    ["ride 4001 on 20270104: 301#0 07:20:00 > 304#1 07:27:00"],
                    ["ride 3002 on 20270104: 301#0 07:40:00 > 304#3 07:51:00"],
                ])

            // Once the first call has gone, both list the second.
            let later = adelaide(20270104, 7, 11)
            let second = try await changed.journeys(from: Mini.stop(301), to: Mini.stop(304), after: later, limit: 1)
            #expect(second.map(legs) == [["ride 3001 on 20270104: 301#2 07:17:00 > 304#3 07:21:00"]])
            #expect(
                second
                    == (try await changed.departures(from: Mini.stop(301), to: Mini.stop(304), routes: nil, after: later, limit: 1)).map(Journey.init(direct:)))
        }
    }

    // MARK: Route filter

    @Test func routeFilterGivesDirectServicesOnThoseRoutes() async throws {
        let options = JourneyOptions(routes: ["B1"])
        let found = try await timetable.journeys(from: Mini.stop(301), to: Mini.stop(305), options: options, after: monday, limit: 3)
        let direct = try await timetable.departures(from: Mini.stop(301), to: Mini.stop(305), routes: ["B1"], after: monday, limit: 3)

        #expect(found == direct.map(Journey.init(direct:)))
        #expect(found.flatMap(\.rides).map(\.tripID) == [3001, 3002, 3001])
    }

    @Test func routeFilterLeavesOutJourneysWithAChange() async throws {
        let options = JourneyOptions(routes: ["B1X", "HILL"])
        #expect(try await timetable.journeys(from: Mini.stop(301), to: Mini.midway, options: options, after: monday, limit: 3).isEmpty)
        // Nor does it walk: without the filter this pair ends with a walk.
        #expect(try await timetable.journeys(from: Mini.stop(301), to: Mini.hilltop, options: options, after: monday, limit: 3).isEmpty)
        #expect(try await timetable.journeys(from: Mini.stop(301), to: Mini.stop(305), options: JourneyOptions(routes: []), after: monday, limit: 3).isEmpty)
    }

    // MARK: Changes

    @Test func aChangeWithAWalkNeedsTheBufferAndTheWalk() async throws {
        // Trip 4001 reaches stop 305 at 07:30:00. With 120 s and 129 m, the
        // train at stop 204 can be boarded from 07:34:09.
        try await withChangedBundle("UPDATE trip SET start = 27249 WHERE id = 2002") { url in
            let found = try await SQLiteTimetable(url: url).journeys(from: Mini.stop(301), to: Mini.midway, after: monday, limit: 1)
            #expect(
                found.map(legs) == [
                    [
                        "ride 4001 on 20270104: 301#0 07:20:00 > 305#2 07:30:00",
                        "walk 129 m: 305 07:30:00 > 204 07:32:09",
                        "ride 2002 on 20270104: 204#0 07:34:09 > 202#1 07:46:09",
                    ]
                ])
        }
        // One second earlier it is missed, and only the earlier bus connects.
        try await withChangedBundle("UPDATE trip SET start = 27248 WHERE id = 2002") { url in
            let found = try await SQLiteTimetable(url: url).journeys(from: Mini.stop(301), to: Mini.midway, after: monday, limit: 1)
            #expect(
                found.map(legs) == [
                    [
                        "ride 3001 on 20270104: 301#0 07:10:00 > 305#4 07:25:00",
                        "walk 129 m: 305 07:25:00 > 204 07:27:09",
                        "ride 2002 on 20270104: 204#0 07:34:08 > 202#1 07:46:08",
                    ]
                ])
        }
    }

    @Test func aChangeAtOneStopNeedsTheBufferAlone() async throws {
        // Train 2002 reaches City Station at 08:00:00.
        let friday = adelaide(20270108, 7, 0)
        try await withChangedBundle("UPDATE trip SET start = 28920 WHERE id = 5001") { url in
            let found = try await SQLiteTimetable(url: url).journeys(from: Mini.midway, to: Mini.farville, after: friday, limit: 1)
            #expect(
                found.map(legs) == [
                    ["ride 2002 on 20270108: 202#1 07:47:00 > 100#2 08:00:00", "ride 5001 on 20270108: 100#0 08:02:00 > 401#1 11:32:00"]
                ])
        }
        try await withChangedBundle("UPDATE trip SET start = 28919 WHERE id = 5001") { url in
            let found = try await SQLiteTimetable(url: url).journeys(from: Mini.midway, to: Mini.farville, after: friday, limit: 1)
            #expect(
                found.map(legs) == [
                    ["ride 2001 on 20270108: 202#1 07:15:00 > 100#2 07:25:00", "ride 5001 on 20270108: 100#0 08:01:59 > 401#1 11:31:59"]
                ])
        }
    }

    @Test func aWalkAtTheEndNeedsNoBuffer() async throws {
        // From City Station to the bus interchange: the train, then 158 m.
        let found = try await timetable.journeys(from: Mini.city, to: Mini.stop(305), after: monday, limit: 1)
        #expect(found.map(legs) == [["ride 1001 on 20270104: 100#0 07:00:00 > 203#2 07:20:00", "walk 158 m: 203 07:20:00 > 305 07:22:38"]])
    }

    @Test func noMoreChangesThanAskedFor() async throws {
        // Stop 301 to Farville on a Friday: bus, train, coach.
        let friday = adelaide(20270108, 7, 0)
        let two = [
            "ride 4001 on 20270108: 301#0 07:20:00 > 305#2 07:30:00",
            "walk 129 m: 305 07:30:00 > 204 07:32:09",
            "ride 2002 on 20270108: 204#0 07:35:00 > 100#2 08:00:00",
            "ride 5001 on 20270108: 100#0 15:00:00 > 401#1 18:30:00",
        ]
        #expect(try await timetable.journeys(from: Mini.stop(301), to: Mini.farville, after: friday, limit: 3, maxChanges: 0).isEmpty)
        #expect(try await timetable.journeys(from: Mini.stop(301), to: Mini.farville, after: friday, limit: 3, maxChanges: 1).isEmpty)
        #expect(try await timetable.journeys(from: Mini.stop(301), to: Mini.farville, after: friday, limit: 3, maxChanges: 2).map(legs) == [two])
        #expect(try await timetable.journeys(from: Mini.stop(301), to: Mini.farville, after: friday, limit: 3, maxChanges: 3).map(legs) == [two])

        // One change is enough for Midway, none is not.
        #expect(try await timetable.journeys(from: Mini.stop(301), to: Mini.midway, after: monday, limit: 3, maxChanges: 0).isEmpty)
        #expect(try await timetable.journeys(from: Mini.stop(301), to: Mini.midway, after: monday, limit: 1, maxChanges: 1).map(\.changes) == [1])
        // Without changes there are still walks at either end.
        #expect(try await timetable.journeys(from: Mini.stop(301), to: Mini.hilltop, after: monday, limit: 3, maxChanges: 0).count == 3)
        #expect(try await timetable.journeys(from: Mini.stop(301), to: Mini.midway, after: monday, limit: 1, maxChanges: -1).isEmpty)
    }

    // MARK: Boarding and alighting

    @Test func nobodyBoardsWhereAServiceOnlySetsDown() async throws {
        // B1X sets down at stop 304 at 07:27 and reaches stop 305 at 07:30,
        // sooner than either B1. It takes nobody on there.
        let found = try await timetable.journeys(from: Mini.stop(304), to: Mini.stop(305), after: monday, limit: 2)
        #expect(
            found.map(legs) == [
                ["ride 3001 on 20270104: 304#3 07:21:00 > 305#4 07:25:00"],
                ["ride 3002 on 20270104: 304#3 07:51:00 > 305#4 07:55:00"],
            ])
    }

    @Test func nobodyGetsOffWhereAServiceOnlyPicksUp() async throws {
        // With B1X not setting down at stop 305, only B1 goes there.
        try await withChangedBundle("UPDATE pattern_stop SET flags = 4 WHERE stop_id = 305 AND pattern_id = 4") { url in
            let changed = try SQLiteTimetable(url: url)
            let found = try await changed.journeys(from: Mini.stop(301), to: Mini.stop(305), after: monday, limit: 2)
            #expect(found.flatMap(\.rides).map(\.tripID) == [3001, 3002])
            // And the train is reached by B1 alone.
            let toMidway = try await changed.journeys(from: Mini.stop(301), to: Mini.midway, after: monday, limit: 1)
            #expect(toMidway.map { $0.rides.map(\.tripID) } == [[3001, 2002]])
        }
    }

    // MARK: Stations

    @Test func aStationStandsForItsPlatformsAtBothEnds() async throws {
        // Outbound from platform 201, inbound from platform 202.
        let outbound = try await timetable.journeys(from: Mini.midway, to: Mini.hilltop, after: monday, limit: 1)
        #expect(outbound.map(legs) == [["ride 1001 on 20270104: 201#1 07:11:00 > 203#2 07:20:00"]])
        let inbound = try await timetable.journeys(from: Mini.midway, to: Mini.city, after: monday, limit: 1)
        #expect(inbound.map(legs) == [["ride 2001 on 20270104: 202#1 07:15:00 > 100#2 07:25:00"]])
        // On foot, Hilltop Station is reached at its nearer platform: 204 is
        // 129 m from the bus interchange, 203 is 158 m.
        let onFoot = try await timetable.journeys(from: Mini.stop(304), to: Mini.hilltop, after: monday, limit: 1)
        #expect(onFoot.map(legs) == [["ride 3001 on 20270104: 304#3 07:21:00 > 305#4 07:25:00", "walk 129 m: 305 07:25:00 > 204 07:27:09"]])
    }

    @Test func platformsOfOneStationAreAWalkApart() async throws {
        // With outbound trains not setting down at Midway, the way there from
        // the city is out to Hilltop, across to the other platform, and back.
        try await withChangedBundle("UPDATE pattern_stop SET flags = 4 WHERE stop_id = 201") { url in
            let found = try await SQLiteTimetable(url: url).journeys(from: Mini.city, to: Mini.midway, after: monday, limit: 1)
            #expect(
                found.map(legs) == [
                    [
                        "ride 1001 on 20270104: 100#0 07:00:00 > 203#2 07:20:00",
                        "walk 28 m: 203 07:20:00 > 204 07:20:28",
                        "ride 2002 on 20270104: 204#0 07:35:00 > 202#1 07:47:00",
                    ]
                ])
        }
    }

    // MARK: Service days

    @Test func afterMidnightTheLastTrainOfThePreviousServiceDayStillRuns() async throws {
        let found = try await timetable.journeys(from: Mini.city, to: Mini.hilltop, after: adelaide(20270109, 0, 5), limit: 2)
        #expect(
            found.map(legs) == [
                ["ride 1201 on 20270108: 100#0 00:10:00 > 203#2 00:30:00"],
                ["ride 1101 on 20270109: 100#0 09:00:00 > 203#2 09:20:00"],
            ])
        #expect(found.first?.departure == adelaide(20270109, 0, 10))
    }

    @Test func aJourneyCanChangeOntoATripOfThePreviousServiceDay() async throws {
        // Friday's 24:10 train, moved to start at Hilltop's inbound platform
        // pattern, is caught after midnight from the bus interchange.
        try await withChangedBundle("UPDATE trip SET pattern = 2, timing = 2, headsign = 2 WHERE id = 1201") { url in
            let found = try await SQLiteTimetable(url: url).journeys(from: Mini.stop(305), to: Mini.city, after: adelaide(20270109, 0, 0), limit: 1)
            #expect(found.map(legs) == [["walk 129 m: 305 00:07:51 > 204 00:10:00", "ride 1201 on 20270108: 204#0 00:10:00 > 100#2 00:30:00"]])
        }
    }

    @Test func aCalendarExceptionChangesTheDay() async throws {
        // Tuesday 2027-01-26 is a public holiday: the weekday services do not
        // run, and one train runs on that date alone.
        let tuesday = adelaide(20270126, 6, 0)
        let trains = try await timetable.journeys(from: Mini.city, to: Mini.hilltop, after: tuesday, limit: 4)
        #expect(trains.flatMap(\.rides).map(\.tripID) == [1301, 1001, 1002, 1003])
        #expect(trains.flatMap(\.rides).map(\.serviceDate) == [day(20270126), day(20270127), day(20270127), day(20270127)])
        #expect(trains.first?.departure == adelaide(20270126, 10, 0))

        // No bus runs that day, so the first journey with a change is Wednesday's.
        let withChange = try await timetable.journeys(from: Mini.stop(301), to: Mini.midway, after: tuesday, limit: 1)
        #expect(withChange.map(\.departure) == [adelaide(20270127, 7, 20)])
    }

    @Test func theDayTheClocksGoBackKeepsItsLateTrips() async throws {
        // Sunday 2027-04-04: clocks go back at 03:00, so the day's timetable
        // counts from 01:00 on the clock, and Saturday's trips after midnight
        // run before that. Here Saturday's service gets a 24:10 train.
        try await withChangedBundle("UPDATE trip SET service = 2 WHERE id = 1201") { url in
            let changed = try SQLiteTimetable(url: url)
            for minute in [0, 5, 10] {
                let after = adelaide(20270404, 0, minute)
                let direct = try await changed.departures(from: Mini.city, to: Mini.hilltop, routes: nil, after: after, limit: 2)
                let found = try await changed.journeys(from: Mini.city, to: Mini.hilltop, after: after, limit: 2)
                #expect(found == direct.map(Journey.init(direct:)))
                #expect(found.flatMap(\.rides).map(\.tripID) == [1201, 1101])
                #expect(found.first?.rides.first?.serviceDate == day(20270403))
                #expect(found.first?.departure == adelaide(20270404, 0, 10))
            }
            let later = try await changed.journeys(from: Mini.city, to: Mini.hilltop, after: adelaide(20270404, 0, 11), limit: 1)
            #expect(later.flatMap(\.rides).map(\.tripID) == [1101])
            #expect(later.first?.departure == adelaide(20270404, 9, 0))
        }
    }

    @Test func theDayTheClocksGoBackHasAnHourTwice() async throws {
        // A 26:30 train on Saturday's service runs at 02:30 on Sunday's
        // clock, the first time round. An hour later the clock shows 02:30
        // again and the train has gone.
        try await withChangedBundle("UPDATE trip SET service = 2, start = 95400 WHERE id = 1201") { url in
            let changed = try SQLiteTimetable(url: url)
            let firstTime = adelaide(20270404, 1, 45).addingTimeInterval(30 * 60)
            let found = try await changed.journeys(from: Mini.city, to: Mini.hilltop, after: firstTime, limit: 1)
            #expect(found.flatMap(\.rides).map(\.tripID) == [1201])
            #expect(found.first?.departure == adelaide(20270404, 1, 45).addingTimeInterval(45 * 60))
            #expect(
                found == (try await changed.departures(from: Mini.city, to: Mini.hilltop, routes: nil, after: firstTime, limit: 1)).map(Journey.init(direct:)))

            let secondTime = firstTime.addingTimeInterval(3600)
            let next = try await changed.journeys(from: Mini.city, to: Mini.hilltop, after: secondTime, limit: 1)
            #expect(next.flatMap(\.rides).map(\.tripID) == [1101])
        }
    }

    // MARK: Which journeys are listed

    @Test func aJourneyBeatenByAnotherIsLeftOut() async throws {
        // Bus 3001 (07:10) reaches the same train as bus 4001 (07:20): it
        // sets off earlier and arrives no sooner.
        let toMidway = try await timetable.journeys(from: Mini.stop(301), to: Mini.midway, after: monday, limit: 3)
        #expect(toMidway.map { $0.rides.map(\.tripID) } == [[4001, 2002], [4001, 2002], [4001, 2002]])
        #expect(toMidway.map { $0.rides[0].serviceDate } == [day(20270104), day(20270105), day(20270106)])
        // Train 2001 (07:15) reaches the same coach as train 2002 (07:47).
        let toFarville = try await timetable.journeys(from: Mini.midway, to: Mini.farville, after: adelaide(20270108, 7, 0), limit: 4)
        #expect(toFarville.map { $0.rides.map(\.tripID) } == [[2002, 5001]])
    }

    @Test func aJourneyFarSlowerThanTheQuickestIsLeftOut() async throws {
        // From stop 304 the 07:21 bus reaches the 07:35 train: 39 minutes to
        // the city. The 07:51 bus reaches no train until Tuesday's 07:05. It
        // is beaten by nothing, but takes far more than twice 39 minutes plus
        // 30, so it is not listed.
        let found = try await timetable.journeys(from: Mini.stop(304), to: Mini.city, after: monday, limit: 2)
        #expect(found.map(\.departure) == [adelaide(20270104, 7, 21), adelaide(20270105, 7, 21)])
        #expect(found.map(\.arrival) == [adelaide(20270104, 8, 0), adelaide(20270105, 8, 0)])
    }

    @Test func journeysComeInOrderOfDeparture() async throws {
        for (origin, destination) in [(301, 501), (305, 100), (100, 501), (301, 305), (100, 305)] {
            let found = try await timetable.journeys(from: Mini.stop(origin), to: Mini.stop(destination), after: monday, limit: 20)
            #expect(found.count > 1)
            #expect(found.map(\.departure) == found.map(\.departure).sorted())
            #expect(found.allSatisfy { $0.departure >= monday })
            #expect(Set(found.map(\.id)).count == found.count)
        }
    }

    // MARK: Limits and empty answers

    @Test func limitCutsTheListShort() async throws {
        let six = try await timetable.journeys(from: Mini.stop(301), to: Mini.hilltop, after: monday, limit: 6)
        #expect(six.count == 6)
        for limit in 1...5 {
            let found = try await timetable.journeys(from: Mini.stop(301), to: Mini.hilltop, after: monday, limit: limit)
            #expect(found == Array(six.prefix(limit)))
        }
        #expect(try await timetable.journeys(from: Mini.stop(301), to: Mini.hilltop, after: monday, limit: 0).isEmpty)
        #expect(try await timetable.journeys(from: Mini.stop(301), to: Mini.hilltop, after: monday, limit: -1).isEmpty)
    }

    @Test func aShortListGoesOnThroughTheDaysDeparturesSearches() async throws {
        // Three buses on each weekday and one on each weekend day. The
        // list ends with Sunday, the last of the seven days searched.
        let found = try await timetable.journeys(from: Mini.stop(301), to: Mini.hilltop, after: monday, limit: 50)
        #expect(found.count == 17)
        #expect(found.map(\.departure) == found.map(\.departure).sorted())
        #expect(found.last?.departure == adelaide(20270110, 10, 0))
        #expect(Set(found.map(\.id)).count == 17)

        // The Friday coach, asked about on a Monday.
        let coach = try await timetable.journeys(from: Mini.city, to: Mini.farville, after: monday, limit: 3)
        #expect(coach.map(legs) == [["ride 5001 on 20270108: 100#0 15:00:00 > 401#1 18:30:00"]])
        #expect(coach.first?.departure == adelaide(20270108, 15, 0))
    }

    @Test func noJourneyGivesAnEmptyList() async throws {
        // Nothing comes back from Farville, and nothing calls at stop 306.
        #expect(try await timetable.journeys(from: Mini.farville, to: Mini.city, after: monday, limit: 3).isEmpty)
        #expect(try await timetable.journeys(from: Mini.stop(306), to: Mini.city, after: monday, limit: 3).isEmpty)
        #expect(try await timetable.journeys(from: Mini.city, to: Mini.stop(306), after: monday, limit: 3).isEmpty)
        // A place the timetable does not have.
        #expect(try await timetable.journeys(from: Mini.stop(999), to: Mini.city, after: monday, limit: 3).isEmpty)
        #expect(try await timetable.journeys(from: Mini.city, to: Mini.stop(999), after: monday, limit: 3).isEmpty)
        // The last coach of the timetable has left.
        #expect(try await timetable.journeys(from: Mini.city, to: Mini.farville, after: adelaide(20270430, 15, 1), limit: 3).isEmpty)
        // After the timetable's last day.
        #expect(try await timetable.journeys(from: Mini.city, to: Mini.hilltop, after: adelaide(20270502, 7, 0), limit: 3).isEmpty)
    }

    @Test func theSameQuestionGetsTheSameAnswer() async throws {
        let first = try await timetable.journeys(from: Mini.stop(301), to: Mini.midway, after: monday, limit: 10)
        // Other days and pairs in between must not change it.
        _ = try await timetable.journeys(from: Mini.city, to: Mini.hilltop, after: adelaide(20270109, 0, 5), limit: 10)
        _ = try await timetable.journeys(from: Mini.midway, to: Mini.farville, after: adelaide(20270108, 7, 0), limit: 10)
        _ = try await timetable.journeys(from: Mini.stop(305), to: Mini.city, after: adelaide(20270126, 6, 0), limit: 10)
        let second = try await timetable.journeys(from: Mini.stop(301), to: Mini.midway, after: monday, limit: 10)
        let fresh = try await Mini.timetable().journeys(from: Mini.stop(301), to: Mini.midway, after: monday, limit: 10)

        #expect(!first.isEmpty)
        #expect(first == second)
        #expect(first == fresh)
    }
}
