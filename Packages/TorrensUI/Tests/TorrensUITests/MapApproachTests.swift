import Foundation
import Testing
import TorrensCore

@testable import TorrensUI

/// The grey line from a vehicle to the stop where the user boards it.
@MainActor
@Suite struct MapApproachTests {
    // 10:02 on Tuesday 5 January 2027. The ride leaves at 10:15.
    private let clock = TestClock(adelaide(2027, 1, 5, 10, 2))
    private let gate = PollGate()

    /// A route that runs due south, a stop every 0.01 degrees of latitude,
    /// about 1.1 km. The stop at sequence 0 is the northernmost.
    nonisolated private static func stop(_ sequence: Double, metresEast: Double = 0) -> Coordinate {
        Coordinate(latitude: -34.90 - 0.01 * sequence, longitude: 138.60 + metresEast / 91_300)
    }

    private static let straight: @Sendable (Int, Int) -> [Coordinate] = { from, to in
        (from...to).map { stop(Double($0)) }
    }

    /// The user boards at sequence 2 and gets off at sequence 4.
    private var ride: Departure {
        var ride = departure(at: adelaide(2027, 1, 5, 10, 15))
        ride.boardSequence = 2
        ride.alightSequence = 4
        return ride
    }

    /// The trip's five stops, ids 9000 to 9004, each 8 metres east of the road.
    private var calls: [StopCall] {
        (0...4).map { index in
            let time = adelaide(2027, 1, 5, 10, 11).addingTimeInterval(TimeInterval(index * 120))
            return StopCall(sequence: index, stop: StopRef(id: 9000 + index, name: "Stop \(index)"), arrival: time, departure: time)
        }
    }

    private func model(
        _ ride: Departure, vehicleAt position: Coordinate?, path: @escaping @Sendable (Int, Int) -> [Coordinate] = straight, placed: Set<Int> = []
    ) -> JourneyMapModel {
        let vehicles = position.map { [LiveVehicle(tripID: ride.tripID, coordinate: $0, bearing: 180, at: clock.now.addingTimeInterval(-20), label: "1234")] }
        var timetable = FakeTimetable(pathBetween: path)
        if !placed.isEmpty {
            timetable.callList = calls
            timetable.stopPositions = Dictionary(uniqueKeysWithValues: placed.map { (9000 + $0, Self.stop(Double($0), metresEast: 8)) })
        }
        return JourneyMapModel(
            journey: Journey(direct: ride), timetable: timetable, live: FakeLive(vehicleList: vehicles ?? []), now: clock.read,
            location: FakeLocationAuthority(), pause: gate.pause)
    }

    /// Loads the map and takes one answer about vehicles.
    private func shown(_ model: JourneyMapModel) async {
        await model.load()
        let poll = Task { await model.pollVehicles() }
        _ = await settled { await gate.waits.count == 1 }
        await gate.stop()
        await poll.value
    }

    @Test func aVehicleBeforeTheStopGetsALineToIt() async {
        // Half way between the first two stops, two and a half stops away.
        let model = model(ride, vehicleAt: Self.stop(0.5))
        await shown(model)

        #expect(model.lines.map(\.points) == [[Self.stop(2), Self.stop(3), Self.stop(4)]])
        #expect(model.approaches.map(\.kind) == [.approach])
        #expect(model.approaches.map(\.id) == [0])
        let way = model.approaches[0].points
        #expect(way.count == 3)
        #expect(MapGeometry.metres(from: way[0], to: Self.stop(0.5)) < 1)
        #expect(Array(way.dropFirst()) == [Self.stop(1), Self.stop(2)])
        #expect(model.vehicles.map(\.isApproaching) == [true])
    }

    @Test func theLineStartsOnTheRouteNotAtAPositionBesideIt() async {
        // 60 metres east of the route: the next street, or an inexact fix.
        let model = model(ride, vehicleAt: Self.stop(0.5, metresEast: 60))
        await shown(model)

        let start = model.approaches[0].points[0]
        #expect(MapGeometry.metres(from: start, to: Self.stop(0.5)) < 1)
    }

