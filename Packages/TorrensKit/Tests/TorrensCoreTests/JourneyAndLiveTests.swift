import Foundation
import Testing

@testable import TorrensCore

private func time(_ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
    AdelaideCalendar.date(on: ServiceDate(yyyymmdd: 20270105), secondsIntoServiceDay: hour * 3600 + minute * 60 + second)
}

private func ride(_ tripID: Int, from board: Int, to alight: Int, leaving departure: Date, arriving arrival: Date) -> Departure {
    Departure(
        tripID: tripID, serviceDate: ServiceDate(yyyymmdd: 20270105), route: PreviewTimetable.trainRoute, headsign: "Somewhere",
        departure: departure, arrival: arrival, boardStop: StopRef(id: board, name: "Board"), alightStop: StopRef(id: alight, name: "Alight"))
}

@Suite struct JourneyTests {
    @Test func aDirectJourneyIsItsRide() {
        let service = ride(7, from: 1, to: 2, leaving: time(10, 0), arriving: time(10, 20))
        let journey = Journey(direct: service)
        #expect(journey.rides == [service])
        #expect(journey.changes == 0)
        #expect(journey.departure == time(10, 0))
        #expect(journey.arrival == time(10, 20))
    }

    @Test func timesComeFromTheFirstAndLastLegWhateverTheyAre() {
        let first = ride(7, from: 1, to: 2, leaving: time(10, 0), arriving: time(10, 20))
        let second = ride(8, from: 3, to: 4, leaving: time(10, 30), arriving: time(10, 50))
        let stop = StopRef(id: 2, name: "A"), other = StopRef(id: 3, name: "B")
        let between = Walk(from: stop, to: other, metres: 150, start: time(10, 20), end: time(10, 22, 30))
        let toTheDoor = Walk(from: StopRef(id: 4, name: "C"), to: StopRef(id: 5, name: "D"), metres: 60, start: time(10, 50), end: time(10, 51))
        let journey = Journey(legs: [.ride(first), .walk(between), .ride(second), .walk(toTheDoor)])

        #expect(journey.rides == [first, second])
        #expect(journey.changes == 1)
        #expect(journey.departure == time(10, 0))
        #expect(journey.arrival == time(10, 51))
    }

    @Test func idsTellJourneysApart() {
        let early = ride(7, from: 1, to: 2, leaving: time(10, 0), arriving: time(10, 20))
        let late = ride(9, from: 1, to: 2, leaving: time(10, 15), arriving: time(10, 35))
        let onward = ride(8, from: 2, to: 4, leaving: time(10, 40), arriving: time(10, 50))
        let ids = [Journey(direct: early), Journey(direct: late), Journey(legs: [.ride(early), .ride(onward)]), Journey(legs: [.ride(late), .ride(onward)])]
            .map(\.id)
        #expect(Set(ids).count == 4)
    }
}

@Suite struct PreviewJourneyTests {
    let timetable = PreviewTimetable()

    @Test func sameNetworkGivesDirectServices() async throws {
        let journeys = try await timetable.journeys(
            from: PreviewTimetable.city, to: PreviewTimetable.hilltop, options: JourneyOptions(), after: time(10, 2), limit: 3)
        let direct = try await timetable.departures(from: PreviewTimetable.city, to: PreviewTimetable.hilltop, routes: nil, after: time(10, 2), limit: 3)
        #expect(journeys == direct.map(Journey.init(direct:)))
    }

    @Test func busToTrainRidesWalksAndRidesAgain() async throws {
        let journeys = try await timetable.journeys(
            from: PreviewTimetable.kingStreet, to: PreviewTimetable.city, options: JourneyOptions(), after: time(10, 2), limit: 2)
        #expect(journeys.count == 2)
        let journey = try #require(journeys.first)
        guard case .ride(let bus) = journey.legs[0], case .walk(let walk) = journey.legs[1], case .ride(let train) = journey.legs[2] else {
            Issue.record("expected ride, walk, ride: \(journey.legs)")
            return
        }
        #expect(journey.changes == 1)
        #expect(bus.route == PreviewTimetable.busRoute)
        #expect(bus.departure == time(10, 15))
        #expect(bus.alightStop.id == PreviewTimetable.interchange.id)
        #expect(walk.metres == 150)
        #expect(walk.start == bus.arrival)
        #expect(walk.end == time(10, 37, 30))
        #expect(train.route == PreviewTimetable.trainRoute)
        #expect(train.boardStop.id == PreviewTimetable.hilltop.id)
        // 10:35 off the bus, 150 s of walking and a 120 s buffer: the 10:45.
        #expect(train.departure == time(10, 45))
        #expect(journey.arrival == time(11, 5))
        #expect(journeys[1].departure == time(10, 30))
    }

