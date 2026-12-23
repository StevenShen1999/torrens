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

    /// The modes to draw for a trip: one that serves both ends if there is
    /// one; otherwise the origin's and then the destination's, because the
    /// trip needs a change between them (a bus stop and a station).
    static func modes(for trip: SavedTrip) -> [Mode] {
        if let shared = trip.origin.modes.intersection(trip.destination.modes).primaryMode { return [shared] }
        let ends = [trip.origin.modes.primaryMode, trip.destination.modes.primaryMode].compactMap { $0 }
        return ends.isEmpty ? [.bus] : ends
    }

    /// "Bus", or "Bus and train" for a trip whose ends share no mode.
    static func modesLabel(_ modes: [Mode]) -> String {
        guard let first = modes.first else { return "" }
        return ([first.label] + modes.dropFirst().map { $0.label.lowercased() }).joined(separator: " and ")
    }

    /// "Direct", "1 change" or "3 changes".
    static func changes(_ count: Int) -> String {
        switch count {
        case ...0: "Direct"
        case 1: "1 change"
        default: "\(count) changes"
        }
    }

    /// A walking distance: "150 m", and "1.2 km" from a kilometre up.
    static func distance(metres: Int) -> String {
        if metres < 1000 { return "\(metres) m" }
        let tenths = (Double(metres) / 100).rounded()
        return tenths.truncatingRemainder(dividingBy: 10) == 0 ? "\(Int(tenths / 10)) km" : "\(tenths / 10) km"
    }

    /// The distance as VoiceOver should say it: "150 metres", "1.2 kilometres".
    static func spokenDistance(metres: Int) -> String {
        if metres == 1 { return "1 metre" }
        if metres < 1000 { return "\(metres) metres" }
        let short = distance(metres: metres)
        return short == "1 km" ? "1 kilometre" : short.replacingOccurrences(of: " km", with: " kilometres")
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
