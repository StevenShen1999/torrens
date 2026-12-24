import Foundation
import Observation
import SwiftUI
import TorrensCore

/// One saved trip as the list shows it.
struct TripRow: Identifiable, Hashable {
    /// The saved trip, with its places refreshed from the current timetable.
    var trip: SavedTrip
    /// `false` when the origin or destination is no longer in the timetable.
    var isAvailable: Bool
    /// "All routes", "Routes B1, B1X", or why the trip is unavailable.
    var subtitle: String
    /// The modes to draw: one when a mode serves both ends, otherwise the
    /// origin's and then the destination's (a bus stop and a station).
    var modes: [Mode]

    /// The first of `modes`.
    var mode: Mode { modes.first ?? .bus }

    var id: UUID { trip.id }

    static let unavailableSubtitle = "No longer in the timetable"
}

/// The trips of one collection, or the trips in none.
struct TripSection: Identifiable, Hashable {
    /// The collection's name. `nil` for the trips in no collection.
    var name: String?
    var rows: [TripRow]
    /// Where the section's first row is on the whole list.
    var firstIndex: Int

    var id: String { name.map { "collection.\($0)" } ?? "none" }
}

/// The saved trips list.
@MainActor
@Observable
final class TripsListModel {
    private(set) var rows: [TripRow] = []
    private(set) var hasLoaded = false
    /// The timetable's last day, when that day is already past in Adelaide.
    private(set) var expiredOn: ServiceDate?
    /// Set when a change could not be saved.
    var errorMessage: String?

    private let session: TimetableSession
    private let store: SavedTripStore
    private let now: @Sendable () -> Date
    private var loadCount = 0

    init(session: TimetableSession, store: SavedTripStore, now: @escaping @Sendable () -> Date) {
        self.session = session
        self.store = store
        self.now = now
    }

    /// Reads the saved trips and checks each against the current timetable.
    func load() async {
        loadCount += 1
        let token = loadCount
        let timetable = session.timetable
        var loaded: [TripRow] = []
        for trip in await store.all() {
            loaded.append(await Self.row(for: trip, in: timetable))
        }
        let info = try? await timetable.info()
        // A newer load started while this one was waiting; let it win.
        guard token == loadCount else { return }
        rows = loaded
        hasLoaded = true
        if let info, info.validTo < AdelaideCalendar.serviceDate(for: now()) {
            expiredOn = info.validTo
        } else {
            expiredOn = nil
        }
    }

    private static func row(for saved: SavedTrip, in timetable: any TimetableQuerying) async -> TripRow {
        var trip = saved
        do {
            guard let origin = try await timetable.place(id: saved.origin.id), let destination = try await timetable.place(id: saved.destination.id)
            else {
                return TripRow(trip: saved, isAvailable: false, subtitle: TripRow.unavailableSubtitle, modes: TripText.modes(for: saved))
            }
            trip.origin = origin
            trip.destination = destination
        } catch {
            // The timetable could not be read. Keep the trip as saved; the
            // departures board reports the problem when it is opened.
        }
        var routes: [RouteInfo] = []
        if trip.routeFilter != nil {
            routes = (try? await timetable.routes(from: trip.origin, to: trip.destination)) ?? []
        }
        return TripRow(
            trip: trip, isAvailable: true, subtitle: TripText.routeSummary(filter: trip.routeFilter, routes: routes), modes: TripText.modes(for: trip))
    }

    // MARK: Collections

