import Foundation
import SwiftUI
import Testing
import TorrensCore

@testable import TorrensUI

/// Which screens are open, and which pane of a split view is in front.
@MainActor
@Suite struct HomeNavigationTests {
    private let start = adelaide(2027, 1, 5, 10, 15)
    private let trip = SavedTrip(origin: PreviewTimetable.city, destination: PreviewTimetable.hilltop)
    private let other = SavedTrip(origin: PreviewTimetable.hilltop, destination: PreviewTimetable.city)

    private var board: Destination { .board(trip) }
    private var journey: Destination { .journey(JourneyFixtures.direct(at: start)) }

    /// A journey open from a trip's departures.
    private func onAJourney() -> HomeNavigation {
        var navigation = HomeNavigation()
        navigation.open(board)
        navigation.pushed = [journey]
        return navigation
    }

    // MARK: Opening

    @Test func startsOnTheList() {
        let navigation = HomeNavigation()
        #expect(navigation.path.isEmpty)
        #expect(navigation.column == .sidebar)
        #expect(navigation.chosenTripID == nil)
    }

    @Test func openingATripPutsItsDeparturesInFront() {
        var navigation = HomeNavigation()
        navigation.open(board)
        #expect(navigation.path == [board])
        #expect(navigation.pushed.isEmpty)
        #expect(navigation.column == .detail)
        #expect(navigation.chosenTripID == trip.id)
    }

    @Test func openingAnotherTripReplacesEverythingThatWasOpen() {
        var navigation = onAJourney()
        navigation.open(.board(other))
        #expect(navigation.path == [.board(other)])
        #expect(navigation.chosenTripID == other.id)
    }

    @Test func aScreenThatIsNotATripHasNoChosenTrip() {
        var navigation = HomeNavigation()
        navigation.open(.about)
        #expect(navigation.path == [.about])
        #expect(navigation.chosenTripID == nil)
    }

    @Test func screensOpenedFromTheFirstKeepIt() {
        var navigation = HomeNavigation()
        navigation.open(board)
        navigation.pushed = [journey, .about]
        #expect(navigation.path == [board, journey, .about])
        #expect(navigation.pushed == [journey, .about])
        navigation.pushed = []
        #expect(navigation.path == [board])
    }

    // MARK: One pane showing

    @Test func goingBackToTheListKeepsTheTripLastLookedAt() {
        var navigation = HomeNavigation()
        navigation.open(board)
        navigation.systemChose(.sidebar)
        #expect(navigation.column == .sidebar)
        #expect(navigation.path == [board])
        #expect(navigation.chosenTripID == trip.id)
    }

    @Test func openingTheSameTripAgainPutsItInFrontAgain() {
        var navigation = HomeNavigation()
        navigation.open(board)
        navigation.systemChose(.sidebar)
        navigation.open(board)
        #expect(navigation.column == .detail)
        #expect(navigation.path == [board])
    }

    @Test func closingAJourneyKeepsWhatTheSystemSaid() {
        // The system says the list is in front, in the same round as it
        // closes the journey. Nothing here says otherwise: with one pane
        // showing, that would open the departures twice. `HomeView` calls
        // `showBothPanes()` only where both panes show.
        var navigation = onAJourney()
        navigation.systemChose(.sidebar)
        navigation.pushed = []
        #expect(navigation.column == .sidebar)
        #expect(navigation.path == [board])
        #expect(navigation.chosenTripID == trip.id)
    }

    @Test func aScreenOpenedWithNothingOpenBecomesTheFirst() {
        var navigation = HomeNavigation()
        navigation.pushed = [.about]
        #expect(navigation.path == [.about])
        #expect(navigation.pushed.isEmpty)
    }

    @Test func theSystemSayingTheScreensAreInFrontIsKept() {
        var navigation = HomeNavigation()
        navigation.open(board)
        navigation.systemChose(.sidebar)
        navigation.systemChose(.detail)
        #expect(navigation.column == .detail)
    }

