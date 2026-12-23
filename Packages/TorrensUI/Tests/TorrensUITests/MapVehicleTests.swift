import CoreLocation
import Foundation
import Testing
import TorrensCore

@testable import TorrensUI

/// Asking for the vehicles that run the journey's rides.
@MainActor
@Suite struct MapVehicleTests {
    // 10:02 on Tuesday 5 January 2027. The journey's bus leaves at 10:15.
    private let clock = TestClock(adelaide(2027, 1, 5, 10, 2))
    private let gate = PollGate()
    private let somewhere = Coordinate(latitude: -34.95, longitude: 138.61)

    private func journey() async throws -> Journey {
        try await previewJourney(from: PreviewTimetable.kingStreet, to: PreviewTimetable.city, after: clock.now)
    }

    private func model(_ journey: Journey, live: (any LiveQuerying)?, timetable: any TimetableQuerying = PreviewTimetable()) -> JourneyMapModel {
        JourneyMapModel(journey: journey, timetable: timetable, live: live, now: clock.read, location: FakeLocationAuthority(), pause: gate.pause)
    }

    private func vehicle(on ride: Departure, label: String = "1234", bearing: Double? = 90, secondsAgo: TimeInterval? = 20) -> LiveVehicle {
        LiveVehicle(
            tripID: ride.tripID, coordinate: somewhere, bearing: bearing, speed: 8, at: secondsAgo.map { clock.now.addingTimeInterval(-$0) }, label: label)
    }

    @Test func asksAtTheStartAndThenEveryFifteenSeconds() async throws {
        let journey = try await journey()
        let live = FakeLive(vehicleList: [vehicle(on: journey.rides[0])])
        let model = model(journey, live: live)

        let poll = Task { await model.pollVehicles() }
        #expect(await settled { await gate.waits.count == 1 })

        // One request so far, for the journey's two trips and no routes, and
        // the poll is waiting 15 seconds.
        let expected = AlertScope(routeIDs: [], tripIDs: journey.rides.map(\.tripID))
        #expect(await live.log.vehicleRequests == [expected])
        #expect(await gate.waits == [.seconds(15)])
        #expect(model.vehicles.count == 1)

        await gate.tick()
        #expect(await settled { await gate.waits.count == 2 })
        #expect(await live.log.vehicleRequests == [expected, expected])

        await gate.tick()
        #expect(await settled { await gate.waits.count == 3 })
        #expect(await live.log.vehicleRequests.count == 3)
        #expect(await gate.waits == [.seconds(15), .seconds(15), .seconds(15)])

        await gate.stop()
        await poll.value
    }

    @Test func drawsEachVehicleWithItsRideAndBearing() async throws {
        let journey = try await journey()
        let bus = journey.rides[0]
        let train = journey.rides[1]
        let live = FakeLive(vehicleList: [vehicle(on: bus, label: "1234", bearing: 135), vehicle(on: train, label: "4012", bearing: nil)])
        let model = model(journey, live: live)

        let poll = Task { await model.pollVehicles() }
        #expect(await settled { await gate.waits.count == 1 })

        #expect(
            model.vehicles == [
                MapVehicle(id: "1234", coordinate: somewhere, bearing: 135, route: PreviewTimetable.busRoute, headsign: bus.headsign),
                MapVehicle(id: "4012", coordinate: somewhere, bearing: nil, route: PreviewTimetable.trainRoute, headsign: train.headsign),
            ])
        #expect(model.notes.isEmpty)

