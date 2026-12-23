import Foundation
import TorrensCore

@testable import TorrensUI

/// Stands in for the wait between two requests for vehicles: records how long
/// each wait was meant to be and holds the poll there until the test lets it
/// go on, so no test sleeps for 15 seconds.
actor PollGate {
    private(set) var waits: [Duration] = []
    private var waiter: CheckedContinuation<Void, Never>?
    private var credits = 0
    private var isStopped = false

    private func wait(_ duration: Duration) async throws {
        waits.append(duration)
        if credits > 0 {
            credits -= 1
        } else {
            await withCheckedContinuation { waiter = $0 }
        }
        if isStopped { throw CancellationError() }
    }

    /// Ends the current wait, or the next one if none has started.
    func tick() {
        if let waiter {
            self.waiter = nil
            waiter.resume()
        } else {
            credits += 1
        }
    }

    /// Ends the wait the way a cancelled sleep does: by throwing.
    func stop() {
        isStopped = true
        tick()
    }

    /// The closure the map model takes.
    nonisolated var pause: @Sendable (Duration) async throws -> Void {
        { try await self.wait($0) }
    }
}

/// Live data that answers each request with the next step of a script. The
/// last step repeats.
actor ScriptedLive: LiveQuerying {
    enum Step: Sendable {
        case vehicles([LiveVehicle])
        case alerts([LiveAlert])
        case failure(LiveError)
    }

    private var steps: [Step]
    private(set) var vehicleRequests: [[Int]] = []
    private(set) var feedVersions: [Int] = []
    private(set) var alertRequests = 0

    init(_ steps: [Step]) {
        self.steps = steps
    }

    private func next() -> Step? {
        steps.count > 1 ? steps.removeFirst() : steps.first
    }

    func predictions(feedVersion: Int, tripIDs: [Int]) async throws -> LivePredictions {
        LivePredictions(asOf: .distantPast, trips: [:])
    }

    func vehicles(feedVersion: Int, tripIDs: [Int], routeIDs: [String]) async throws -> LiveVehicles {
        vehicleRequests.append(tripIDs)
        feedVersions.append(feedVersion)
        switch next() {
        case .vehicles(let vehicles): return LiveVehicles(asOf: .distantPast, vehicles: vehicles)
        case .failure(let error): throw error
        default: return LiveVehicles(asOf: .distantPast, vehicles: [])
        }
    }

    func alerts(routeIDs: [String], stopIDs: [Int], tripIDs: [Int]) async throws -> LiveAlerts {
        alertRequests += 1
        switch next() {
        case .alerts(let alerts): return LiveAlerts(asOf: .distantPast, alerts: alerts)
        case .failure(let error): throw error
        default: return LiveAlerts(asOf: .distantPast, alerts: [])
        }
    }
}

/// Location access a test sets by hand, with a count of how often the user
/// would have been asked.
@MainActor
final class FakeLocationAuthority: LocationAuthority {
    var access: LocationAccess
    var onChange: (@MainActor (LocationAccess) -> Void)?
    private(set) var requests = 0

    init(_ access: LocationAccess = .denied) {
        self.access = access
    }

    func requestWhenInUse() {
        requests += 1
    }

    /// The user's answer to the prompt, or a change made in Settings.
    func answer(_ access: LocationAccess) {
        self.access = access
        onChange?(access)
    }
}

/// Waits for work on other tasks (a poll, a request to a fake) to get there.
@MainActor
func settled(_ condition: @MainActor () async -> Bool) async -> Bool {
    for _ in 0..<400 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

/// The preview timetable's first journey between two of its places.
func previewJourney(from origin: Place, to destination: Place, after: Date) async throws -> Journey {
    let found = try await PreviewTimetable().journeys(from: origin, to: destination, options: JourneyOptions(), after: after, limit: 1)
    guard let journey = found.first else { throw TorrensError.notImplemented }
    return journey
}

/// Where a preview place is.
func position(_ place: Place) -> Coordinate {
    PreviewTimetable.positions[place.id]!
}
