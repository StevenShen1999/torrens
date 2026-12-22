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
    /// The time to show: arrival where the user gets off and at the last
    /// stop, departure everywhere else.
    var time: Date

    var id: Int { call.sequence }
}

/// Every stop of one service, with the user's part of it marked.
@MainActor
@Observable
final class ServiceDetailModel {
    enum Phase: Equatable {
        case loading
        case loaded
        case failed(message: String)
    }

    let departure: Departure
    private(set) var rows: [CallRow] = []
    private(set) var phase: Phase = .loading

    private let timetable: any TimetableQuerying

    init(departure: Departure, timetable: any TimetableQuerying) {
        self.departure = departure
        self.timetable = timetable
    }

    func load() async {
        do {
            let calls = try await timetable.calls(tripID: departure.tripID, serviceDate: departure.serviceDate)
            rows = Self.rows(for: calls, departure: departure)
            phase = .loaded
        } catch {
            rows = []
            phase = .failed(message: error.localizedDescription)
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