        await gate.stop()
        await poll.value
    }

    @Test func sendsTheTimetablesFeedVersion() async throws {
        let journey = try await journey()
        let live = ScriptedLive([.vehicles([])])
        let model = model(journey, live: live)

        let poll = Task { await model.pollVehicles() }
        #expect(await settled { await gate.waits.count == 1 })
        await gate.stop()
        await poll.value

        #expect(await live.feedVersions == [9001])
    }

    @Test func stopsWhenItsTaskIsCancelled() async throws {
        let journey = try await journey()
        let live = FakeLive()
        let model = model(journey, live: live)

        let poll = Task { await model.pollVehicles() }
        #expect(await settled { await gate.waits.count == 1 })

        // The screen goes away: SwiftUI cancels the task.
        poll.cancel()
        await gate.tick()
        await poll.value

        #expect(await live.log.vehicleRequests.count == 1)
        #expect(await gate.waits.count == 1)
    }

    @Test func stopsWhenTheWaitIsCancelled() async throws {
        let journey = try await journey()
        let live = FakeLive()
        let model = model(journey, live: live)

        let poll = Task { await model.pollVehicles() }
        #expect(await settled { await gate.waits.count == 1 })
        // A cancelled sleep throws.
        await gate.stop()
        await poll.value

        #expect(await live.log.vehicleRequests.count == 1)
    }

    @Test func startsAgainWhenTheScreenComesBack() async throws {
        let journey = try await journey()
        let live = FakeLive()
        let model = model(journey, live: live)

        let first = Task { await model.pollVehicles() }
        #expect(await settled { await gate.waits.count == 1 })
        first.cancel()
        await gate.tick()
        await first.value

        let second = Task { await model.pollVehicles() }
        #expect(await settled { await gate.waits.count == 2 })
        #expect(await live.log.vehicleRequests.count == 2)
        second.cancel()
        await gate.tick()
        await second.value
    }

    @Test func leavesOutVehiclesWithAStalePosition() async throws {
        let journey = try await journey()
        let ride = journey.rides[0]
        let live = FakeLive(vehicleList: [
            vehicle(on: ride, label: "fresh", secondsAgo: 299),
            vehicle(on: ride, label: "stale", secondsAgo: 301),
            vehicle(on: ride, label: "undated", secondsAgo: nil),
        ])
        let model = model(journey, live: live)

        let poll = Task { await model.pollVehicles() }
        #expect(await settled { await gate.waits.count == 1 })

        #expect(model.vehicles.map(\.id) == ["fresh", "undated"])

        // Time passes with no newer report: the position goes stale.
        clock.advance(by: 10)
        await gate.tick()
        #expect(await settled { await gate.waits.count == 2 })
        #expect(model.vehicles.map(\.id) == ["undated"])

        await gate.stop()
        await poll.value
    }

    @Test func leavesOutVehiclesOnOtherTripsAndRepeats() async throws {
        let journey = try await journey()
        let ride = journey.rides[0]
        let live = FakeLive(vehicleList: [
            LiveVehicle(tripID: 1, coordinate: somewhere, at: clock.now, label: "other trip"),
            LiveVehicle(tripID: nil, coordinate: somewhere, at: clock.now, label: "no trip"),
            vehicle(on: ride, label: "ours"),
            vehicle(on: ride, label: "ours"),
        ])
        let model = model(journey, live: live)

        let poll = Task { await model.pollVehicles() }
        #expect(await settled { await gate.waits.count == 1 })
        await gate.stop()
        await poll.value

        #expect(model.vehicles.map(\.id) == ["ours"])
    }

    @Test func aFailureKeepsTheMapAndSaysLivePositionsAreUnavailable() async throws {
        let journey = try await journey()
        let live = FakeLive(failure: .unavailable("offline"))
        let model = model(journey, live: live)
        await model.load()
        let lines = model.lines
        let stops = model.stops

        let poll = Task { await model.pollVehicles() }
        #expect(await settled { await gate.waits.count == 1 })

        #expect(model.notes == [.liveUnavailable])
        #expect(model.vehicles.isEmpty)
        #expect(model.lines == lines)
        #expect(model.stops == stops)
        #expect(lines.count == 3)

        // It keeps asking.
        await gate.tick()
        #expect(await settled { await gate.waits.count == 2 })
        #expect(await live.log.vehicleRequests.count == 2)

        await gate.stop()
        await poll.value
    }

    @Test func aFailureKeepsTheLastPositionsUntilTheyAreStaleAndClearsOnceItWorksAgain() async throws {
        let journey = try await journey()
        let ride = journey.rides[0]
        let live = ScriptedLive([
            .vehicles([vehicle(on: ride, label: "1234", secondsAgo: 0)]),
            .failure(.unavailable("offline")),
            .failure(.unavailable("offline")),
            .vehicles([]),
        ])
        let model = model(journey, live: live)

        let poll = Task { await model.pollVehicles() }
        #expect(await settled { await gate.waits.count == 1 })
        #expect(model.vehicles.map(\.id) == ["1234"])
        #expect(model.notes.isEmpty)

        clock.advance(by: 15)
        await gate.tick()
        #expect(await settled { await gate.waits.count == 2 })
        #expect(model.notes == [.liveUnavailable])
        #expect(model.vehicles.map(\.id) == ["1234"])

        clock.advance(by: 300)
        await gate.tick()
        #expect(await settled { await gate.waits.count == 3 })
        #expect(model.notes == [.liveUnavailable])
        #expect(model.vehicles.isEmpty)

        await gate.tick()
        #expect(await settled { await gate.waits.count == 4 })
        #expect(model.notes.isEmpty)

        await gate.stop()
        await poll.value
    }

    @Test func anOutdatedTimetableStopsTheAskingAndSaysSo() async throws {
        let journey = try await journey()
        let live = FakeLive(vehicleList: [vehicle(on: journey.rides[0])], failure: .outdatedTimetable(current: 9002))
        let model = model(journey, live: live)
        await model.load()

        // Ends by itself: nothing has to release the wait.
        await model.pollVehicles()

        #expect(model.notes == [.timetableOutdated])
        #expect(model.vehicles.isEmpty)
        #expect(model.lines.count == 3)
        #expect(await live.log.vehicleRequests.count == 1)
        #expect(await gate.waits.isEmpty)

        // Not even when the screen comes back.
        await model.pollVehicles()
        #expect(await live.log.vehicleRequests.count == 1)
    }

    @Test func neverAsksWithoutABackend() async throws {
        let model = model(try await journey(), live: nil)
        await model.load()

        await model.pollVehicles()

        #expect(model.vehicles.isEmpty)
        #expect(model.notes.isEmpty)
        #expect(await gate.waits.isEmpty)
        #expect(model.lines.count == 3)
    }

    @Test func aTimetableThatCannotSayItsVersionCountsAsAFailure() async throws {
        let journey = try await journey()
        let live = FakeLive()
        let model = model(journey, live: live, timetable: PreviewTimetable(failure: .corruptBundle("broken")))

        let poll = Task { await model.pollVehicles() }
        #expect(await settled { await gate.waits.count == 1 })
        await gate.stop()
        await poll.value

        #expect(await live.log.vehicleRequests.isEmpty)
        #expect(model.notes.contains(.liveUnavailable))
    }

    @Test func doesNotAskForARideOnAnotherDay() async throws {
        // Trip ids repeat every service day: today's vehicle on the same trip
        // id is not tomorrow's ride.
        let tomorrow = Journey(direct: departure(at: adelaide(2027, 1, 6, 10, 15)))
        let live = FakeLive(vehicleList: [vehicle(on: tomorrow.rides[0])])
        let model = model(tomorrow, live: live)

        let poll = Task { await model.pollVehicles() }
        #expect(await settled { await gate.waits.count == 1 })
        #expect(await live.log.vehicleRequests.isEmpty)
        #expect(model.vehicles.isEmpty)
        #expect(model.notes.isEmpty)

        // The day comes: the ride is 5 hours away, and its vehicle is asked for.
        clock.now = adelaide(2027, 1, 6, 5, 15)
        await gate.tick()
        #expect(await settled { await gate.waits.count == 2 })
        #expect(await live.log.vehicleRequests.count == 1)

        await gate.stop()
        await poll.value
    }
}

