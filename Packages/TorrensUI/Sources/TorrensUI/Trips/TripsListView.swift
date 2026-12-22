import SwiftUI
import TorrensCore

/// Home: the saved trips, with notices about the timetable above them.
struct TripsListView: View {
    @State private var model: TripsListModel
    @State private var isAddingTrip = false
    private let session: TimetableSession
    private let store: SavedTripStore
    private let now: @Sendable () -> Date

    init(session: TimetableSession, store: SavedTripStore, now: @escaping @Sendable () -> Date) {
        self.session = session
        self.store = store
        self.now = now
        _model = State(initialValue: TripsListModel(session: session, store: store, now: now))
    }

    var body: some View {
        List {
            notices
            Section {
                ForEach(Array(model.rows.enumerated()), id: \.element.id) { index, row in
                    tripRow(row)
                        .accessibilityIdentifier("trips.row.\(index)")
                }
                .onDelete { model.delete(at: $0) }
                .onMove { model.move(fromOffsets: $0, toOffset: $1) }
            }
        }
        .overlay {
            if model.hasLoaded && model.rows.isEmpty { emptyState }
        }
        .navigationTitle("Trips")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                NavigationLink(value: Destination.about) {
                    Label("About", systemImage: Symbol.about.rawValue)
                }
                .accessibilityIdentifier("trips.about")
            }
            if !model.rows.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    EditButton()
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isAddingTrip = true
                } label: {
                    Label("Add trip", systemImage: Symbol.add.rawValue)
                }
                .accessibilityIdentifier("trips.add")
            }
        }
        .sheet(isPresented: $isAddingTrip) {
            Task { await model.load() }
        } content: {
            TripEditorView(timetable: session.timetable, store: store, now: now)
        }
        .alert("Couldn't save your trips", isPresented: hasError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
        // Runs when the list appears, when it comes back from another screen,
        // and when a new timetable is installed.
        .task(id: session.revision) {
            await model.load()
            await session.checkQuietly()
        }
    }

    private var hasError: Binding<Bool> {
        Binding {
            model.errorMessage != nil
        } set: { isShown in
            if !isShown { model.errorMessage = nil }
        }
    }

    @ViewBuilder
    private func tripRow(_ row: TripRow) -> some View {
        if row.isAvailable {
            NavigationLink(value: Destination.board(row.trip)) {
                TripRowView(row: row)
            }
        } else {
            TripRowView(row: row)
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No saved trips", systemImage: Symbol.noTrips.rawValue)
        } description: {
            Text("Save a trip from one stop to another to see its next departures.")
        } actions: {
            Button("Add a trip") { isAddingTrip = true }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("trips.addFirst")
        }
    }

    // MARK: Notices

    @ViewBuilder private var notices: some View {
        if let expiredOn = model.expiredOn {
            Section {
                NoticeRow(
                    symbol: .warning, tint: .orange, title: "Timetable out of date",
                    message: "It ended on \(TimeText.day(expiredOn)). Update to see current services.")
            }
        }
        switch session.update {
        case .available(let feedVersion, let bytes):
            Section {
                NoticeRow(
                    symbol: .update, tint: .accentColor, title: "New timetable available",
                    message: "Version \(feedVersion), \(TimeText.size(bytes: bytes))", actionTitle: "Update"
                ) {
                    Task { await session.install() }
                }
            }
        case .installing(let progress):
            Section {
                ProgressView(value: progress) {
                    Text("Updating timetable…")
                }
            }
        case .installFailed(let message):
            Section {
                NoticeRow(symbol: .warning, tint: .orange, title: "Update failed", message: message, actionTitle: "Try again") {
                    Task { await session.install() }
                }
            }
        case .idle, .checking, .upToDate, .installed, .checkFailed:
            EmptyView()
        }
    }
}

/// A saved trip: origin over destination, with its routes underneath.
private struct TripRowView: View {
    let row: TripRow

    var body: some View {
        AdaptiveStack {
            ModeIcon(mode: row.mode)
                .foregroundStyle(row.isAvailable ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
            VStack(alignment: .leading, spacing: 2) {
                Text(row.trip.origin.name)
                    .font(.headline)
                Text("\(Text("to").foregroundStyle(.secondary)) \(Text(row.trip.destination.name).fontWeight(.semibold))")
                Text(row.subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(row.isAvailable ? .primary : .secondary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(row.trip.origin.name) to \(row.trip.destination.name)")
        .accessibilityValue("\(row.mode.label), \(row.subtitle)")
    }
}

/// A message about the timetable, with an optional action beside it.
private struct NoticeRow: View {
    let symbol: Symbol
    let tint: Color
    let title: String
    let message: String
    var actionTitle: String?
    var action: (() -> Void)?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        // Icon, text and button in a line; in a column at accessibility
        // sizes, where the text needs the whole width.
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) {
                icon
                text
                button
            }
        } else {
            HStack(spacing: 12) {
                icon
                text
                Spacer(minLength: 0)
                button
            }
        }
    }

    private var icon: some View {
        Image(symbol)
            .font(.title3)
            .foregroundStyle(tint)
            .accessibilityHidden(true)
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var button: some View {
        if let actionTitle, let action {
            Button(actionTitle, action: action)
                .buttonStyle(.bordered)
                .fixedSize()
                .accessibilityIdentifier("trips.update")
        }
    }
}
