import SwiftUI
import TorrensCore

/// The sheet for adding a trip. One page that fills in from the top: pick the
/// origin, then the destination (a place with a direct service, or any place
/// found by searching), then the routes if several run direct.
struct TripEditorView: View {
    @State private var model: TripEditorModel
    @FocusState private var isSearchFocused: Bool
    @Environment(\.dismiss) private var dismiss

    init(timetable: any TimetableQuerying, store: SavedTripStore, now: @escaping @Sendable () -> Date) {
        _model = State(initialValue: TripEditorModel(timetable: timetable, store: store, now: now))
    }

    /// Starts from a model that is already part-way through, for previews.
    init(model: TripEditorModel) {
        _model = State(initialValue: model)
    }

    var body: some View {
        NavigationStack {
            List {
                originSection
                if model.origin != nil { destinationSection }
                if model.showsRouteFilter { routesSection }
                if let message = model.errorMessage {
                    Section {
                        Label {
                            Text(message)
                        } icon: {
                            Image(.warning)
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }
            .navigationTitle("New trip")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("editor.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            if await model.save() { dismiss() }
                        }
                    }
                    .disabled(!model.canSave)
                    .accessibilityIdentifier("editor.save")
                }
            }
            .onAppear { isSearchFocused = true }
        }
    }

    // MARK: Step 1

    @ViewBuilder private var originSection: some View {
        Section("From") {
            if let origin = model.origin {
                ChosenPlaceRow(place: origin, changeIdentifier: "editor.changeOrigin") {
                    model.clearOrigin()
                    isSearchFocused = true
                }
            } else {
                searchField(prompt: "Search stops and stations", identifier: "editor.search")
                placeButtons(model.originResults) { place in
                    Task { await model.chooseOrigin(place) }
                }
                if model.hasSearched && model.originResults.isEmpty && model.errorMessage == nil {
                    Text("No stops or stations match.")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: Step 2

    @ViewBuilder private var destinationSection: some View {
        Section {
            if let destination = model.destination {
                ChosenPlaceRow(place: destination, changeIdentifier: "editor.changeDestination") {
                    model.clearDestination()
                }
                if model.needsChange {
                    noteRow("No direct service runs between these stops. This trip will show journeys with a change.")
                        .accessibilityIdentifier("editor.needsChange")
                }
            } else {
                searchField(prompt: "Search all stops and stations", identifier: "editor.destinationSearch")
                if model.isSearchingDestinations {
                    placeButtons(model.destinationResults) { place in
                        Task { await model.chooseDestination(place) }
                    }
                    if model.hasSearched && model.destinationResults.isEmpty && model.errorMessage == nil {
                        Text("No stops or stations match.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("To")
        }
        // With nothing typed, the places one vehicle reaches from the origin.
        if model.destination == nil && !model.isSearchingDestinations {
            Section {
                if model.isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                } else if model.destinations.isEmpty {
                    if model.errorMessage == nil {
                        Text("No direct services leave from here. Search for a stop or station to plan a journey with a change.")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    placeButtons(model.destinations) { place in
                        Task { await model.chooseDestination(place) }
                    }
                }
            } header: {
                Text("Direct from here")
            } footer: {
                if !model.destinations.isEmpty {
                    Text("Search to choose anywhere else. The trip will then show journeys with a change.")
                }
            }
        }
    }

    private func placeButtons(_ places: [Place], choose: @escaping (Place) -> Void) -> some View {
        ForEach(places) { place in
            Button {
                isSearchFocused = false
                choose(place)
            } label: {
                PlaceRow(place: place)
            }
            .tint(.primary)
            .accessibilityIdentifier("editor.place.\(place.id)")
        }
    }

    /// A line of explanation inside a section.
    private func noteRow(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(.change)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(text)
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }

    // MARK: Step 3

    private var routesSection: some View {
        Section {
            Button {
                model.selectAllRoutes()
            } label: {
                SelectableRow(isSelected: model.routeFilter == nil) {
                    Text("All routes")
                        .foregroundStyle(.primary)
                }
            }
            .tint(.primary)
            .accessibilityIdentifier("editor.route.all")
            ForEach(model.routes) { route in
                Button {
                    model.toggle(route)
                } label: {
                    SelectableRow(isSelected: model.isSelected(route)) {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 10) {
                                RouteBadge(route: route)
                                routeName(route)
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                RouteBadge(route: route)
                                routeName(route)
                            }
                        }
                    }
                }
                .tint(.primary)
                .accessibilityIdentifier("editor.route.\(route.id)")
            }
        } header: {
            Text("Routes")
        } footer: {
            Text("“All routes” also shows journeys with a change. Choose routes to show only their direct services.")
        }
    }

    private func routeName(_ route: RouteInfo) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(route.longName.isEmpty ? route.mode.label : route.longName)
                .foregroundStyle(.primary)
            ServiceNote(mode: route.mode)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Search field

    private func searchField(prompt: String, identifier: String) -> some View {
        HStack(spacing: 8) {
            Image(.search)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(prompt, text: searchText)
                .focused($isSearchFocused)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.words)
                .submitLabel(.search)
                .accessibilityIdentifier(identifier)
            if !model.searchText.isEmpty {
                Button {
                    model.updateSearchText("")
                } label: {
                    Image(.clear)
                        .foregroundStyle(Color(.tertiaryLabel))
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Clear text")
            }
        }
    }

    private var searchText: Binding<String> {
        Binding {
            model.searchText
        } set: { text in
            model.updateSearchText(text)
        }
    }
}

/// A place already picked, with a button to pick again.
private struct ChosenPlaceRow: View {
    let place: Place
    let changeIdentifier: String
    let change: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                PlaceRow(place: place)
                button
            }
            VStack(alignment: .leading, spacing: 8) {
                PlaceRow(place: place)
                button
            }
        }
    }

    private var button: some View {
        Button("Change", action: change)
            .buttonStyle(.borderless)
            .fixedSize()
            .accessibilityIdentifier(changeIdentifier)
    }
}

/// A row with a checkmark on the trailing edge when selected.
private struct SelectableRow<Content: View>: View {
    let isSelected: Bool
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 12) {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
            Image(.selected)
                .fontWeight(.semibold)
                .foregroundStyle(Color.accentColor)
                .opacity(isSelected ? 1 : 0)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
