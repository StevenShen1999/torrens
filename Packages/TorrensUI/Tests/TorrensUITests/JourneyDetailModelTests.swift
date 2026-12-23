import Foundation
import Testing
import TorrensCore

@testable import TorrensUI

@MainActor
@Suite struct JourneyDetailModelTests {
    private let start = adelaide(2027, 1, 5, 10, 15)

    private func clock(_ hour: Int, _ minute: Int) -> String {
        TimeText.clock(adelaide(2027, 1, 5, hour, minute), locale: australia)
    }

    @Test func aThreeLegJourneyFromThePreviewTimetable() async throws {
        // King St to City Station at 10:02: the 10:15 bus, a 150 m walk, and
        // the 10:45 train.
        let found = try await PreviewTimetable().journeys(
            from: PreviewTimetable.kingStreet, to: PreviewTimetable.city, options: JourneyOptions(), after: adelaide(2027, 1, 5, 10, 2), limit: 1)
        let journey = try #require(found.first)
        let model = JourneyDetailModel(journey: journey)

        #expect(model.originName == PreviewTimetable.kingStreet.name)
        #expect(model.destinationName == PreviewTimetable.city.name)
        #expect(model.summary.totalSeconds == 50 * 60)
        #expect(model.summary.changesText == "1 change")
        #expect(model.parts.map(\.id) == ["leg-0", "leg-1", "wait-1", "leg-2"])
        #expect(model.parts.map(\.legIndex) == [0, 1, 1, 2])
        #expect(model.parts.map(\.seconds) == [20 * 60, 150, 450, 20 * 60])

        // After the walk there are seven and a half minutes before the train.
        guard case .wait(let wait) = model.parts[2].kind else {
            Issue.record("Expected a wait after the walk")
            return
        }
        #expect(wait == JourneyWait(stop: JourneyFixtures.stop(PreviewTimetable.hilltop), seconds: 450, isChange: false))
        #expect(wait.title == "Wait at Hilltop Station")
        #expect(wait.detail == "7 min wait")

        // Each ride stands alone; the walk and the wait sit together between them.
        #expect(model.groups.map { $0.map(\.id) } == [["leg-0"], ["leg-1", "wait-1"], ["leg-2"]])
    }

    @Test func legsMatchTheJourney() {
        let journey = JourneyFixtures.busWalkTrain(busAt: start)
        let parts = JourneyDetailModel.parts(for: journey)

        #expect(parts[0].kind == .ride(journey.rides[0]))
        #expect(parts[3].kind == .ride(journey.rides[1]))
        guard case .walk(let walk) = parts[1].kind else {
            Issue.record("Expected a walk")
            return
        }
        #expect(walk.metres == 150)
        #expect(walk.from.name == PreviewTimetable.interchange.name)
        #expect(walk.to.name == PreviewTimetable.hilltop.name)
        #expect(parts.map(\.isRide) == [true, false, false, true])
    }

    @Test func twoRidesInARowAreAChangeWithItsWait() {
        let model = JourneyDetailModel(journey: JourneyFixtures.trainChangeTrain(at: start, wait: 5 * 60 + 40))

        #expect(model.parts.map(\.id) == ["leg-0", "wait-0", "leg-1"])
        guard case .wait(let wait) = model.parts[1].kind else {
            Issue.record("Expected a wait between the rides")
            return
        }
        #expect(wait.isChange)
        #expect(wait.stop.id == PreviewTimetable.midway.id)
        #expect(wait.title == "Change at Midway Station")
        // Rounded down: nobody is promised time they do not have.
        #expect(wait.detail == "5 min wait")
        #expect(wait.spoken == "Change at Midway Station, 5 minutes wait")
        #expect(model.groups.map { $0.map(\.id) } == [["leg-0"], ["wait-0"], ["leg-1"]])
        #expect(model.summary.totalSeconds == 25 * 60 + 40)
    }

    @Test func aChangeIsShownHoweverShort() {
        let model = JourneyDetailModel(journey: JourneyFixtures.trainChangeTrain(at: start, wait: 0))

        #expect(model.parts.map(\.id) == ["leg-0", "wait-0", "leg-1"])
        guard case .wait(let wait) = model.parts[1].kind else {
            Issue.record("Expected a wait between the rides")
            return
        }
        #expect(wait.detail == "under 1 min wait")
    }

