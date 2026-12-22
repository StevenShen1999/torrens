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
    /// whole minutes rounded down up to two hours ("3 min", "1 h 5 min"), and
    /// the clock time once it is more than two hours away.
    static func countdown(to departure: Date, now: Date, locale: Locale = .current) -> String {
        let seconds = departure.timeIntervalSince(now)
        if seconds < 60 { return "Now" }
        if seconds > 2 * 3600 { return clock(departure, locale: locale) }
        let minutes = Int(seconds / 60)
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60
        let rest = minutes % 60
        return rest == 0 ? "\(hours) h" : "\(hours) h \(rest) min"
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

    /// A download size, e.g. "2.4 MB".
    static func size(bytes: Int, locale: Locale = .current) -> String {
        Int64(bytes).formatted(.byteCount(style: .file).locale(locale))
    }
}