    @Test func aVehiclePastTheStopGetsNoLine() async {
        let model = model(ride, vehicleAt: Self.stop(3.2))
        await shown(model)

        #expect(model.approaches.isEmpty)
        #expect(model.vehicles.map(\.isApproaching) == [false])
    }

    @Test func aVehicleAtTheStopGetsNoLine() async {
        // About 20 metres short of it.
        let model = model(ride, vehicleAt: Self.stop(1.982))
        await shown(model)
        #expect(model.approaches.isEmpty)
    }

    @Test func aVehicleAwayFromTheRouteGetsNoLine() async {
        let model = model(ride, vehicleAt: Self.stop(0.5, metresEast: 400))
        await shown(model)

        #expect(model.approaches.isEmpty)
        #expect(model.vehicles.count == 1)
    }

    @Test func aRideFromTheFirstStopHasNoApproach() async {
        var ride = ride
        ride.boardSequence = 0
        let model = model(ride, vehicleAt: Self.stop(0))
        await shown(model)
        #expect(model.approaches.isEmpty)
    }

    @Test func noVehicleNoLine() async {
        let model = model(ride, vehicleAt: nil)
        await shown(model)
        #expect(model.approaches.isEmpty)
    }

    @Test func aPositionTooOldToShowGetsNoLine() async {
        let model = model(ride, vehicleAt: Self.stop(0.5))
        clock.advance(by: JourneyMapModel.stalePositionAge + 60)
        await shown(model)

        #expect(model.vehicles.isEmpty)
        #expect(model.approaches.isEmpty)
    }

    // MARK: The stops along the way in

    @Test func theStopsBetweenTheVehicleAndTheUsersStopAreDrawn() async {
        // The vehicle is between the stops at sequence 0 and 1; the user
        // boards at 2. It has yet to pass the stop at 1.
        let model = model(ride, vehicleAt: Self.stop(0.5), placed: [0, 1, 2, 3, 4])
        await shown(model)

        #expect(model.approachStops.map(\.name) == ["Stop 1"])
        #expect(model.approachStops.map(\.id) == ["approach.0.1"])
        // On the line, not at the kerb.
        #expect(MapGeometry.metres(from: model.approachStops[0].coordinate, to: Self.stop(1)) < 0.5)
        // The ride's own stops are a different list.
        #expect(model.passingStops.map(\.name) == ["Stop 3"])
    }

    @Test func aVehicleAtTheFirstStopHasTheRestAhead() async {
        // On the road north of the first stop, as on its way out of a depot.
        let ride = ride
        let model = model(ride, vehicleAt: Self.stop(0, metresEast: 20), placed: [0, 1, 2, 3, 4])
        await shown(model)
        #expect(model.approachStops.map(\.name) == ["Stop 1"])
    }

    @Test func aVehiclePastTheStopHasNoStopsAlongTheWayIn() async {
        let model = model(ride, vehicleAt: Self.stop(3.2), placed: [0, 1, 2, 3, 4])
        await shown(model)

        #expect(model.approachStops.isEmpty)
        #expect(model.passingStops.map(\.name) == ["Stop 3"])
    }

    @Test func aStopOnTheWayInWithoutAPositionIsLeftOut() async {
        let model = model(ride, vehicleAt: Self.stop(0.5), placed: [0, 2, 3, 4])
        await shown(model)

        #expect(model.approaches.count == 1)
        #expect(model.approachStops.isEmpty)
    }

    // MARK: A route that comes back along the same road

    /// The trip runs south to the stop at sequence 2, turns, and comes back
    /// north along the same road: the user's ride passes where the vehicle
    /// was on its way in.
    private static let outAndBack: @Sendable (Int, Int) -> [Coordinate] = { from, to in
        (from...to).map { stop(Double($0 <= 2 ? $0 : 4 - $0)) }
    }

    @Test func onARoadUsedBothWaysAVehicleIsStillComingBeforeTheRideLeaves() async {
        // 10:02, the ride leaves at 10:15.
        let model = model(ride, vehicleAt: Self.stop(0.5), path: Self.outAndBack)
        await shown(model)

        #expect(model.approaches.count == 1)
        #expect(Array(model.approaches[0].points.dropFirst()) == [Self.stop(1), Self.stop(2)])
    }

