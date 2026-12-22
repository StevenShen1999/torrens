import Foundation
import TorrensCore

/// Text and icons derived from places, stops and saved trips.
enum TripText {
    /// "All routes", "Route B1" or "Routes B1, B1X". The filter holds route
    /// ids; `routes` supplies their short names where it knows them.
    static func routeSummary(filter: Set<String>?, routes: [RouteInfo]) -> String {
        guard let filter, !filter.isEmpty else { return "All routes" }
        let names = filter.map { id in routes.first { $0.id == id }?.badgeText ?? id }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return (names.count == 1 ? "Route " : "Routes ") + names.joined(separator: ", ")
    }

    /// The mode to draw for a trip: one that serves both ends if there is one.
    static func mode(for trip: SavedTrip) -> Mode {
        let shared = trip.origin.modes.intersection(trip.destination.modes)
        return shared.primaryMode ?? trip.origin.modes.primaryMode ?? trip.destination.modes.primaryMode ?? .bus
    }

    /// The second line under a place name: its address, else its stop number.
    static func placeSubtitle(_ place: Place) -> String? {
        if let detail = place.detail, !detail.isEmpty { return detail }
        if let code = place.code { return "Stop \(code)" }
        return place.isStation ? "Station" : nil
    }

    /// Where to board or alight: the stop's address, else "Stop <code>".
    static func stopDescription(_ stop: StopRef) -> String? {
        if let detail = stop.detail, !detail.isEmpty { return detail }
        if let code = stop.code { return "Stop \(code)" }
        return nil
    }
}

extension RouteInfo {
    /// What to print on the route badge. A few routes have no short name.
    var badgeText: String { shortName.isEmpty ? id : shortName }
}