    /// The names of the collections, in the order they are listed.
    var collections: [String] {
        Set(rows.compactMap(\.trip.collection)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// The list as it is shown: the trips in no collection first, then each
    /// collection under its name. Without collections it is one section.
    var sections: [TripSection] {
        var sections: [TripSection] = []
        var count = 0
        for name in [nil] + collections.map(Optional.some) {
            let members = rows.filter { $0.trip.collection == name }
            guard !members.isEmpty else { continue }
            sections.append(TripSection(name: name, rows: members, firstIndex: count))
            count += members.count
        }
        return sections
    }

    /// The collection a typed name means: the name without space around it,
    /// in the spelling of a collection that already has it, whatever its
    /// case. `nil` for a blank name.
    func collection(named text: String?, besides renamed: String? = nil) -> String? {
        guard let name = SavedTrip.collectionName(text) else { return nil }
        return collections.first { $0 != renamed && $0.localizedCaseInsensitiveCompare(name) == .orderedSame } ?? name
    }

    /// Moves a trip into a collection, which is made if no trip is in it
    /// yet, or out of its collection with `nil` or a blank name. Shows at
    /// once and saves in the background.
    @discardableResult
    func setCollection(_ text: String?, for id: UUID) -> Task<Void, Never> {
        let name = collection(named: text)
        guard let index = rows.firstIndex(where: { $0.id == id }), rows[index].trip.collection != name else { return Task {} }
        rows[index].trip.collection = name
        return Task {
            do {
                try await store.setCollection(name, forTrip: id)
            } catch {
                await saveFailed(error)
            }
        }
    }

    /// Makes a collection of several trips at once: each goes into the
    /// collection the name means, out of the one it was in. A name some
    /// collection already has adds the trips to that one. Does nothing for
    /// a blank name or without trips. Shows at once and saves in the
    /// background.
    @discardableResult
    func makeCollection(_ text: String?, of ids: Set<UUID>) -> Task<Void, Never> {
        guard let name = collection(named: text) else { return Task {} }
        let moved = rows.indices.filter { ids.contains(rows[$0].id) && rows[$0].trip.collection != name }
        guard !moved.isEmpty else { return Task {} }
        let movedIDs = moved.map { rows[$0].id }
        for index in moved {
            rows[index].trip.collection = name
        }
        return Task {
            do {
                for id in movedIDs {
                    try await store.setCollection(name, forTrip: id)
                }
            } catch {
                await saveFailed(error)
            }
        }
    }

    /// Whether `text` would do as a collection's name.
    func isCollectionName(_ text: String) -> Bool {
        SavedTrip.collectionName(text) != nil
    }

    /// Renames a collection. Another collection's name merges the two, and
    /// `nil` or a blank name takes the trips out of any collection: the
    /// trips themselves stay.
    @discardableResult
    func renameCollection(_ name: String, to text: String?) -> Task<Void, Never> {
        let newName = collection(named: text, besides: name)
        guard newName != name else { return Task {} }
        for index in rows.indices where rows[index].trip.collection == name {
            rows[index].trip.collection = newName
        }
        return Task {
            do {
                try await store.renameCollection(name, to: newName)
            } catch {
                await saveFailed(error)
            }
        }
    }

    // MARK: Deleting and reordering

    /// Removes rows of a section at once and saves in the background. The
    /// returned task finishes when the change is saved.
    @discardableResult
    func delete(at offsets: IndexSet, in section: TripSection) -> Task<Void, Never> {
        let ids = offsets.map { section.rows[$0].id }
        rows.removeAll { ids.contains($0.id) }
        return Task {
            do {
                for id in ids { try await store.remove(id: id) }
            } catch {
                await saveFailed(error)
            }
        }
    }

    /// Reorders the rows of a section at once and saves in the background.
    /// Same semantics as SwiftUI's `onMove`. The other sections' trips keep
    /// their places.
    @discardableResult
    func move(fromOffsets source: IndexSet, toOffset destination: Int, in section: TripSection) -> Task<Void, Never> {
        var moved = section.rows
        moved.move(fromOffsets: source, toOffset: destination)
        let slots = rows.indices.filter { rows[$0].trip.collection == section.name }
        for (slot, row) in zip(slots, moved) { rows[slot] = row }
        let order = rows.map(\.id)
        return Task {
            do {
                try await store.setOrder(order)
            } catch {
                await saveFailed(error)
            }
        }
    }

    private func saveFailed(_ error: any Error) async {
        errorMessage = error.localizedDescription
        await load()
    }
}
