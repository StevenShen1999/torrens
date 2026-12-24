import Foundation
import Testing
import TorrensCore

@testable import TorrensUI

/// The stops a ride passes between its two ends, drawn as small dots.
@MainActor
@Suite struct MapPassingStopTests {
    private let clock = TestClock(adelaide(2027, 1, 5, 10, 2))
    private let start = adelaide(2027, 1, 5, 10, 15)

    /// A route that runs due south, a stop every 0.01 degrees of latitude.
    /// The line is the road; `metresEast` puts a stop beside it.
    nonisolated private static func point(_ sequence: Double, metresEast: Double = 0) -> Coordinate {
        Coordinate(latitude: -34.90 - 0.01 * sequence, longitude: 138.60 + metresEast / 91_300)
    }

    /// Six stops, with ids 9000 to 9005, each 8 metres east of the road.
    private var calls: [StopCall] {
        (0...5).map { index in
            let time = start.addingTimeInterval(TimeInterval(index * 120))
            return StopCall(sequence: index, stop: StopRef(id: 9000 + index, name: "Stop \(index)"), arrival: time, departure: time)
        }
    }

    private var positions: [Int: Coordinate] {
        Dictionary(uniqueKeysWithValues: (0...5).map { (9000 + $0, Self.point(Double($0), metresEast: 8)) })
    }

    /// The user boards at sequence 1 and gets off at sequence 4.
    private var ride: Departure {
        var ride = departure(at: start, from: Place(id: 9001, name: "Stop 1"), to: Place(id: 9004, name: "Stop 4"))
        ride.boardSequence = 1
        ride.alightSequence = 4
        return ride
    }

    private func model(_ journey: Journey, positions: [Int: Coordinate]? = nil, calls: [StopCall]? = nil) -> JourneyMapModel {
        let timetable = FakeTimetable(
            callList: calls ?? self.calls, stopPositions: positions ?? self.positions, pathBetween: { from, to in (from...to).map { Self.point(Double($0)) } })
        return JourneyMapModel(journey: journey, timetable: timetable, live: nil, now: clock.read, location: FakeLocationAuthority())
    }

    @Test func theStopsBetweenBoardingAndGettingOffAreDrawnInOrder() async {
        let model = model(Journey(direct: ride))
        await model.load()

        #expect(model.passingStops.map(\.name) == ["Stop 2", "Stop 3"])
        #expect(model.passingStops.map(\.id) == ["0.2", "0.3"])
        // The two ends are the journey's own stops, drawn larger and named.
        #expect(model.stops.map(\.id) == [9001, 9004])
    }

    @Test func aStopBesideTheRoadIsDrawnOnTheLine() async {
        let model = model(Journey(direct: ride))
        await model.load()

        // Eight metres east of the road in the timetable; on it on the map.
        for (stop, sequence) in zip(model.passingStops, [2.0, 3.0]) {
            #expect(MapGeometry.metres(from: stop.coordinate, to: Self.point(sequence)) < 0.5)
        }
    }

    @Test func aStopFarFromTheLineKeepsItsOwnPosition() async {
        var positions = positions
        positions[9002] = Self.point(2, metresEast: 200)
        let model = model(Journey(direct: ride), positions: positions)
        await model.load()

        #expect(model.passingStops[0].coordinate == Self.point(2, metresEast: 200))
    }

    @Test func aStopWithoutAPositionIsLeftOut() async {
        var positions = positions
        positions[9003] = nil
        let model = model(Journey(direct: ride), positions: positions)
        await model.load()

        #expect(model.passingStops.map(\.name) == ["Stop 2"])
    }

    @Test func aRideBetweenNeighbouringStopsPassesNone() async {
        var ride = ride
        ride.alightSequence = 2
        let model = model(Journey(direct: ride))
        await model.load()
        #expect(model.passingStops.isEmpty)
    }

    @Test func aServiceThatCallsAtAStopTwiceShowsBothCalls() async {
        // A loop: the stop at sequence 3 is the one at sequence 2 again.
        var calls = calls
        calls[3].stop = calls[2].stop
        let model = model(Journey(direct: ride), calls: calls)
        await model.load()

        #expect(model.passingStops.map(\.id) == ["0.2", "0.3"])
        #expect(Set(model.passingStops.map(\.id)).count == 2)
    }

    @Test func eachRideOfAJourneyHasItsOwnPassingStops() async {
        var second = ride
        second.tripID += 1
        second.boardSequence = 2
        second.alightSequence = 5
        let model = model(Journey(legs: [.ride(ride), .ride(second)]))
        await model.load()

        #expect(model.passingStops.map(\.id) == ["0.2", "0.3", "1.3", "1.4"])
    }

    @Test func aWalkPassesNoStops() async throws {
        let journey = JourneyFixtures.walkThenTrain(trainAt: start)
        let model = JourneyMapModel(journey: journey, timetable: PreviewTimetable(), live: nil, now: clock.read, location: FakeLocationAuthority())
        await model.load()
        #expect(model.passingStops.allSatisfy { $0.id.hasPrefix("1.") })
    }
}
