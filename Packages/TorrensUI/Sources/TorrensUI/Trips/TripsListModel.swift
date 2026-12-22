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
    var mode: Mode

    var id: UUID { trip.id }

    static let unavailableSubtitle = "No longer in the timetable"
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
                return TripRow(trip: saved, isAvailable: false, subtitle: TripRow.unavailableSubtitle, mode: TripText.mode(for: saved))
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
            trip: trip, isAvailable: true, subtitle: TripText.routeSummary(filter: trip.routeFilter, routes: routes), mode: TripText.mode(for: trip))
    }

    /// Removes rows at once and saves in the background. The returned task
    /// finishes when the change is saved.
    @discardableResult
    func delete(at offsets: IndexSet) -> Task<Void, Never> {
        let ids = offsets.map { rows[$0].id }
        rows.remove(atOffsets: offsets)
        return Task {
            do {
                for id in ids { try await store.remove(id: id) }
            } catch {
                await saveFailed(error)
            }
        }
    }

    /// Reorders rows at once and saves in the background. Same semantics as
    /// SwiftUI's `onMove`.
    @discardableResult
    func move(fromOffsets source: IndexSet, toOffset destination: Int) -> Task<Void, Never> {
        rows.move(fromOffsets: source, toOffset: destination)
        return Task {
            do {
                try await store.move(fromOffsets: source, toOffset: destination)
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
