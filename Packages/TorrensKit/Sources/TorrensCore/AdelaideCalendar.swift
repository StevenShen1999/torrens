import Foundation

/// A calendar day in Adelaide. Timetables are defined per service day.
public struct ServiceDate: Hashable, Codable, Comparable, Sendable, CustomStringConvertible {
    public var year: Int
    public var month: Int
    public var day: Int

    public init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    /// From the integer form used in the bundle, e.g. `20270126`.
    public init(yyyymmdd: Int) {
        self.init(year: yyyymmdd / 10000, month: yyyymmdd / 100 % 100, day: yyyymmdd % 100)
    }

    public var yyyymmdd: Int { year * 10000 + month * 100 + day }

    public static func < (lhs: ServiceDate, rhs: ServiceDate) -> Bool { lhs.yyyymmdd < rhs.yyyymmdd }

    public var description: String { String(format: "%04d-%02d-%02d", year, month, day) }
}

/// All timetable arithmetic happens in Adelaide time, whatever the device's
/// own time zone is.
public enum AdelaideCalendar {
    public static let timeZone = TimeZone(identifier: "Australia/Adelaide")!

    public static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }()

    /// The calendar day in Adelaide that contains `date`.
    public static func serviceDate(for date: Date) -> ServiceDate {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return ServiceDate(year: parts.year!, month: parts.month!, day: parts.day!)
    }

    /// The moment a timetable time refers to. GTFS measures times from "noon
    /// minus 12 hours" of the service day, which keeps 08:00 at 08:00 on the
    /// days daylight saving starts or ends. `seconds` can exceed 86 400.
    public static func date(on day: ServiceDate, secondsIntoServiceDay seconds: Int) -> Date {
        let noon = calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day, hour: 12))!
        return noon.addingTimeInterval(TimeInterval(seconds - 12 * 3600))
    }

    /// The inverse of `date(on:secondsIntoServiceDay:)`, rounded down to a
    /// whole second. Negative before the service day starts.
    public static func secondsIntoServiceDay(of date: Date, on day: ServiceDate) -> Int {
        Int(date.timeIntervalSince(self.date(on: day, secondsIntoServiceDay: 0)).rounded(.down))
    }

    /// 0 for Monday through 6 for Sunday, matching the bits of `service.days`.
    public static func weekdayIndex(of day: ServiceDate) -> Int {
        let noon = date(on: day, secondsIntoServiceDay: 12 * 3600)
        return (calendar.component(.weekday, from: noon) + 5) % 7
    }

    public static func adding(days: Int, to day: ServiceDate) -> ServiceDate {
        let noon = date(on: day, secondsIntoServiceDay: 12 * 3600)
        return serviceDate(for: calendar.date(byAdding: .day, value: days, to: noon)!)
    }
}
