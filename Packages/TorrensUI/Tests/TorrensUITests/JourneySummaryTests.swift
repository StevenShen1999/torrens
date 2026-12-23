import Foundation
import Testing
import TorrensCore

@testable import TorrensUI

/// What a board row and the journey header say about a journey.
@Suite struct JourneySummaryTests {
    // 10:02 on Tuesday 5 January 2027.
    private let now = adelaide(2027, 1, 5, 10, 2)

    private func clock(_ hour: Int, _ minute: Int) -> String {
        TimeText.clock(adelaide(2027, 1, 5, hour, minute), locale: australia)
    }

    @Test func aDirectService() {
        let summary = JourneySummary(JourneyFixtures.direct(at: adelaide(2027, 1, 5, 10, 15)))

        #expect(summary.steps == [.ride(PreviewTimetable.trainRoute)])
        #expect(summary.isDirect)
        #expect(summary.changesText == "Direct")
        #expect(summary.totalSeconds == 20 * 60)
        #expect(TimeText.duration(summary.totalSeconds, rounding: .up) == "20 min")
        #expect(summary.firstWalkText == nil)
        #expect(summary.boardingText == "Board at 1 North Tce, City")
        #expect(
            summary.spoken(now: now, locale: australia)
                == "Train HILL to Hilltop Station, leaves in 13 minutes, \(clock(10, 15)), arrives \(clock(10, 35)), Direct, takes 20 minutes, Board at 1 North Tce, City"
        )
    }

    @Test func aJourneyWithAWalkBetweenTwoRides() {
        let summary = JourneySummary(JourneyFixtures.busWalkTrain(busAt: adelaide(2027, 1, 5, 10, 15)))

        #expect(summary.steps == [.ride(PreviewTimetable.busRoute), .walk(metres: 150), .ride(PreviewTimetable.trainRoute)])
        #expect(!summary.isDirect)
        #expect(summary.changesText == "1 change")
        #expect(TimeText.duration(summary.totalSeconds, rounding: .up) == "50 min")
        #expect(summary.firstWalkText == nil)
        // Where the first ride boards, not the second.
        #expect(summary.boardingText == "Board at 10 King St, City")
        #expect(
            summary.spoken(now: now, locale: australia)
                == "Bus B1, then walk 150 metres, then Train HILL, leaves in 13 minutes, \(clock(10, 15)), arrives \(clock(11, 5)), 1 change, takes 50 minutes, Board at 10 King St, City"
        )
    }

    @Test func aChangeAtTheSameStop() {
        let journey = JourneyFixtures.trainChangeTrain(at: adelaide(2027, 1, 5, 10, 15))
        let summary = JourneySummary(journey)

        #expect(summary.steps == [.ride(PreviewTimetable.trainRoute), .change, .ride(journey.rides[1].route)])
        #expect(TimeText.duration(summary.totalSeconds, rounding: .up) == "25 min")
        #expect(summary.spoken(now: now, locale: australia).hasPrefix("Train HILL, then change, then Train HX, leaves in 13 minutes"))
    }

    @Test func aJourneyThatStartsWithAWalkSaysSo() {
        let summary = JourneySummary(JourneyFixtures.walkThenTrain(trainAt: adelaide(2027, 1, 5, 10, 30)))

        #expect(summary.steps == [.walk(metres: 150), .ride(PreviewTimetable.trainRoute)])
        // One vehicle, so no change, but you set off when the walk starts.
        #expect(summary.changesText == "Direct")
        #expect(summary.journey.departure == adelaide(2027, 1, 5, 10, 27, 30))
        #expect(TimeText.duration(summary.totalSeconds, rounding: .up) == "23 min")
        #expect(summary.firstWalkText == "Walk 150 m to Hilltop Station")
        // Hilltop Station has no address or stop number to add.
        #expect(summary.boardingText == nil)
        #expect(
            summary.spoken(now: now, locale: australia)
                == "walk 150 metres to Hilltop Station, then Train HILL to City Station, leaves in 25 minutes, \(clock(10, 27)), arrives \(clock(10, 50)), Direct, takes 23 minutes"
        )
    }

    @Test func threeChangesAndAWalkAtTheEnd() {
        let start = adelaide(2027, 1, 5, 10, 15)
        var legs: [Leg] = (0..<4).map { index in
            .ride(departure(at: start.addingTimeInterval(Double(index) * 1800), rideMinutes: 20))
        }
        let last = JourneyFixtures.stop(PreviewTimetable.hilltop)
        let end = start.addingTimeInterval(3 * 1800 + 20 * 60)
        legs.append(
            .walk(Walk(from: last, to: JourneyFixtures.stop(PreviewTimetable.interchange), metres: 1250, start: end, end: end.addingTimeInterval(1250))))
        let summary = JourneySummary(Journey(legs: legs))

        let train = JourneyStep.ride(PreviewTimetable.trainRoute)
        #expect(summary.steps == [train, .change, train, .change, train, .change, train, .walk(metres: 1250)])
        #expect(summary.changesText == "3 changes")
        // 10:15 to 12:05, then 1250 seconds on foot: 2 h 10 min 50 s.
        #expect(TimeText.duration(summary.totalSeconds, rounding: .up) == "2 h 11 min")
        #expect(summary.firstWalkText == nil)
    }

    @Test func serviceNotesAreSaidOncePerKind() {
        let coach = RouteInfo(id: "C1", shortName: "C1", longName: "Coach", mode: .coach)
        let school = RouteInfo(id: "S9", shortName: "S9", longName: "School", mode: .schoolBus)
        let start = adelaide(2027, 1, 5, 10, 15)
        let journey = Journey(legs: [
            .ride(departure(at: start, route: coach)),
            .ride(departure(at: start.addingTimeInterval(1800), route: coach)),
            .ride(departure(at: start.addingTimeInterval(3600), route: school)),
            .ride(departure(at: start.addingTimeInterval(5400))),
        ])
        let summary = JourneySummary(journey)

        #expect(summary.serviceNoteModes == [.coach, .schoolBus])
        #expect(summary.spoken(now: now, locale: australia).hasSuffix("Booking may be required, School service"))
        #expect(JourneySummary(JourneyFixtures.direct(at: start)).serviceNoteModes.isEmpty)
    }

    @Test func stepsAsVoiceOverSaysThem() {
        #expect(JourneyStep.ride(PreviewTimetable.busRoute).spoken == "Bus B1")
        #expect(JourneyStep.walk(metres: 150).spoken == "walk 150 metres")
        #expect(JourneyStep.change.spoken == "change")
    }
}