    @Test func aRouteFilterOrNoChangesMeansNoJourneyAcrossNetworks() async throws {
        let filtered = try await timetable.journeys(
            from: PreviewTimetable.kingStreet, to: PreviewTimetable.city, options: JourneyOptions(routes: ["B1"]), after: time(10, 2), limit: 2)
        #expect(filtered.isEmpty)
        let noChanges = try await timetable.journeys(
            from: PreviewTimetable.kingStreet, to: PreviewTimetable.city, options: JourneyOptions(maxChanges: 0), after: time(10, 2), limit: 2)
        #expect(noChanges.isEmpty)
    }

    @Test func startingAtTheWalkLeavesInTimeForTheOnwardService() async throws {
        let journeys = try await timetable.journeys(
            from: PreviewTimetable.interchange, to: PreviewTimetable.city, options: JourneyOptions(), after: time(10, 2), limit: 1)
        let journey = try #require(journeys.first)
        #expect(journey.changes == 0)
        #expect(journey.departure == time(10, 12, 30))
        #expect(journey.rides.map(\.departure) == [time(10, 15)])
    }

    @Test func positionsAndStraightPaths() async throws {
        let positions = try await timetable.coordinates(ofStops: [100, 501, 999])
        #expect(positions.keys.sorted() == [100, 501])
        let path = try await timetable.path(tripID: 1, serviceDate: ServiceDate(yyyymmdd: 20270105), from: 0, to: 2)
        #expect(path == [PreviewTimetable.positions[100], PreviewTimetable.positions[501]])
        #expect(try await timetable.path(tripID: 1, serviceDate: ServiceDate(yyyymmdd: 20270105), from: 0, to: 9).isEmpty)
    }
}

@Suite struct LiveMatchingTests {
    private let service = ride(7, from: 10, to: 30, leaving: time(10, 0), arriving: time(10, 20))

    private func predictions(_ stops: [LiveStopTime]) -> LivePredictions {
        LivePredictions(asOf: time(9, 59), trips: [7: stops])
    }

    @Test func matchesBoardingAndAlightingStopsById() {
        let live = predictions([
            LiveStopTime(sequence: 4, stopID: 10, arrival: time(10, 2), departure: time(10, 3)),
            LiveStopTime(sequence: 5, stopID: 20, arrival: time(10, 12)),
            LiveStopTime(sequence: 6, stopID: 30, arrival: time(10, 24), departure: time(10, 25)),
        ])
        let times = live.times(for: service)
        #expect(times.departure == time(10, 3))
        #expect(times.arrival == time(10, 24))
    }

    @Test func fallsBackToTheOtherTimeWhenTheFeedGivesOnlyOne() {
        let live = predictions([LiveStopTime(sequence: 1, stopID: 10, arrival: time(10, 2)), LiveStopTime(sequence: 2, stopID: 30, departure: time(10, 26))])
        let times = live.times(for: service)
        #expect(times.departure == time(10, 2))
        #expect(times.arrival == time(10, 26))
    }

    @Test func onALoopTheAlightingStopIsTheOneAfterBoarding() {
        // The trip calls at stop 30 before stop 10 as well.
        let live = predictions([
            LiveStopTime(sequence: 1, stopID: 30, arrival: time(9, 50)),
            LiveStopTime(sequence: 2, stopID: 10, departure: time(10, 1)),
            LiveStopTime(sequence: 3, stopID: 30, arrival: time(10, 21)),
        ])
        #expect(live.times(for: service).arrival == time(10, 21))
    }

