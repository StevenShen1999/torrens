import Foundation
import Observation
import TorrensCore

/// How many service alerts apply to the routes on a screen, now and later,
/// for a button that opens the alerts screen. Counts with `AlertsModel`, so
/// the numbers are the alerts that screen lists as active and as upcoming.
/// Without a backend, on a failure and with no alerts both are 0 and the
/// button stays away.
@MainActor
@Observable
final class AlertCountModel {
    /// The time between two requests. Alerts change far less often than
    /// live times.
    static let pollInterval: Duration = .seconds(5 * 60)

    /// The alerts that apply now to the routes in `scope`.
    private(set) var count = 0
    /// The alerts for those routes that start later: a stop closure next
    /// week is worth knowing about today.
    private(set) var upcoming = 0
    /// `true` when the alerts screen has something to show.
    var hasAny: Bool { count + upcoming > 0 }
    /// What `count` was counted for: the alerts screen opens with it.
    private(set) var scope = AlertScope()

    private let live: (any LiveQuerying)?
    private let now: @Sendable () -> Date
    private let pause: @Sendable (Duration) async throws -> Void

    private var routeIDs: [String] = []
    private var askCount = 0
    private var pollers = 0

    /// - Parameters:
    ///   - live: `nil` without a backend: nothing is asked.
    ///   - pause: Waits between two requests and throws when the wait is
    ///     cancelled. Tests pass their own, so they do not sleep.
    init(
        live: (any LiveQuerying)?,
        now: @escaping @Sendable () -> Date,
        pause: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.live = live
        self.now = now
        self.pause = pause
    }

    /// Counts now and then every `pollInterval`, until the task it runs in
    /// is cancelled. Returns at once without a backend. Run it while the
    /// screen is visible and the app is active.
    func poll() async {
        guard let live else { return }
        pollers += 1
        defer { pollers -= 1 }
        while !Task.isCancelled {
            await refresh(from: live)
            do {
                try await pause(Self.pollInterval)
            } catch {
                return
            }
        }
    }

    /// Sets the routes on screen, as GTFS route ids in any order. When they
    /// differ from the ones before, counts again at once, provided the
    /// screen is being polled.
    func show(routeIDs: [String]) async {
        let ids = Array(Set(routeIDs)).sorted()
        guard ids != self.routeIDs else { return }
        self.routeIDs = ids
        if ids.isEmpty {
            // Nothing on screen: nothing to count, and an answer on its way is void.
            askCount += 1
            count = 0
            upcoming = 0
            scope = AlertScope()
        }
        await ask()
    }

    /// Counts now, outside the usual pace: for pull-to-refresh. Does nothing
    /// while the screen is not being polled.
    func ask() async {
        guard let live, pollers > 0 else { return }
        await refresh(from: live)
    }

    private func refresh(from live: any LiveQuerying) async {
        guard !routeIDs.isEmpty else { return }
        askCount += 1
        let token = askCount
        let asked = AlertScope(routeIDs: routeIDs)
        let alerts = AlertsModel(scope: asked, live: live, now: now)
        await alerts.load()
        // The routes changed meanwhile, or the screen went away mid-request.
        guard token == askCount, alerts.phase == .loaded || alerts.phase == .failed else { return }
        // A failure counts as no alerts: the button is hidden, not broken.
        count = alerts.phase == .loaded ? alerts.activeCount : 0
        upcoming = alerts.phase == .loaded ? alerts.upcoming.count : 0
        scope = asked
    }
}
