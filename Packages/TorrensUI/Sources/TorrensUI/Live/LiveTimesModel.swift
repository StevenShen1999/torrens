import Foundation
import Observation
import TorrensCore

/// One live time, beside the timetabled time it takes the place of.
struct LiveTime: Hashable, Sendable {
    var time: Date
    var scheduled: Date

    /// How late it is in whole minutes: negative when early, and 0 within 59
    /// seconds either way, which counts as on time.
    var minutesLate: Int { Int(time.timeIntervalSince(scheduled) / 60) }

    /// "On time", "2 min late" or "1 min early".
    var status: String { LiveText.status(minutesLate: minutesLate) }

    /// The status as VoiceOver should say it.
    var spokenStatus: String { LiveText.spokenStatus(minutesLate: minutesLate) }
}

/// What the live feed says about one ride. A ride under way has no live
/// departure any more: the feed only lists the stops still to come.
struct LiveRideTimes: Hashable, Sendable {
    /// When it leaves the stop you board at.
    var departure: LiveTime?
    /// When it reaches the stop you get off at.
    var arrival: LiveTime?
    /// The vehicle has passed the stop you board at: too late to catch it,
    /// even when the timetable says it has yet to leave.
    var hasLeft = false

    /// "Live · 2 min late", as `LiveText.line` words it.
    var line: String? { LiveText.line(departure: departure, arrival: arrival) }

    /// Whether it leaves or arrives a minute or more late.
    var isLate: Bool { (departure?.minutesLate ?? 0) > 0 || (arrival?.minutesLate ?? 0) > 0 }
}

/// Live times for the rides on a screen: asks the backend for the rides that
/// could be running, again and again while the screen is visible. The board
/// and the journey screen share it. Nothing here can fail a screen: without
/// an answer there are simply no live times.
@MainActor
@Observable
final class LiveTimesModel {
    /// The time between two requests.
    static let pollInterval: Duration = .seconds(30)
    /// Trip ids repeat every service day, so only a ride leaving within this
    /// long, or already on its way, is asked about. A ride further off would
    /// get the times of today's run of its trip id.
    static let lookAhead: TimeInterval = 90 * 60
    /// Times this old are dropped when the screen comes back, rather than
    /// shown until the next answer arrives.
    static let staleAge: TimeInterval = 2 * 60

    /// Live times by ride. A ride with none is missing.
    private(set) var times: [Departure: LiveRideTimes] = [:]
    /// What the feed lists for each trip that was asked about, by trip id:
    /// the stops the vehicle has still to reach, in the feed's order. For a
    /// screen that shows more of a trip than a ride's two ends.
    private(set) var stopTimes: [Int: [LiveStopTime]] = [:]
    /// The backend is on a newer timetable than the one installed. Asking has
    /// stopped; the screen says to update.
    private(set) var needsNewTimetable = false
    /// Goes up when asking may start again after it had stopped. A screen
    /// restarts `poll()` when this changes.
    private(set) var generation = 0

    private var timetable: any TimetableQuerying
    private let live: (any LiveQuerying)?
    private let now: @Sendable () -> Date
    private let pause: @Sendable (Duration) async throws -> Void

    private var rides: [Departure]
    private var feedVersion: Int?
    private var answeredAt: Date?
    private var askCount = 0
    private var pollers = 0
    private var isRetired = false

    /// - Parameters:
    ///   - rides: The rides on screen, when they are known from the start.
    ///   - timetable: Where the rides came from: its feed version goes with
    ///     every request.
    ///   - live: `nil` without a backend: nothing is asked, nothing shows.
    ///   - pause: Waits between two requests and throws when the wait is
    ///     cancelled. Tests pass their own, so they do not sleep.
    init(
        rides: [Departure] = [],
        timetable: any TimetableQuerying,
        live: (any LiveQuerying)?,
        now: @escaping @Sendable () -> Date,
        pause: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.rides = rides
        self.timetable = timetable
        self.live = live
        self.now = now
        self.pause = pause
    }

    /// The live times of a ride on screen, or `nil` when there are none.
    func times(for ride: Departure) -> LiveRideTimes? {
        times[ride]
    }

    /// Asks now and then every `pollInterval`, until the task it runs in is
    /// cancelled or the backend says the timetable is outdated. Returns at
    /// once without a backend. Run it while the screen is visible and the app
    /// is active.
    func poll() async {
        guard let live, canAsk else { return }
        pollers += 1
        defer { pollers -= 1 }
        // Back after a while away: what was known then is no longer live.
        if let answeredAt, now().timeIntervalSince(answeredAt) > Self.staleAge {
            forget()
        }
        while !Task.isCancelled {
            await refresh(from: live)
            guard canAsk else { return }
            do {
                try await pause(Self.pollInterval)
            } catch {
                return
            }
        }
    }

    /// Sets the rides on screen. When they differ from the ones before, asks
    /// again at once rather than at the next tick, provided the screen is
    /// being polled.
    func show(rides: [Departure]) async {
        guard rides != self.rides else { return }
        self.rides = rides
        let onScreen = Set(rides)
        times = times.filter { onScreen.contains($0.key) }
        let trips = Set(rides.map(\.tripID))
        stopTimes = stopTimes.filter { trips.contains($0.key) }
        await ask()
    }

