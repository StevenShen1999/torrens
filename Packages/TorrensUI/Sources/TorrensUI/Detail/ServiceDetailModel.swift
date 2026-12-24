import Foundation
import Observation
import TorrensCore

/// Where a stop sits relative to the part of the service the user rides.
enum CallRole: Equatable, Sendable {
    /// Before the boarding stop: dimmed.
    case before
    case board
    /// Between boarding and alighting.
    case onboard
    case alight
    /// After the alighting stop: dimmed.
    case after
}

/// One stop of the service as the detail screen shows it.
struct CallRow: Identifiable, Equatable {
    var call: StopCall
    var role: CallRole
    /// The timetable time to show: arrival where the user gets off and at
    /// the last stop, departure everywhere else.
    var time: Date
    /// When the vehicle is now expected to arrive here, beside the timetable
    /// time it is compared with. `nil` without a live time for this stop.
    var live: LiveTime?
    /// The vehicle has been here already: the stop comes before the first
    /// one the live feed still lists.
    var isPassed = false

    var id: Int { call.sequence }

    /// The time the row shows: the expected arrival when there is one.
    var shownTime: Date { live?.time ?? time }

    /// The timetable time to keep beside the expected arrival: only when
    /// the two differ by a minute or more.
    var replacedTime: Date? {
        guard let live, live.minutesLate != 0 else { return nil }
        return live.scheduled
    }

    /// "Board here" or "Get off here" on the two stops of the user's ride.
    var roleLabel: String? {
        switch role {
        case .board: "Board here"
        case .alight: "Get off here"
        case .before, .onboard, .after: nil
        }
    }

    /// The row as VoiceOver should say it. A live time is said as such with
    /// how late it is, then the timetable time it took the place of.
    func spoken(locale: Locale = .current) -> String {
        var parts = [call.stop.name, LiveText.spokenClock(time, live: live, locale: locale)]
        if let replacedTime { parts.append("timetable \(TimeText.clock(replacedTime, locale: locale))") }
        if let roleLabel { parts.append(roleLabel) }
        if role == .board || role == .alight, let description = TripText.stopDescription(call.stop) { parts.append(description) }
        switch role {
        case .before: parts.append("before you board")
        case .after: parts.append("after you get off")
        case .board, .onboard, .alight: break
        }
        if isPassed { parts.append("passed") }
        return parts.joined(separator: ", ")
    }
}

/// Every stop of one service, with the user's part of it marked and, while
/// the service is running, when it is now expected at each stop ahead.
@MainActor
@Observable
final class ServiceDetailModel {
    enum Phase: Equatable {
        case loading
        case loaded
        case failed(message: String)
    }

    let departure: Departure
    private(set) var phase: Phase = .loading
    /// Live times for this service. `nil` shows the timetable alone.
    let liveTimes: LiveTimesModel?

    /// The stops as the timetable has them.
    private var timetabled: [CallRow] = []
    private let timetable: any TimetableQuerying

    init(departure: Departure, timetable: any TimetableQuerying, liveTimes: LiveTimesModel? = nil) {
        self.departure = departure
        self.timetable = timetable
        self.liveTimes = liveTimes
    }

    /// Every stop in order. With live data, the stops ahead carry their
    /// expected arrival and the ones behind the vehicle are marked passed.
    var rows: [CallRow] {
        guard let stopTimes = liveTimes?.stopTimes[departure.tripID] else { return timetabled }
        return Self.rows(timetabled, live: LiveTripTimes(stopTimes: stopTimes, calls: timetabled.map(\.call)))
    }

    /// How the service is running at the next stop it is expected at:
    /// "Live · 3 min late". `nil` without live data.
    var liveLine: String? {
        LiveText.line(departure: nextLive, arrival: nil)
    }

    /// Whether the service is a minute or more late at its next stop.
    var isLate: Bool { (nextLive?.minutesLate ?? 0) > 0 }

    private var nextLive: LiveTime? {
        rows.first { $0.live != nil }?.live
    }

    /// The stop the screen opens at, as a `CallRow.id`: where the user
    /// boards, or, once the vehicle has left there, the stop it reaches next
    /// while the user is riding. `nil` before the stops are loaded.
    var focusRow: Int? {
        let rows = rows
        guard let board = rows.firstIndex(where: { $0.role == .board }) else { return nil }
        var focus = board
        if rows[board].isPassed, let next = rows.firstIndex(where: { !$0.isPassed }), next > board {
            focus = min(next, rows.firstIndex { $0.role == .alight } ?? next)
        }
        return rows[focus].id
    }

