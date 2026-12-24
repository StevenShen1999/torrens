import Foundation
import SwiftUI
import TorrensCore

/// Which screens are open and, in a split view, which pane is in front when
/// there is room for one.
///
/// While the split view shows one pane, it says which is in front: that is
/// how the app hears that the user went back to the list. The app says so
/// only when it opens a screen, and when nothing is open any more. Going
/// back to the list keeps `path`, so that the trip last looked at is the
/// one beside the list when there is room for both.
///
/// With both panes showing the app owns it instead. On iOS 27.3 the system
/// then says the list is in front whenever the last screen opened from the
/// first one closes, and a screen that narrows after that shows the list
/// rather than what was beside it. `showBothPanes()` puts that right.
/// Doing the same with one pane showing makes the system open the first
/// screen a second time, over itself.
struct HomeNavigation: Equatable {
    /// The open screens. The first was chosen from the trips list; each of
    /// the rest was opened from the one before it. Empty until a screen is
    /// chosen.
    var path: [Destination] = [] {
        didSet {
            if path.isEmpty { column = .sidebar }
        }
    }

    /// The pane a split view shows when it has room for one.
    private(set) var column = NavigationSplitViewColumn.sidebar

    /// The screens opened from the first one: what the split view's second
    /// pane has on top of its first screen.
    var pushed: [Destination] {
        get { Array(path.dropFirst()) }
        set { path = Array(path.prefix(1)) + newValue }
    }

    /// The saved trip whose departures are the first screen.
    var chosenTripID: UUID? {
        guard case .board(let trip) = path.first else { return nil }
        return trip.id
    }

    /// What makes the first screen the screen it is. A trip's departures
    /// stay the same screen when the trip itself changes.
    enum FirstScreen: Hashable {
        case departures(UUID)
        case other(Destination)
    }

    var firstScreen: FirstScreen? {
        guard let first = path.first else { return nil }
        if case .board(let trip) = first { return .departures(trip.id) }
        return .other(first)
    }

    /// Shows a screen chosen from the trips list, in place of whatever was
    /// open.
    mutating func open(_ destination: Destination) {
        path = [destination]
        column = .detail
    }

    /// The split view says which pane it shows.
    mutating func systemChose(_ column: NavigationSplitViewColumn) {
        // Nothing is open, so there is only the list to show.
        self.column = path.isEmpty ? .sidebar : column
    }

    /// Both panes are on screen, or still are after the system chose a
    /// pane: the open screens are what a narrower screen goes on showing.
    mutating func showBothPanes() {
        if !path.isEmpty { column = .detail }
    }

    /// The open trip was changed where its departures show, by reversing
    /// it. `path` takes the new one, so that a screen made from it again
    /// shows the trip as it is saved.
    mutating func tripChanged(_ trip: SavedTrip) {
        if chosenTripID == trip.id { path[0] = .board(trip) }
    }

    /// Saved trips were deleted. The departures of one of them close.
    mutating func tripsRemoved(_ ids: Set<UUID>) {
        if let chosenTripID, ids.contains(chosenTripID) { path = [] }
    }
}