    @Test func aWalkTimedToTheNextRideHasNoWait() {
        let walkFirst = JourneyDetailModel(journey: JourneyFixtures.walkThenTrain(trainAt: start))
        #expect(walkFirst.parts.map(\.id) == ["leg-0", "leg-1"])
        #expect(walkFirst.groups.map { $0.map(\.id) } == [["leg-0"], ["leg-1"]])
        #expect(walkFirst.originName == PreviewTimetable.interchange.name)
        #expect(walkFirst.destinationName == PreviewTimetable.city.name)

        // Under a minute to spare is not worth a row; a minute is.
        func parts(spare: TimeInterval) -> [String] {
            var journey = JourneyFixtures.walkThenTrain(trainAt: start)
            guard case .walk(var walk) = journey.legs[0] else { return [] }
            walk.start -= spare
            walk.end -= spare
            journey.legs[0] = .walk(walk)
            return JourneyDetailModel.parts(for: journey).map(\.id)
        }
        #expect(parts(spare: 59) == ["leg-0", "leg-1"])
        #expect(parts(spare: 60) == ["leg-0", "wait-0", "leg-1"])
    }

    @Test func aDirectServiceIsOneRide() {
        let journey = JourneyFixtures.direct(at: start)
        let model = JourneyDetailModel(journey: journey)

        #expect(model.parts == [JourneyPart(kind: .ride(journey.rides[0]), legIndex: 0)])
        #expect(model.groups.count == 1)
        #expect(model.originName == PreviewTimetable.city.name)
        #expect(model.destinationName == PreviewTimetable.hilltop.name)
        #expect(model.summary.changesText == "Direct")
        #expect(model.summary.totalSeconds == 20 * 60)
    }

    @Test func aJourneyThatEndsWithAWalkEndsWhereTheWalkDoes() {
        let ride = departure(at: start, route: PreviewTimetable.busRoute, from: PreviewTimetable.kingStreet, to: PreviewTimetable.interchange)
        let walk = Walk(
            from: ride.alightStop, to: JourneyFixtures.stop(PreviewTimetable.hilltop), metres: 150, start: ride.arrival,
            end: ride.arrival.addingTimeInterval(150))
        let model = JourneyDetailModel(journey: Journey(legs: [.ride(ride), .walk(walk)]))

        #expect(model.parts.map(\.id) == ["leg-0", "leg-1"])
        #expect(model.destinationName == PreviewTimetable.hilltop.name)
        #expect(model.summary.totalSeconds == 20 * 60 + 150)
        #expect(model.groups.map { $0.map(\.id) } == [["leg-0"], ["leg-1"]])
    }

    @Test func rowsAsVoiceOverSaysThem() {
        let parts = JourneyDetailModel.parts(for: JourneyFixtures.busWalkTrain(busAt: start))

        #expect(
            parts[0].spoken(locale: australia)
                == "Bus B1 to Zone A Hilltop Interchange, board at Stop 1 King St - North side, \(clock(10, 15)), 10 King St, City, "
                + "get off at Zone A Hilltop Interchange, \(clock(10, 35)), Hilltop Shopping Centre, Hilltop, 20 minutes")
        // Two and a half minutes on foot is said as three.
        #expect(parts[1].spoken(locale: australia) == "Walk 150 metres, 3 minutes, from Zone A Hilltop Interchange to Hilltop Station")
        #expect(parts[2].spoken(locale: australia) == "Wait at Hilltop Station, 7 minutes wait")
    }

    @Test func theHeaderCountsDownUntilItIsTooLateToSetOff() {
        let model = JourneyDetailModel(journey: JourneyFixtures.busWalkTrain(busAt: start))

        #expect(model.showsCountdown(at: adelaide(2027, 1, 5, 10, 2)))
        #expect(model.showsCountdown(at: start))
        #expect(!model.showsCountdown(at: start.addingTimeInterval(1)))

        #expect(
            model.spokenHeader(now: adelaide(2027, 1, 5, 10, 2), locale: australia)
                == "Stop 1 King St - North side to City Station, leaves in 13 minutes, \(clock(10, 15)), arrives \(clock(11, 5)), "
                + "takes 50 minutes, 1 change, Bus B1, then walk 150 metres, then Train HILL")
        #expect(model.spokenHeader(now: adelaide(2027, 1, 5, 10, 20), locale: australia).contains("left \(clock(10, 15)), arrives"))
    }
}