    @Test func onALoopTheBoardingStopIsTheCallBeforeAlighting() {
        // The trip calls at stop 10 twice; the ride boards at the second call.
        let live = predictions([
            LiveStopTime(sequence: 1, stopID: 10, arrival: time(9, 40)),
            LiveStopTime(sequence: 2, stopID: 20, arrival: time(9, 50)),
            LiveStopTime(sequence: 3, stopID: 10, arrival: time(10, 2)),
            LiveStopTime(sequence: 4, stopID: 30, arrival: time(10, 23)),
        ])
        let times = live.times(for: service)
        #expect(times.departure == time(10, 2))
        #expect(times.arrival == time(10, 23))
    }

    @Test func previewLiveCoversARideInEitherDirection() async throws {
        let back = try await PreviewTimetable().departures(
            from: PreviewTimetable.hilltop, to: PreviewTimetable.city, routes: nil, after: time(10, 2), limit: 1)
        let service = try #require(back.first)
        let live = try await PreviewLive(delaySeconds: 120).predictions(feedVersion: 9001, tripIDs: [service.tripID])
        let times = live.times(for: service)
        #expect(times.departure == service.departure.addingTimeInterval(120))
        #expect(times.arrival == service.arrival.addingTimeInterval(120))
    }

    @Test func missingTripsAndStopsGiveNothing() {
        #expect(LivePredictions(asOf: time(9, 59), trips: [:]).times(for: service).departure == nil)
        let passed = predictions([LiveStopTime(sequence: 6, stopID: 30, arrival: time(10, 24))])
        #expect(passed.times(for: service).departure == nil)
        #expect(passed.times(for: service).arrival == time(10, 24))
    }

    @Test func anotherDaysRunOfTheSameTripIsIgnored() {
        let yesterday = predictions([
            LiveStopTime(sequence: 1, stopID: 10, departure: time(10, 3).addingTimeInterval(-86400)),
            LiveStopTime(sequence: 2, stopID: 30, arrival: time(10, 24).addingTimeInterval(-86400)),
        ])
        let times = yesterday.times(for: service)
        #expect(times.departure == nil)
        #expect(times.arrival == nil)
    }

    @Test func previewLiveRunsEveryTripLate() async throws {
        let direct = try await PreviewTimetable().departures(
            from: PreviewTimetable.city, to: PreviewTimetable.hilltop, routes: nil, after: time(10, 2), limit: 1)
        let service = try #require(direct.first)
        let live = try await PreviewLive(delaySeconds: 180).predictions(feedVersion: 9001, tripIDs: [service.tripID])
        let times = live.times(for: service)
        #expect(times.departure == service.departure.addingTimeInterval(180))
        #expect(times.arrival == service.arrival.addingTimeInterval(180))
    }
}

@Suite struct LiveAlertTests {
    @Test func activePeriods() {
        let always = LiveAlert(id: "a")
        let open = LiveAlert(id: "b", periods: [LiveAlert.Period(start: time(9, 0))])
        let closed = LiveAlert(
            id: "c", periods: [LiveAlert.Period(start: time(6, 0), end: time(8, 0)), LiveAlert.Period(start: time(12, 0), end: time(13, 0))])
        #expect(always.isActive(at: time(10, 0)))
        #expect(open.isActive(at: time(10, 0)))
        #expect(!open.isActive(at: time(8, 0)))
        #expect(!closed.isActive(at: time(10, 0)))
        #expect(closed.isActive(at: time(12, 30)))
    }

    @Test func previewLiveFiltersAlerts() async throws {
        let live = PreviewLive()
        #expect(try await live.alerts(routeIDs: ["HILL"], stopIDs: [], tripIDs: []).alerts == [PreviewLive.sampleAlert])
        #expect(try await live.alerts(routeIDs: ["B1"], stopIDs: [500], tripIDs: []).alerts == [PreviewLive.sampleAlert])
        #expect(try await live.alerts(routeIDs: ["B1"], stopIDs: [301], tripIDs: []).alerts.isEmpty)
        await #expect(throws: LiveError.unavailable("down")) {
            try await PreviewLive(failure: .unavailable("down")).alerts(routeIDs: ["HILL"], stopIDs: [], tripIDs: [])
        }
    }
}
