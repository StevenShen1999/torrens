import SwiftUI
import TorrensCore

/// Home: the saved trips, with notices about the timetable above them.
struct TripsListView: View {
    @State private var model: TripsListModel
    @State private var isAddingTrip = false
    /// The trip whose collection is being chosen from the swipe action.
    @State private var choosingFor: TripRow?
    /// What the name being typed is for.
    @State private var naming: Naming?
    @State private var nameText = ""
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
            ForEach(model.sections) { section in
                Section {
                    ForEach(Array(section.rows.enumerated()), id: \.element.id) { index, row in
                        tripRow(row)
                            .accessibilityIdentifier("trips.row.\(section.firstIndex + index)")
                            .contextMenu { collectionChoices(for: row) }
                            .swipeActions(edge: .leading) {
                                Button {
                                    choosingFor = row
                                } label: {
                                    Label("Collection", systemImage: Symbol.collection.rawValue)
                                }
                                .tint(.indigo)
                            }
                    }
                    .onDelete { model.delete(at: $0, in: section) }
                    .onMove { model.move(fromOffsets: $0, toOffset: $1, in: section) }
                } header: {
                    if let name = section.name {
                        collectionHeader(name)
                    }
                }
            }
        }
        .confirmationDialog("Move to a collection", isPresented: isChoosing, titleVisibility: .visible, presenting: choosingFor) { row in
            collectionChoices(for: row)
        }
        .alert(naming?.title ?? "", isPresented: isNaming, presenting: naming) { naming in
            TextField("Name", text: $nameText)
                .accessibilityIdentifier("trips.collection.name")
            Button("Cancel", role: .cancel) {}
            Button(naming.actionTitle) {
                switch naming {
                case .new(let tripID): model.setCollection(nameText, for: tripID)
                case .rename(let name): model.renameCollection(name, to: nameText)
                }
            }
        } message: { naming in
            Text(naming.message)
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

    // MARK: Collections

    /// What a name is being typed for.
    private enum Naming: Identifiable {
        /// A new collection, for this trip to go into.
        case new(tripID: UUID)
        case rename(String)

        var id: String {
            switch self {
            case .new(let tripID): "new.\(tripID)"
            case .rename(let name): "rename.\(name)"
            }
        }

        var title: String {
            switch self {
            case .new: "New collection"
            case .rename: "Rename collection"
            }
        }

        var message: String {
            switch self {
            case .new: "Trips in a collection are listed together under its name."
            case .rename: "Using another collection's name joins the two."
            }
        }

        var actionTitle: String {
            switch self {
            case .new: "Create"
            case .rename: "Rename"
            }
        }
    }

    private var isChoosing: Binding<Bool> {
        Binding {
            choosingFor != nil
        } set: { isShown in
            if !isShown { choosingFor = nil }
        }
    }

    private var isNaming: Binding<Bool> {
        Binding {
            naming != nil
        } set: { isShown in
            if !isShown { naming = nil }
        }
    }

    /// Where a trip can go: each collection, a new one, or out of the one
    /// it is in. Used by the row's menu and by its swipe action.
    @ViewBuilder
    private func collectionChoices(for row: TripRow) -> some View {
        ForEach(model.collections, id: \.self) { name in
            if name != row.trip.collection {
                Button {
                    model.setCollection(name, for: row.id)
                } label: {
                    Label("Move to \(name)", systemImage: Symbol.collection.rawValue)
                }
            }
        }
        Button {
            nameText = ""
            naming = .new(tripID: row.id)
        } label: {
            Label("New collection…", systemImage: Symbol.newCollection.rawValue)
        }
        .accessibilityIdentifier("trips.collection.new")
        if let current = row.trip.collection {
            Button {
                model.setCollection(nil, for: row.id)
            } label: {
                Label("Remove from \(current)", systemImage: Symbol.leaveCollection.rawValue)
            }
        }
    }

    /// A collection's name over its trips, with a menu to rename it or to
    /// let its trips go.
    private func collectionHeader(_ name: String) -> some View {
        HStack {
            Text(name)
                .font(.headline)
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            Menu {
                Button {
                    nameText = name
                    naming = .rename(name)
                } label: {
                    Label("Rename…", systemImage: Symbol.rename.rawValue)
                }
                Button(role: .destructive) {
                    model.renameCollection(name, to: nil)
                } label: {
                    Label("Remove collection, keep trips", systemImage: Symbol.leaveCollection.rawValue)
                }
            } label: {
                Image(.more)
                    .font(.body)
            }
            .accessibilityLabel("\(name) collection options")
        }
        .textCase(nil)
        .accessibilityIdentifier("trips.collection.\(name)")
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
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        AdaptiveStack {
            icons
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
        .accessibilityValue("\(TripText.modesLabel(row.modes)), \(row.subtitle)")
    }

    /// One icon, or two when the ends share no mode: the origin's above the
    /// destination's, beside their names. At accessibility sizes the icons
    /// sit above the text, so they go side by side.
    @ViewBuilder private var icons: some View {
        if row.modes.count > 1 {
            let layout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 6))
            layout {
                ForEach(row.modes, id: \.self) { mode in
                    ModeIcon(mode: mode)
                }
            }
        } else {
            ModeIcon(mode: row.mode)
        }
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