    /// The row to bring to the top of the screen: `focusRow`. `nil` when
    /// that is the service's first stop, which is in view as the screen
    /// opens, under the service's name.
    var scrollTarget: Int? {
        guard let focusRow, focusRow != rows.first?.id else { return nil }
        return focusRow
    }

    /// What decides how tall each row is: 0 for a timetable time alone, 1
    /// with a live time, 2 when the timetable time is kept beside it. When
    /// live times arrive the rows above the user's stop grow, so the screen
    /// has to find the stop again.
    var rowShapes: [Int] {
        rows.map { $0.live == nil ? 0 : ($0.replacedTime == nil ? 1 : 2) }
    }

    /// The backend is on a newer timetable than the service's: the screen
    /// says to update.
    var needsNewTimetable: Bool { liveTimes?.needsNewTimetable ?? false }

    func load() async {
        do {
            let calls = try await timetable.calls(tripID: departure.tripID, serviceDate: departure.serviceDate)
            timetabled = Self.rows(for: calls, departure: departure)
            phase = .loaded
        } catch {
            timetabled = []
            phase = .failed(message: error.localizedDescription)
        }
        // The stops never wait for live data: they are on screen by now.
        await liveTimes?.show(rides: Self.wholeTrip(of: departure, calls: timetabled.map(\.call)).map { [$0] } ?? [])
    }

    /// The service from its first stop to its last, as one ride: what the
    /// live model is asked about. It then asks only while this run could be
    /// the one happening now, from 90 minutes before the first stop until
    /// the last. `nil` for a service with fewer than two stops.
    static func wholeTrip(of departure: Departure, calls: [StopCall]) -> Departure? {
        guard let first = calls.first, let last = calls.last, calls.count > 1 else { return nil }
        var trip = departure
        trip.departure = first.departure
        trip.arrival = last.arrival
        trip.boardStop = first.stop
        trip.alightStop = last.stop
        trip.boardSequence = first.sequence
        trip.alightSequence = last.sequence
        return trip
    }

    /// Works live times into the rows. An expected arrival is compared with
    /// the stop's timetabled arrival; where the user boards it stands for the
    /// departure, as on the journey screen. Stops before the first one with
    /// a live time are passed.
    static func rows(_ rows: [CallRow], live: LiveTripTimes) -> [CallRow] {
        guard let next = rows.firstIndex(where: { live.expected[$0.call.sequence] != nil }) else { return rows }
        return rows.enumerated().map { index, row in
            var row = row
            row.isPassed = index < next
            if let expected = live.expected[row.call.sequence] {
                // The feed says when the vehicle arrives. Where you board,
                // the row shows when it leaves: as late as it arrives, so a
                // vehicle that waits at the stop is not read as early.
                let wait = row.role == .board ? row.call.departure.timeIntervalSince(row.call.arrival) : 0
                row.live = LiveTime(time: expected.addingTimeInterval(wait), scheduled: row.call.arrival.addingTimeInterval(wait))
            }
            return row
        }
    }

    /// Marks the boarding and alighting stops. A service can call at the same
    /// stop twice (a loop), so the call whose time matches the departure is
    /// preferred over the first call at that stop.
    static func rows(for calls: [StopCall], departure: Departure) -> [CallRow] {
        let board =
            calls.firstIndex { $0.stop.id == departure.boardStop.id && $0.departure == departure.departure }
            ?? calls.firstIndex { $0.stop.id == departure.boardStop.id }
        let afterBoard = calls.indices.filter { $0 > (board ?? -1) }
        let alight =
            afterBoard.first { calls[$0].stop.id == departure.alightStop.id && calls[$0].arrival == departure.arrival }
            ?? afterBoard.first { calls[$0].stop.id == departure.alightStop.id }

        return calls.enumerated().map { index, call in
            let role: CallRole
            if index == board {
                role = .board
            } else if index == alight {
                role = .alight
            } else if let board, index < board {
                role = .before
            } else if let alight, index > alight {
                role = .after
            } else {
                role = .onboard
            }
            let showsArrival = role == .alight || index == calls.count - 1
            return CallRow(call: call, role: role, time: showsArrival ? call.arrival : call.departure)
        }
    }
}