/// The user's position on the map: asking for access, and what each answer
/// means.
@MainActor
@Suite struct MapLocationTests {
    @Test func asksOnceWhenTheUserHasNeverBeenAsked() {
        let authority = FakeLocationAuthority(.notAsked)
        let location = UserLocation(authority: authority)
        #expect(!location.isShown)
        #expect(authority.requests == 0)

        location.start()

        #expect(authority.requests == 1)
        #expect(location.access == .notAsked)
        #expect(!location.isShown)

        // Opening again, or the view appearing again, does not ask again.
        location.start()
        #expect(authority.requests == 1)
    }

    @Test func showsThePositionOnceTheUserAllows() {
        let authority = FakeLocationAuthority(.notAsked)
        let location = UserLocation(authority: authority)
        location.start()

        authority.answer(.allowed)

        #expect(location.access == .allowed)
        #expect(location.isShown)
        #expect(authority.requests == 1)
    }

    @Test func aRefusalMeansNoDotAndNoMoreAsking() {
        let authority = FakeLocationAuthority(.notAsked)
        let location = UserLocation(authority: authority)
        location.start()

        authority.answer(.denied)
        location.start()

        #expect(location.access == .denied)
        #expect(!location.isShown)
        #expect(authority.requests == 1)
    }

    @Test func neverAsksWhenAccessIsAlreadyDecided() {
        let allowed = FakeLocationAuthority(.allowed)
        let shown = UserLocation(authority: allowed)
        shown.start()
        #expect(shown.isShown)
        #expect(allowed.requests == 0)

        let denied = FakeLocationAuthority(.denied)
        let hidden = UserLocation(authority: denied)
        hidden.start()
        #expect(!hidden.isShown)
        #expect(denied.requests == 0)
    }

    @Test func followsAChangeMadeInSettings() {
        let authority = FakeLocationAuthority(.allowed)
        let location = UserLocation(authority: authority)
        location.start()

        authority.answer(.denied)
        #expect(!location.isShown)

        authority.answer(.allowed)
        #expect(location.isShown)
        #expect(authority.requests == 0)
    }

    @Test func theMapModelHoldsTheLocationAndDoesNotAskUntilTheMapOpens() async throws {
        let authority = FakeLocationAuthority(.notAsked)
        let journey = Journey(direct: departure(at: adelaide(2027, 1, 5, 10, 15)))
        let model = JourneyMapModel(journey: journey, timetable: PreviewTimetable(), live: nil, now: { adelaide(2027, 1, 5, 10, 2) }, location: authority)
        await model.load()
        #expect(authority.requests == 0)

        model.userLocation.start()
        authority.answer(.allowed)

        #expect(authority.requests == 1)
        #expect(model.userLocation.isShown)
    }

    @Test func systemStatusesMapToAccess() {
        #expect(LocationAccess(.notDetermined) == .notAsked)
        #expect(LocationAccess(.authorizedWhenInUse) == .allowed)
        #expect(LocationAccess(.authorizedAlways) == .allowed)
        #expect(LocationAccess(.denied) == .denied)
        #expect(LocationAccess(.restricted) == .denied)
    }
}
