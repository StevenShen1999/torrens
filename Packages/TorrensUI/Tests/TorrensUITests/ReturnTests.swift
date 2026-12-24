import Foundation
import SwiftUI
import Testing
import TorrensCore

@testable import TorrensUI

/// What happens when the app comes back from the background.
@MainActor
@Suite struct ReturnTests {
    private let start = adelaide(2027, 1, 5, 10, 15)
    private let board = Destination.board(SavedTrip(origin: PreviewTimetable.city, destination: PreviewTimetable.hilltop))

    // MARK: How long the app was away

    /// Feeds an `Absence` the phases in order, each with its seconds after
    /// `start`, and returns what it answered to each.
    private func answers(_ steps: (phase: ScenePhase, seconds: TimeInterval)...) -> [Bool] {
        var absence = Absence()
        return steps.map { absence.endsLong(with: $0.phase, at: start.addingTimeInterval($0.seconds)) }
    }

    @Test func aShortTimeAwayIsNotALongAbsence() {
        #expect(answers((.inactive, 0), (.background, 0), (.inactive, 60), (.active, 60)) == [false, false, false, false])
    }

    @Test func halfAnHourAwayIsALongAbsenceOnce() {
        // Still active a minute later: the absence has been dealt with.
        #expect(answers((.background, 0), (.inactive, 1800), (.active, 1800), (.active, 1860)) == [false, false, true, false])
    }

    @Test func anAbsenceCountsFromFiveMinutes() {
        #expect(answers((.background, 0), (.active, Absence.long - 1)) == [false, false])
        #expect(answers((.background, 0), (.active, Absence.long)) == [false, true])
    }

    @Test func lookingAwayWithoutLeavingIsNoAbsence() {
        // Control Centre or a system alert: inactive, never in the background.
        #expect(answers((.inactive, 0), (.active, 3600)) == [false, false])
    }

    @Test func anAbsenceCountsFromWhenTheAppFirstLeft() {
        #expect(answers((.background, 0), (.background, 240), (.active, 360)) == [false, false, true])
    }

    @Test func eachAbsenceIsMeasuredOnItsOwn() {
        // Four minutes away twice is not eight minutes away.
        #expect(answers((.background, 0), (.active, 240), (.background, 300), (.active, 540)) == [false, false, false, false])
    }

    // MARK: Screens of a journey that is over

    @Test func aJourneyIsFinishedHalfAnHourAfterItArrives() {
        // 10:15 to 10:35.
        let journey = JourneyFixtures.direct(at: start)
        for screen in [Destination.journey(journey), .map(journey), .service(journey.rides[0])] {
            #expect(!screen.isFinished(at: start))
            // On its way, and then possibly running late.
            #expect(!screen.isFinished(at: adelaide(2027, 1, 5, 10, 34)))
            #expect(!screen.isFinished(at: adelaide(2027, 1, 5, 11, 5)))
            #expect(screen.isFinished(at: adelaide(2027, 1, 5, 11, 5, 1)))
        }
    }

    @Test func screensThatAreNotAboutOneJourneyNeverFinish() {
        let later = start.addingTimeInterval(7 * 24 * 60 * 60)
        #expect(!board.isFinished(at: later))
        #expect(!Destination.alerts(AlertScope(routeIDs: ["HILL"])).isFinished(at: later))
        #expect(!Destination.about.isFinished(at: later))
    }

    @Test func aFinishedJourneyGoesWithTheScreensOpenedFromIt() {
        let journey = JourneyFixtures.direct(at: start)
        let path = [board, .journey(journey), .service(journey.rides[0]), .map(journey)]
        #expect(Destination.current(path, at: adelaide(2027, 1, 5, 10, 45)) == path)
        #expect(Destination.current(path, at: adelaide(2027, 1, 5, 12, 0)) == [board])
    }

    @Test func aFinishedRideGoesButTheJourneyItBelongsToStays() {
        // Bus 10:15 to 10:35, then the train 10:45 to 11:05.
        let journey = JourneyFixtures.busWalkTrain(busAt: start)
        let path = [board, .journey(journey), .service(journey.rides[0])]
        // 11:10: the bus ride ended 35 minutes ago, the journey 5 minutes ago.
        #expect(Destination.current(path, at: adelaide(2027, 1, 5, 11, 10)) == [board, .journey(journey)])
    }

    @Test func aPathWithNothingFinishedIsLeftAlone() {
        #expect(Destination.current([], at: start) == [])
        #expect(Destination.current([board, .about], at: start) == [board, .about])
    }
}
