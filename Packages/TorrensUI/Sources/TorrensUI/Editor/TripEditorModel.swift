import Foundation
import Observation
import TorrensCore

/// Builds a new saved trip in three steps: origin, destination, routes.
@MainActor
@Observable
final class TripEditorModel {
    enum Step: Equatable {
        /// Searching for where the trip starts.
        case origin
        /// Picking where the trip ends: one of the places with a direct
        /// service from the origin, or any place found by searching.
        case destination
        /// Both ends chosen: pick routes if there are several, then save.
        case review
    }

    /// A line whose stops are listed in place of the search results.
    struct OpenLine: Equatable {
        var route: RouteInfo
        /// Empty until the stops are loaded.
        var directions: [LineDirection] = []
        var isLoading = true
    }

    /// The text in the search field: the origin search in the first step, the
    /// destination search in the second.
    private(set) var searchText = ""
    private(set) var originResults: [Place] = []
    /// The lines matching the search text, in either step: by number or
    /// code ("506", "GAWC") or by name ("Gawler").
    private(set) var lineResults: [RouteInfo] = []
    /// The line picked from `lineResults`, with its stops to choose from.
    private(set) var openLine: OpenLine?
    /// `true` once a search for the current text has come back.
    private(set) var hasSearched = false
    private(set) var origin: Place?
    /// The places with a direct service from the origin, listed while the
    /// destination search field is empty.
    private(set) var destinations: [Place] = []
    /// Every place matching the destination search, whether or not a direct
    /// service runs there. Never contains the origin.
    private(set) var destinationResults: [Place] = []
    private(set) var destination: Place?
    private(set) var routes: [RouteInfo] = []
    /// Route ids to save with the trip. `nil` means every route.
    private(set) var routeFilter: Set<String>?
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    /// The debounced search in flight, if any.
    private(set) var searchTask: Task<Void, Never>?

    private let timetable: any TimetableQuerying
    private let store: SavedTripStore
    private var isSaving = false
    private let now: @Sendable () -> Date
    private let debounce: Duration
    private var routesLoaded = false

    static let searchLimit = 30
    /// How many lines a search lists.
    static let lineLimit = 5

    init(
        timetable: any TimetableQuerying,
        store: SavedTripStore,
        now: @escaping @Sendable () -> Date,
        debounce: Duration = .milliseconds(250)
    ) {
        self.timetable = timetable
        self.store = store
        self.now = now
        self.debounce = debounce
    }

    var step: Step {
        if origin == nil { return .origin }
        if destination == nil { return .destination }
        return .review
    }

    /// The route step is skipped when there is nothing to choose between:
    /// one direct route, or none.
    var showsRouteFilter: Bool { step == .review && routes.count > 1 }

    /// `true` once both ends are chosen and no direct service joins them, so
    /// the trip will show journeys with a change and has no routes to pick.
    var needsChange: Bool { step == .review && routesLoaded && routes.isEmpty }

    /// A trip can be saved whether or not a direct service exists.
    var canSave: Bool { step == .review && routesLoaded }

    /// `true` while the destination step lists search results instead of the
    /// places with a direct service.
    var isSearchingDestinations: Bool { step == .destination && !query.isEmpty }

    private var query: String { searchText.trimmingCharacters(in: .whitespaces) }

    /// `true` when the text is the start of a line's number or code, so that
    /// lines are what was meant and go above the stops: "506", "gawc".
    /// Text that only matches a line's name ("gawler") lists the stops first.
    var linesComeFirst: Bool {
        let typed = Self.code(query)
        guard !typed.isEmpty, let first = lineResults.first else { return false }
        return Self.code(first.shortName).hasPrefix(typed)
    }

    /// The open line's stops as they can be chosen: without the origin in
    /// the destination step, as a trip cannot end where it starts.
    var openLineDirections: [LineDirection] {
        guard let openLine else { return [] }
        return openLine.directions.compactMap { direction in
            let stops = direction.stops.filter { $0.id != origin?.id }
            return stops.isEmpty ? nil : LineDirection(headsign: direction.headsign, stops: stops)
        }
    }

    /// `true` once a search has come back with neither stops nor lines.
    var foundNothing: Bool {
        guard hasSearched, errorMessage == nil, lineResults.isEmpty else { return false }
        return step == .origin ? originResults.isEmpty : destinationResults.isEmpty
    }