    @Test func onARoadUsedBothWaysAVehicleIsTakenToHaveLeftOnceTheRideHas() async {
        // 10:20, five minutes after the ride's time, with a fresh position.
        clock.now = adelaide(2027, 1, 5, 10, 20)
        let model = model(ride, vehicleAt: Self.stop(0.5), path: Self.outAndBack)
        await shown(model)

        #expect(model.vehicles.count == 1)
        #expect(model.approaches.isEmpty)
    }

    @Test func offTheSharedRoadALateVehicleStillGetsItsLine() async {
        // Past the ride's time, but on a straight route the vehicle can
        // only be on its way in.
        clock.now = adelaide(2027, 1, 5, 10, 20)
        let model = model(ride, vehicleAt: Self.stop(0.5))
        await shown(model)
        #expect(model.approaches.count == 1)
    }

    // MARK: What VoiceOver says

    @Test func anApproachingVehicleSaysSo() {
        var vehicle = MapVehicle(id: "1234", coordinate: Self.stop(0), bearing: 135, route: PreviewTimetable.busRoute, headsign: "Hilltop")
        #expect(vehicle.spokenValue == "Heading south-east")
        vehicle.isApproaching = true
        #expect(vehicle.spokenValue == "On its way to your stop, heading south-east")
        vehicle.bearing = nil
        #expect(vehicle.spokenValue == "On its way to your stop")
        vehicle.isApproaching = false
        #expect(vehicle.spokenValue == "")
    }

    // MARK: Geometry

    @Test func aPointIsProjectedOntoTheNearestPartOfALine() throws {
        let line = [Self.stop(0), Self.stop(1), Self.stop(2)]
        let onto = try #require(MapGeometry.project(Self.stop(1.25, metresEast: 80), onto: line))
        #expect(onto.segment == 1)
        #expect(abs(onto.metres - 80) < 1)
        #expect(MapGeometry.metres(from: onto.point, to: Self.stop(1.25)) < 1)
        #expect(MapGeometry.rest(of: line, from: onto) == [onto.point, Self.stop(2)])
    }

    @Test func aPointBeyondTheEndIsProjectedOntoTheEnd() throws {
        let line = [Self.stop(0), Self.stop(1)]
        let onto = try #require(MapGeometry.project(Self.stop(1.5), onto: line))
        #expect(onto.point == Self.stop(1))
        #expect(abs(onto.metres - 556.6) < 2)
        #expect(MapGeometry.project(Self.stop(0), onto: []) == nil)
    }

    @Test func aProjectionSaysHowFarAlongTheLineItIs() throws {
        let line = [Self.stop(0), Self.stop(1), Self.stop(2)]
        // 0.01 degrees of latitude is about 1,113 metres.
        #expect(abs(try #require(MapGeometry.project(Self.stop(1.25, metresEast: 80), onto: line)).along - 1391.5) < 2)
        #expect(try #require(MapGeometry.project(Self.stop(-1), onto: line)).along == 0)
        #expect(abs(try #require(MapGeometry.project(Self.stop(5), onto: line)).along - 2226.4) < 2)
    }

    @Test func stopNamesShowOnlyWhenZoomedIn() {
        #expect(JourneyMapModel.showsStopNames(latitudeSpan: 0.005))
        #expect(JourneyMapModel.showsStopNames(latitudeSpan: 0.02))
        #expect(!JourneyMapModel.showsStopNames(latitudeSpan: 0.021))
        #expect(!JourneyMapModel.showsStopNames(latitudeSpan: 0.06))
        // A map that has not been laid out yet reports no span.
        #expect(!JourneyMapModel.showsStopNames(latitudeSpan: 0))
    }

    @Test func aLineIsAsLongAsItsParts() {
        // 0.01 degrees of latitude is about 1,113 metres.
        #expect(abs(MapGeometry.length(of: [Self.stop(0), Self.stop(1), Self.stop(2)]) - 2226.4) < 2)
        #expect(MapGeometry.length(of: [Self.stop(0)]) == 0)
    }
}
