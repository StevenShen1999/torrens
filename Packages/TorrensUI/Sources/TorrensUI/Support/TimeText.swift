import Foundation
import TorrensCore

/// Text for times and days. Everything is shown in Adelaide time, whatever
/// the device's own time zone is.
enum TimeText {
    private static func style(_ locale: Locale) -> Date.FormatStyle {
        Date.FormatStyle(locale: locale, calendar: AdelaideCalendar.calendar, timeZone: AdelaideCalendar.timeZone)
    }

    /// A time of day, e.g. "5:42 pm".
    static func clock(_ date: Date, locale: Locale = .current) -> String {
        date.formatted(style(locale).hour().minute())
    }

    /// A calendar day, e.g. "30 Apr 2027".
    static func day(_ day: ServiceDate, locale: Locale = .current) -> String {
        let noon = AdelaideCalendar.date(on: day, secondsIntoServiceDay: 12 * 3600)
        return noon.formatted(style(locale).day().month(.abbreviated).year())
    }

    /// The day a service runs, e.g. "Monday 21 December".
    static func weekdayAndDay(_ date: Date, locale: Locale = .current) -> String {
        date.formatted(style(locale).weekday(.wide).day().month(.wide))
    }

    /// How long until `departure`: "Now" under a minute (or already gone),
    /// whole minutes rounded down up to two hours ("in 3 min", "in 1 h 5 min"),
    /// and the clock time once it is more than two hours away. The "in" says
    /// it counts down to leaving, beside a journey's length in the same units.
    static func countdown(to departure: Date, now: Date, locale: Locale = .current) -> String {
        let seconds = departure.timeIntervalSince(now)
        if seconds < 60 { return "Now" }
        if seconds > 2 * 3600 { return clock(departure, locale: locale) }
        let minutes = Int(seconds / 60)
        if minutes < 60 { return "in \(minutes) min" }
        let hours = minutes / 60
        let rest = minutes % 60
        return rest == 0 ? "in \(hours) h" : "in \(hours) h \(rest) min"
    }

    /// The countdown as VoiceOver should say it: "now", "in 3 minutes",
    /// "in 1 hour 5 minutes", "at 5:42 pm".
    static func spokenCountdown(to departure: Date, now: Date, locale: Locale = .current) -> String {
        let seconds = departure.timeIntervalSince(now)
        if seconds < 60 { return "now" }
        if seconds > 2 * 3600 { return "at \(clock(departure, locale: locale))" }
        let minutes = Int(seconds / 60)
        let hours = minutes / 60
        let rest = minutes % 60
        var parts: [String] = []
        if hours > 0 { parts.append(hours == 1 ? "1 hour" : "\(hours) hours") }
        if rest > 0 { parts.append(rest == 1 ? "1 minute" : "\(rest) minutes") }
        return "in " + parts.joined(separator: " ")
    }

    /// The heading for departures on a later day than `now`: "Tomorrow", then
    /// the weekday, then the weekday with its date from a week out. `nil` for
    /// today. Days are Adelaide calendar days of the departure time itself, so
    /// a 00:20 train is "Tomorrow" at 23:50 even though it belongs to today's
    /// service day.
    static func dayHeader(for departure: Date, now: Date, locale: Locale = .current) -> String? {
        let today = AdelaideCalendar.serviceDate(for: now)
        let day = AdelaideCalendar.serviceDate(for: departure)
        guard day > today else { return nil }
        if day == AdelaideCalendar.adding(days: 1, to: today) { return "Tomorrow" }
        if day <= AdelaideCalendar.adding(days: 6, to: today) { return departure.formatted(style(locale).weekday(.wide)) }
        return weekdayAndDay(departure, locale: locale)
    }

    /// A length of time in whole minutes: "3 min", "1 h", "1 h 5 min", and
    /// "under 1 min" when it rounds to nothing. Waits round down, so nobody
    /// is promised time they do not have; walks and whole journeys round up.
    static func duration(_ seconds: TimeInterval, rounding rule: FloatingPointRoundingRule = .down) -> String {
        let minutes = wholeMinutes(seconds, rounding: rule)
        if minutes == 0 { return "under 1 min" }
        if minutes < 60 { return "\(minutes) min" }
        let rest = minutes % 60
        return rest == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(rest) min"
    }

    /// The seconds between two times as their clocks show them, each cut to
    /// its minute: 10:15 to 10:35 is twenty minutes, whatever the seconds.
    /// For a length shown beside the two clock times it is the length of.
    static func secondsShown(from start: Date, to end: Date) -> TimeInterval {
        func minute(_ date: Date) -> TimeInterval { (date.timeIntervalSinceReferenceDate / 60).rounded(.down) * 60 }
        return max(minute(end) - minute(start), 0)
    }

    /// The duration as VoiceOver should say it: "3 minutes", "1 hour 5
    /// minutes", "under 1 minute".
    static func spokenDuration(_ seconds: TimeInterval, rounding rule: FloatingPointRoundingRule = .down) -> String {
        let minutes = wholeMinutes(seconds, rounding: rule)
        if minutes == 0 { return "under 1 minute" }
        let hours = minutes / 60
        let rest = minutes % 60
        var parts: [String] = []
        if hours > 0 { parts.append(hours == 1 ? "1 hour" : "\(hours) hours") }
        if rest > 0 { parts.append(rest == 1 ? "1 minute" : "\(rest) minutes") }
        return parts.joined(separator: " ")
    }

    private static func wholeMinutes(_ seconds: TimeInterval, rounding rule: FloatingPointRoundingRule) -> Int {
        Int((max(seconds, 0) / 60).rounded(rule))
    }

    /// A download size, e.g. "2.4 MB".
    static func size(bytes: Int, locale: Locale = .current) -> String {
        Int64(bytes).formatted(.byteCount(style: .file).locale(locale))
    }
}