    @Test func withNothingOpenOnlyTheListCanBeInFront() {
        var navigation = HomeNavigation()
        navigation.systemChose(.detail)
        #expect(navigation.column == .sidebar)
        navigation.showBothPanes()
        #expect(navigation.column == .sidebar)
    }

    @Test func anEmptyPathIsTheList() {
        var navigation = onAJourney()
        navigation.path = []
        #expect(navigation.column == .sidebar)
        #expect(navigation.chosenTripID == nil)
    }

    // MARK: Both panes showing

    @Test func withBothPanesShowingTheOpenScreensStayInFront() {
        // Closing a journey makes the system say the list is in front. A
        // screen that narrows then must still show the departures.
        var navigation = onAJourney()
        navigation.pushed = []
        navigation.systemChose(.sidebar)
        navigation.showBothPanes()
        #expect(navigation.column == .detail)
        #expect(navigation.path == [board])
    }

    @Test func aScreenThatWidensPutsTheTripLastLookedAtInFront() {
        var navigation = HomeNavigation()
        navigation.open(board)
        navigation.systemChose(.sidebar)
        navigation.showBothPanes()
        #expect(navigation.column == .detail)
        #expect(navigation.path == [board])
    }

    @Test func aJourneyClosedByTheAppLeavesTheDepartures() {
        // After a long absence the app closes a finished journey itself.
        var navigation = onAJourney()
        navigation.path = Destination.current(navigation.path, at: start.addingTimeInterval(3 * 60 * 60))
        navigation.systemChose(.sidebar)
        navigation.showBothPanes()
        #expect(navigation.path == [board])
        #expect(navigation.column == .detail)
    }

    // MARK: Changed and deleted trips

    @Test func aReversedTripStaysTheSameScreen() {
        var navigation = onAJourney()
        let before = navigation.firstScreen
        navigation.tripChanged(trip.reversed())
        #expect(navigation.path == [.board(trip.reversed()), journey])
        #expect(navigation.firstScreen == before)
        #expect(navigation.chosenTripID == trip.id)
        #expect(navigation.column == .detail)
    }

    @Test func aChangeToATripThatIsNotOpenIsIgnored() {
        var navigation = onAJourney()
        navigation.tripChanged(other.reversed())
        #expect(navigation.path == [board, journey])
        var about = HomeNavigation()
        about.open(.about)
        about.tripChanged(trip.reversed())
        #expect(about.path == [.about])
    }

    @Test func anotherTripIsAnotherScreen() {
        var navigation = HomeNavigation()
        #expect(navigation.firstScreen == nil)
        navigation.open(board)
        let first = navigation.firstScreen
        navigation.open(.board(other))
        #expect(navigation.firstScreen != first)
        navigation.open(.about)
        #expect(navigation.firstScreen == .other(.about))
    }

    @Test func openingAReversedTripAgainReplacesTheOldOne() {
        var navigation = HomeNavigation()
        navigation.open(board)
        navigation.systemChose(.sidebar)
        navigation.open(.board(trip.reversed()))
        #expect(navigation.path == [.board(trip.reversed())])
        #expect(navigation.column == .detail)
    }

    @Test func deletingTheOpenTripClosesIt() {
        var navigation = onAJourney()
        navigation.tripsRemoved([trip.id, other.id])
        #expect(navigation.path.isEmpty)
        #expect(navigation.column == .sidebar)
    }

    @Test func deletingAnotherTripLeavesTheOpenOne() {
        var navigation = onAJourney()
        navigation.tripsRemoved([other.id])
        #expect(navigation.path == [board, journey])
        #expect(navigation.column == .detail)
    }

    @Test func deletingATripWhileAboutIsOpenLeavesIt() {
        var navigation = HomeNavigation()
        navigation.open(.about)
        navigation.tripsRemoved([trip.id])
        #expect(navigation.path == [.about])
    }
}