    /// Asks now, outside the usual pace: for pull-to-refresh. Does nothing
    /// while the screen is not being polled.
    func ask() async {
        guard let live, canAsk, pollers > 0 else { return }
        await refresh(from: live)
    }

    /// Switches to a newly installed timetable. Trip ids differ between
    /// timetables, so the rides and their times are dropped until `show`
    /// brings the new ones, and asking may start again.
    func use(timetable: any TimetableQuerying) {
        self.timetable = timetable
        feedVersion = nil
        rides = []
        reset()
        generation += 1
    }

    /// The rides on screen are from a timetable that has been replaced and
    /// will not be loaded again: nothing more is asked or shown.
    func retire() {
        isRetired = true
        reset()
    }

    private var canAsk: Bool { !isRetired && !needsNewTimetable }

    private func reset() {
        // An answer still on its way is for the old state.
        askCount += 1
        forget()
        answeredAt = nil
        needsNewTimetable = false
    }

    private func forget() {
        times = [:]
        stopTimes = [:]
    }

    private func refresh(from live: any LiveQuerying) async {
        askCount += 1
        let token = askCount
        let asked = rides.filter { couldBeRunning($0, at: now()) }
        var tripIDs: [Int] = []
        for ride in asked where !tripIDs.contains(ride.tripID) { tripIDs.append(ride.tripID) }
        guard !tripIDs.isEmpty else {
            forget()
            return
        }
        do {
            let version = try await currentFeedVersion()
            let answer = try await live.predictions(feedVersion: version, tripIDs: tripIDs)
            // The rides or the timetable changed meanwhile: a newer request has this.
            guard token == askCount else { return }
            var found: [Departure: LiveRideTimes] = [:]
            for ride in asked {
                let (departure, arrival) = answer.times(for: ride)
                guard departure != nil || arrival != nil else { continue }
                found[ride] = LiveRideTimes(
                    departure: departure.map { LiveTime(time: $0, scheduled: ride.departure) },
                    arrival: arrival.map { LiveTime(time: $0, scheduled: ride.arrival) },
                    hasLeft: answer.hasLeft(ride))
            }
            times = found
            stopTimes = answer.trips.filter { tripIDs.contains($0.key) }
            answeredAt = now()
        } catch LiveError.outdatedTimetable {
            guard token == askCount else { return }
            forget()
            needsNewTimetable = true
        } catch {
            // Leaving the screen cancels the request: that is not a failure.
            guard token == askCount, !Task.isCancelled else { return }
            // One request that fails does not make the last answer wrong:
            // it stays until it is too old to call live.
            if let answeredAt, now().timeIntervalSince(answeredAt) <= Self.staleAge { return }
            forget()
        }
    }

    private func currentFeedVersion() async throws -> Int {
        if let feedVersion { return feedVersion }
        let version = try await timetable.info().feedVersion
        feedVersion = version
        return version
    }

    /// Whether the feed could have the ride's own run at `date`: it leaves
    /// within `lookAhead`, or has left and not arrived. A ride running late
    /// counts as on its way until the latest live time known for it.
    private func couldBeRunning(_ ride: Departure, at date: Date) -> Bool {
        let known = times[ride]
        let end = [ride.arrival, known?.departure?.time, known?.arrival?.time].compactMap { $0 }.max() ?? ride.arrival
        return ride.departure.timeIntervalSince(date) <= Self.lookAhead && date <= end
    }
}

/// Words for live times.
enum LiveText {
    /// What the screens say when the backend is on a newer timetable.
    static let outdatedNote = "Waiting for the new timetable to show live times"
    static let connectionAtRisk = "Connection at risk"

    /// "On time", "2 min late" or "1 min early".
    static func status(minutesLate: Int) -> String {
        switch minutesLate {
        case 0: "On time"
        case 1...: "\(minutesLate) min late"
        default: "\(-minutesLate) min early"
        }
    }

    /// "on time", "2 minutes late" or "1 minute early".
    static func spokenStatus(minutesLate: Int) -> String {
        let count = abs(minutesLate)
        let minutes = count == 1 ? "1 minute" : "\(count) minutes"
        switch minutesLate {
        case 0: return "on time"
        case 1...: return "\(minutes) late"
        default: return "\(minutes) early"
        }
    }

    /// The line under a journey's times: "Live · 2 min late". The arrival is
    /// named when it is the only live time ("Live · arrives 2 min late") or
    /// differs from the departure ("Live · 2 min late · arrives on time").
    /// `nil` without a live time.
    static func line(departure: LiveTime?, arrival: LiveTime?) -> String? {
        var parts = ["Live"]
        if let departure { parts.append(departure.status) }
        if let arrival, arrival.minutesLate != departure?.minutesLate {
            parts.append("arrives \(arrival.status.lowercased())")
        }
        return parts.count > 1 ? parts.joined(separator: " · ") : nil
    }

    /// A clock time for VoiceOver, marked when it is live: "10:17 am, live,
    /// 2 minutes late".
    static func spokenClock(_ scheduled: Date, live: LiveTime?, locale: Locale = .current) -> String {
        guard let live else { return TimeText.clock(scheduled, locale: locale) }
        return "\(TimeText.clock(live.time, locale: locale)), live, \(live.spokenStatus)"
    }
}
