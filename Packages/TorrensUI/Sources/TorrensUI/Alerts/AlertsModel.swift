import Foundation
import Observation
import TorrensCore

/// One alert as a row shows it.
struct AlertItem: Identifiable, Equatable, Sendable {
    /// The feed's id. It changes at every refresh, so it only tells rows of
    /// one answer apart: never store it.
    var id: String
    var title: String
    /// `nil` when the alert has no text beyond its title.
    var body: String?
    /// The effect and cause when the feed names them, e.g. "Detour ·
    /// Construction".
    var kind: String?
    /// What it is about, e.g. "Routes B1, HILL".
    var subject: String?
    /// When it applies, e.g. "Until today at 5:42 pm".
    var period: String
    /// A web page with more, when the alert has one.
    var link: URL?
}

/// The service alerts for some routes, stops and trips: fetching them, and
/// sorting them into those that apply now and those still to come. Does not
/// depend on a view, so another screen can use it for a count.
@MainActor
@Observable
final class AlertsModel {
    enum Phase: Equatable {
        case loading
        /// The app has no backend. Not a failure: there is nothing to retry.
        case notSetUp
        case loaded
        case failed
    }

    /// What a failed fetch says. `LiveError`'s own text is about live times.
    static let failureMessage = "Service alerts aren't available right now. Check your connection and try again."

    private(set) var phase: Phase
    /// Alerts that apply now.
    private(set) var active: [AlertItem] = []
    /// Alerts that start later.
    private(set) var upcoming: [AlertItem] = []

    private let scope: AlertScope
    private let live: (any LiveQuerying)?
    private let now: @Sendable () -> Date
    private let locale: Locale
    private var loadCount = 0

    init(scope: AlertScope, live: (any LiveQuerying)?, now: @escaping @Sendable () -> Date, locale: Locale = .current) {
        self.scope = scope
        self.live = live
        self.now = now
        self.locale = locale
        phase = live == nil ? .notSetUp : .loading
    }

    /// How many alerts apply now.
    var activeCount: Int { active.count }
    /// How many alerts there are to show, now or later.
    var count: Int { active.count + upcoming.count }

    /// Fetches the alerts. Keeps showing the current ones while it works.
    func load() async {
        guard let live else { return }
        loadCount += 1
        let token = loadCount
        do {
            let answer = try await live.alerts(routeIDs: scope.routeIDs, stopIDs: scope.stopIDs, tripIDs: scope.tripIDs)
            // A newer load started; let that one win.
            guard token == loadCount else { return }
            let current = now()
            let sorted = Self.sort(answer.alerts, now: current)
            active = sorted.active.map { item(for: $0, now: current) }
            upcoming = sorted.upcoming.map { item(for: $0, now: current) }
            phase = .loaded
        } catch {
            // Leaving the screen cancels the request: that is not a failure.
            guard token == loadCount, !Task.isCancelled else { return }
            active = []
            upcoming = []
            phase = .failed
        }
    }

    /// The "Try again" button: back to loading, then fetches.
    func retry() async {
        guard live != nil else { return }
        phase = .loading
        await load()
    }

    private func item(for alert: LiveAlert, now: Date) -> AlertItem {
        let header = AlertText.cleaned(alert.header)
        let description = AlertText.cleaned(alert.description)
        let link = alert.url.flatMap { url in ["http", "https"].contains(url.scheme?.lowercased() ?? "") ? url : nil }
        return AlertItem(
            id: alert.id,
            title: header ?? "Service alert",
            body: description == header ? nil : description,
            kind: AlertText.kind(effect: alert.effect, cause: alert.cause),
            subject: AlertText.subject(of: alert, scope: scope),
            period: AlertText.applies(alert, now: now, locale: locale),
            link: link
        )
    }

    /// Splits alerts into those that apply at `now` and those that start
    /// later, and drops the ones that have ended. The feed's order means
    /// nothing, so active alerts are put newest first (those with no start
    /// last) and upcoming ones soonest first, each then by header.
    nonisolated static func sort(_ alerts: [LiveAlert], now: Date) -> (active: [LiveAlert], upcoming: [LiveAlert]) {
        func ordered(_ alerts: [(alert: LiveAlert, key: Date)], newestFirst: Bool) -> [LiveAlert] {
            alerts.sorted { first, second in
                if first.key != second.key { return newestFirst ? first.key > second.key : first.key < second.key }
                return (first.alert.header ?? "").localizedStandardCompare(second.alert.header ?? "") == .orderedAscending
            }
            .map(\.alert)
        }
        var active: [(alert: LiveAlert, key: Date)] = []
        var upcoming: [(alert: LiveAlert, key: Date)] = []
        for alert in alerts {
            if alert.isActive(at: now) {
                active.append((alert, AlertText.currentPeriod(of: alert, now: now)?.start ?? .distantPast))
            } else if let next = AlertText.nextPeriod(of: alert, now: now), let start = next.start {
                upcoming.append((alert, start))
            }
        }
        return (ordered(active, newestFirst: true), ordered(upcoming, newestFirst: false))
    }
}

/// Text for alerts. Days and times are Adelaide's, whatever the device's own
/// time zone is.
enum AlertText {
    /// The text without surrounding white space and with one kind of line
    /// break. `nil` when nothing is left.
    static func cleaned(_ text: String?) -> String? {
        guard let text else { return nil }
        let result = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }

    /// The text with its blank lines taken out, so the few lines a row shows
    /// before "Show more" are not spent on the gaps between paragraphs.
    static func compact(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    /// A GTFS-Realtime effect name as a reader would say it. `nil` for a
    /// missing one and for the names that say nothing ("unknown_effect").
    static func effect(_ name: String?) -> String? {
        readable(name, silent: ["unknown_effect", "other_effect", "no_effect"])
    }

    /// A GTFS-Realtime cause name, likewise.
    static func cause(_ name: String?) -> String? {
        readable(name, silent: ["unknown_cause", "other_cause"])
    }

    private static func readable(_ name: String?, silent: Set<String>) -> String? {
        guard let name = name?.trimmingCharacters(in: .whitespaces).lowercased(), !name.isEmpty, !silent.contains(name) else { return nil }
        let words = name.replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    /// "Detour · Construction", or whichever of the two the alert has.
    static func kind(effect: String?, cause: String?) -> String? {
        let parts = [self.effect(effect), self.cause(cause)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// What the alert is about. Routes are named by their GTFS route id, the
    /// ones in `scope` first, and at most `limit` of them.
    static func subject(of alert: LiveAlert, scope: AlertScope, limit: Int = 6) -> String? {
        if alert.isNetworkWide { return "All services" }
        var ids: [String] = []
        for id in alert.routeIDs where !ids.contains(id) { ids.append(id) }
        guard !ids.isEmpty else {
            if !Set(alert.tripIDs).isDisjoint(with: scope.tripIDs) { return "This service" }
            if !Set(alert.stopIDs).isDisjoint(with: scope.stopIDs) { return "Stops on this trip" }
            return nil
        }
        func inOrder(_ ids: [String]) -> [String] {
            ids.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }
        let ordered = inOrder(ids.filter(scope.routeIDs.contains)) + inOrder(ids.filter { !scope.routeIDs.contains($0) })
        let shown = ordered.prefix(max(limit, 1))
        var text = (ordered.count == 1 ? "Route " : "Routes ") + shown.joined(separator: ", ")
        if ordered.count > shown.count {
            text += " and \(ordered.count - shown.count) more"
        }
        return text
    }

    /// The period the alert is in at `now`: of several, the one that ends
    /// last. `nil` when it is in none, or has no periods at all.
    static func currentPeriod(of alert: LiveAlert, now: Date) -> LiveAlert.Period? {
        alert.periods
            .filter { ($0.start ?? .distantPast) <= now && now <= ($0.end ?? .distantFuture) }
            .max { ($0.end ?? .distantFuture) < ($1.end ?? .distantFuture) }
    }

    /// The first period that starts after `now`.
    static func nextPeriod(of alert: LiveAlert, now: Date) -> LiveAlert.Period? {
        alert.periods
            .filter { ($0.start ?? .distantPast) > now }
            .min { ($0.start ?? .distantPast) < ($1.start ?? .distantPast) }
    }

    /// When the alert applies: the period it is in, or else the next one,
    /// with a count of the periods after it.
    static func applies(_ alert: LiveAlert, now: Date, locale: Locale = .current) -> String {
        guard let period = currentPeriod(of: alert, now: now) ?? nextPeriod(of: alert, now: now) else {
            return "Until further notice"
        }
        let text = describe(period, now: now, locale: locale)
        let reference = max(period.start ?? .distantPast, now)
        let later = alert.periods.filter { ($0.start ?? .distantPast) > reference }.count
        switch later {
        case 0: return text
        case 1: return "\(text), and 1 later period"
        default: return "\(text), and \(later) later periods"
        }
    }

    /// One period, said from `now`: "Until today at 5:42 pm", "Since Mon 4
    /// Jan at 9:00 am", "From tomorrow at 9:00 am", "Fri 8 Jan, 9:00 am to
    /// 5:00 pm".
    static func describe(_ period: LiveAlert.Period, now: Date, locale: Locale = .current) -> String {
        let hasStarted = (period.start ?? .distantPast) <= now
        switch (period.start, period.end) {
        case (nil, nil):
            return "Until further notice"
        case (let start?, nil):
            return "\(hasStarted ? "Since" : "From") \(moment(start, now: now, locale: locale))"
        case (nil, let end?):
            return "Until \(moment(end, now: now, locale: locale))"
        case (let start?, let end?):
            if hasStarted { return "Until \(moment(end, now: now, locale: locale))" }
            let text: String
            if AdelaideCalendar.serviceDate(for: start) == AdelaideCalendar.serviceDate(for: end) {
                text = "\(day(start, now: now, locale: locale)), \(TimeText.clock(start, locale: locale)) to \(TimeText.clock(end, locale: locale))"
            } else {
                text = "\(moment(start, now: now, locale: locale)) to \(moment(end, now: now, locale: locale))"
            }
            return text.prefix(1).uppercased() + text.dropFirst()
        }
    }

    /// A day and time, e.g. "today at 5:42 pm" or "Mon 4 Jan at 9:00 am".
    static func moment(_ date: Date, now: Date, locale: Locale = .current) -> String {
        "\(day(date, now: now, locale: locale)) at \(TimeText.clock(date, locale: locale))"
    }

    /// The Adelaide calendar day of `date` as seen from `now`: "yesterday",
    /// "today", "tomorrow", else the weekday and date, with the year when it
    /// is not this year.
    static func day(_ date: Date, now: Date, locale: Locale = .current) -> String {
        let today = AdelaideCalendar.serviceDate(for: now)
        let day = AdelaideCalendar.serviceDate(for: date)
        if day == today { return "today" }
        if day == AdelaideCalendar.adding(days: 1, to: today) { return "tomorrow" }
        if day == AdelaideCalendar.adding(days: -1, to: today) { return "yesterday" }
        if day.year != today.year { return TimeText.day(day, locale: locale) }
        let style = Date.FormatStyle(locale: locale, calendar: AdelaideCalendar.calendar, timeZone: AdelaideCalendar.timeZone)
        return date.formatted(style.weekday(.abbreviated).day().month(.abbreviated))
    }
}
