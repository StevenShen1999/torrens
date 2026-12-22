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
        /// Picking from the places reachable from the origin.
        case destination
        /// Both ends chosen: pick routes if there are several, then save.
        case review
    }

    /// The text in the search field: the origin search in the first step, the
    /// destination filter in the second.
    private(set) var searchText = ""
    private(set) var originResults: [Place] = []
    /// `true` once a search for the current text has come back.
    private(set) var hasSearched = false
    private(set) var origin: Place?
    private(set) var destinations: [Place] = []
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

    /// The route step is skipped when there is nothing to choose between.
    var showsRouteFilter: Bool { step == .review && routes.count > 1 }

    var canSave: Bool { step == .review && routesLoaded }

    /// The destinations matching the filter text, by name or stop number.
    var filteredDestinations: [Place] {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return destinations }
        return destinations.filter { place in
            place.name.localizedCaseInsensitiveContains(query) || place.code.map(String.init)?.hasPrefix(query) == true
        }
    }

    // MARK: Step 1: origin

    /// Call as the user types. In the origin step this searches once typing
    /// pauses; in the destination step it filters the list straight away.
    func updateSearchText(_ text: String) {
        guard text != searchText else { return }
        searchText = text
        guard step == .origin else { return }
        searchTask?.cancel()
        hasSearched = false
        let query = text.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else {
            searchTask = nil
            originResults = []
            errorMessage = nil
            return
        }
        searchTask = Task { [debounce] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            await search(for: query)
        }
    }

    private func search(for query: String) async {
        do {
            let results = try await timetable.searchPlaces(matching: query, limit: Self.searchLimit)
            guard isCurrentSearch(query) else { return }
            originResults = results
            errorMessage = nil
        } catch {
            guard isCurrentSearch(query) else { return }
            originResults = []
            errorMessage = error.localizedDescription
        }
        hasSearched = true
    }

    /// `false` when the text has changed or an origin was picked meanwhile.
    private func isCurrentSearch(_ query: String) -> Bool {
        !Task.isCancelled && step == .origin && query == searchText.trimmingCharacters(in: .whitespaces)
    }

    func chooseOrigin(_ place: Place) async {
        searchTask?.cancel()
        searchTask = nil
        origin = place
        searchText = ""
        originResults = []
        hasSearched = false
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
        origin = nil
        destinations = []
        searchText = ""
        errorMessage = nil
        clearDestination()
    }

    // MARK: Step 2: destination

    func chooseDestination(_ place: Place) async {
        guard let origin else { return }
        destination = place
        searchText = ""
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

    /// Adds or removes one route. Choosing none, or every one, means all.
    func toggle(_ route: RouteInfo) {
        var selected = routeFilter ?? []
        if selected.contains(route.id) {
            selected.remove(route.id)
        } else {
            selected.insert(route.id)
        }
        routeFilter = selected.isEmpty || selected.count == routes.count ? nil : selected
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