    private static func code(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    // MARK: Search

    /// Call as the user types. Searches every place once typing pauses: for
    /// the origin in the first step, for the destination in the second.
    func updateSearchText(_ text: String) {
        guard text != searchText else { return }
        searchText = text
        let step = step
        guard step != .review else { return }
        searchTask?.cancel()
        hasSearched = false
        // Typing again goes back from a line's stops to searching.
        openLine = nil
        let query = query
        guard !query.isEmpty else {
            searchTask = nil
            originResults = []
            destinationResults = []
            lineResults = []
            errorMessage = nil
            return
        }
        searchTask = Task { [debounce] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            await search(for: query, in: step)
        }
    }

    private func search(for query: String, in step: Step) async {
        do {
            let results = try await timetable.searchPlaces(matching: query, limit: Self.searchLimit)
            let lines = try await timetable.searchRoutes(matching: query, limit: Self.lineLimit)
            guard isCurrentSearch(query, in: step) else { return }
            lineResults = lines
            if step == .origin {
                originResults = results
            } else {
                // A trip cannot end where it starts.
                destinationResults = results.filter { $0.id != origin?.id }
            }
            errorMessage = nil
        } catch {
            guard isCurrentSearch(query, in: step) else { return }
            originResults = []
            destinationResults = []
            lineResults = []
            errorMessage = error.localizedDescription
        }
        hasSearched = true
    }

    /// `false` when the text has changed or a place was picked meanwhile.
    private func isCurrentSearch(_ query: String, in step: Step) -> Bool {
        !Task.isCancelled && self.step == step && query == self.query
    }

    private func endSearch() {
        searchTask?.cancel()
        searchTask = nil
        searchText = ""
        originResults = []
        destinationResults = []
        lineResults = []
        openLine = nil
        hasSearched = false
    }

    // MARK: Lines

    /// Lists a line's stops in place of the search results, to choose one.
    func open(_ route: RouteInfo) async {
        guard step != .review else { return }
        openLine = OpenLine(route: route)
        do {
            let directions = try await timetable.stops(onRoute: route.id)
            guard openLine?.route == route else { return }
            openLine = OpenLine(route: route, directions: directions, isLoading: false)
            errorMessage = nil
        } catch {
            guard openLine?.route == route else { return }
            openLine = nil
            errorMessage = error.localizedDescription
        }
    }

    /// Back from a line's stops to the search results.
    func closeLine() {
        openLine = nil
    }

    // MARK: Step 1: origin

    func chooseOrigin(_ place: Place) async {
        endSearch()
        origin = place
        destinations = []
        errorMessage = nil
        isLoading = true
        defer { isLoading = false }
        do {
            let reachable = try await timetable.destinations(from: place)
            guard origin == place else { return }
            destinations = reachable
        } catch {
            guard origin == place else { return }
            errorMessage = error.localizedDescription
        }
    }

    /// Back to step 1.
    func clearOrigin() {
        endSearch()
        origin = nil
        destinations = []
        errorMessage = nil
        clearDestination()
    }

    // MARK: Step 2: destination

    /// Picks where the trip ends: a place with a direct service, or any other
    /// place, which then needs a change. Loads the direct routes between the
    /// two ends; there may be none.
    func chooseDestination(_ place: Place) async {
        guard let origin, place.id != origin.id else { return }
        endSearch()
        destination = place
        routes = []
        routeFilter = nil
        routesLoaded = false
        errorMessage = nil
        isLoading = true
        defer { isLoading = false }
        do {
            let direct = try await timetable.routes(from: origin, to: place)
            guard destination == place else { return }
            routes = direct
            routesLoaded = true
        } catch {
            guard destination == place else { return }
            errorMessage = error.localizedDescription
        }
    }

    /// Back to step 2.
    func clearDestination() {
        endSearch()
        destination = nil
        routes = []
        routeFilter = nil
        routesLoaded = false
        if origin != nil { errorMessage = nil }
    }

    // MARK: Step 3: routes

    func isSelected(_ route: RouteInfo) -> Bool {
        routeFilter?.contains(route.id) ?? false
    }

    func selectAllRoutes() {
        routeFilter = nil
    }

    /// Adds or removes one route. Choosing none means all. Choosing every one
    /// stays a choice: it shows only their direct services, where "All
    /// routes" also shows journeys with a change.
    func toggle(_ route: RouteInfo) {
        var selected = routeFilter ?? []
        if selected.contains(route.id) {
            selected.remove(route.id)
        } else {
            selected.insert(route.id)
        }
        routeFilter = selected.isEmpty ? nil : selected
    }

    // MARK: Save

    /// Adds the trip to the saved trips. Returns `false` if it was not saved.
    func save() async -> Bool {
        // A second tap while the first is still writing must not add the trip twice.
        guard canSave, !isSaving, let origin, let destination else { return false }
        isSaving = true
        do {
            try await store.add(SavedTrip(origin: origin, destination: destination, routeFilter: routeFilter, createdAt: now()))
            return true
        } catch {
            isSaving = false
            errorMessage = error.localizedDescription
            return false
        }
    }
}
