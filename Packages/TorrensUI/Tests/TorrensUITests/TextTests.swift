import Foundation
import Testing
import TorrensCore
import UIKit

@testable import TorrensUI

@Suite struct CountdownTests {
    private let leaves = adelaide(2027, 1, 5, 17, 42)

    private func text(secondsBefore seconds: TimeInterval) -> String {
        TimeText.countdown(to: leaves, now: leaves.addingTimeInterval(-seconds), locale: australia)
    }

    @Test func nowUnderOneMinuteAndOnceGone() {
        #expect(text(secondsBefore: 59) == "Now")
        #expect(text(secondsBefore: 0) == "Now")
        #expect(text(secondsBefore: -30) == "Now")
    }

    @Test func minutesRoundDown() {
        #expect(text(secondsBefore: 60) == "in 1 min")
        #expect(text(secondsBefore: 3 * 60) == "in 3 min")
        #expect(text(secondsBefore: 3 * 60 + 59) == "in 3 min")
        #expect(text(secondsBefore: 59 * 60 + 59) == "in 59 min")
    }

    @Test func hoursAndMinutesUpToTwoHours() {
        #expect(text(secondsBefore: 60 * 60) == "in 1 h")
        #expect(text(secondsBefore: 65 * 60) == "in 1 h 5 min")
        #expect(text(secondsBefore: 119 * 60 + 59) == "in 1 h 59 min")
        #expect(text(secondsBefore: 120 * 60) == "in 2 h")
    }

    @Test func clockTimeOnceMoreThanTwoHoursAway() {
        let clock = text(secondsBefore: 120 * 60 + 1)
        #expect(clock == TimeText.clock(leaves, locale: australia))
        #expect(clock.hasPrefix("5:42"))
        #expect(clock.lowercased().hasSuffix("pm"))
        #expect(text(secondsBefore: 9 * 3600) == clock)
    }

    @Test func spokenForm() {
        func spoken(_ seconds: TimeInterval) -> String {
            TimeText.spokenCountdown(to: leaves, now: leaves.addingTimeInterval(-seconds), locale: australia)
        }
        #expect(spoken(20) == "now")
        #expect(spoken(60) == "in 1 minute")
        #expect(spoken(3 * 60 + 10) == "in 3 minutes")
        #expect(spoken(60 * 60) == "in 1 hour")
        #expect(spoken(65 * 60) == "in 1 hour 5 minutes")
        #expect(spoken(120 * 60) == "in 2 hours")
        #expect(spoken(3 * 3600) == "at \(TimeText.clock(leaves, locale: australia))")
    }
}

@Suite struct DayHeaderTests {
    // Tuesday 5 January 2027.
    private let now = adelaide(2027, 1, 5, 9, 0)

    private func header(_ departure: Date, now: Date? = nil) -> String? {
        TimeText.dayHeader(for: departure, now: now ?? self.now, locale: australia)
    }

    @Test func todayHasNoHeader() {
        #expect(header(adelaide(2027, 1, 5, 9, 0)) == nil)
        #expect(header(adelaide(2027, 1, 5, 23, 59)) == nil)
    }

    @Test func tomorrowThenWeekday() {
        #expect(header(adelaide(2027, 1, 6, 0, 0)) == "Tomorrow")
        #expect(header(adelaide(2027, 1, 6, 23, 59)) == "Tomorrow")
        #expect(header(adelaide(2027, 1, 7, 6, 0)) == "Thursday")
        #expect(header(adelaide(2027, 1, 11, 6, 0)) == "Monday")
    }

    @Test func weekdayWithDateFromAWeekOut() throws {
        let text = try #require(header(adelaide(2027, 1, 12, 6, 0)))
        #expect(text.contains("Tuesday"))
        #expect(text.contains("12"))
        #expect(text.contains("January"))
    }

    @Test func departureAfterMidnightIsTomorrowUntilMidnightPasses() {
        // A 00:20 train belongs to the 5th's service day but leaves on the 6th.
        let train = adelaide(2027, 1, 6, 0, 20)
        #expect(header(train, now: adelaide(2027, 1, 5, 23, 50)) == "Tomorrow")
        #expect(header(train, now: adelaide(2027, 1, 6, 0, 5)) == nil)
    }

    @Test func daysAreAdelaideDaysNotUTCDays() {
        // 08:00 in Adelaide on the 6th is still the 5th in UTC.
        #expect(header(adelaide(2027, 1, 6, 8, 0), now: adelaide(2027, 1, 5, 22, 0)) == "Tomorrow")
    }

    @Test func aDepartureLeftBehindByMidnightStaysWithToday() {
        #expect(header(adelaide(2027, 1, 4, 23, 59)) == nil)
    }
}

@Suite struct DurationTests {
    @Test func wholeMinutesRoundedDownUnlessAsked() {
        #expect(TimeText.duration(0) == "under 1 min")
        #expect(TimeText.duration(59) == "under 1 min")
        #expect(TimeText.duration(60) == "1 min")
        #expect(TimeText.duration(7 * 60 + 30) == "7 min")
        #expect(TimeText.duration(59 * 60 + 59) == "59 min")
        // A walk of two and a half minutes is given as three.
        #expect(TimeText.duration(150, rounding: .up) == "3 min")
        #expect(TimeText.duration(180, rounding: .up) == "3 min")
        #expect(TimeText.duration(1, rounding: .up) == "1 min")
        #expect(TimeText.duration(0, rounding: .up) == "under 1 min")
    }

    @Test func hoursAndMinutes() {
        #expect(TimeText.duration(3600) == "1 h")
        #expect(TimeText.duration(65 * 60) == "1 h 5 min")
        #expect(TimeText.duration(2 * 3600 + 10 * 60 + 50, rounding: .up) == "2 h 11 min")
        #expect(TimeText.duration(59 * 60 + 1, rounding: .up) == "1 h")
        #expect(TimeText.duration(26 * 3600) == "26 h")
    }

    @Test func aNegativeDurationIsNothing() {
        #expect(TimeText.duration(-90) == "under 1 min")
        #expect(TimeText.spokenDuration(-90) == "under 1 minute")
    }

    @Test func spokenForm() {
        #expect(TimeText.spokenDuration(20) == "under 1 minute")
        #expect(TimeText.spokenDuration(60) == "1 minute")
        #expect(TimeText.spokenDuration(450) == "7 minutes")
        #expect(TimeText.spokenDuration(150, rounding: .up) == "3 minutes")
        #expect(TimeText.spokenDuration(3600) == "1 hour")
        #expect(TimeText.spokenDuration(65 * 60) == "1 hour 5 minutes")
        #expect(TimeText.spokenDuration(2 * 3600 + 60) == "2 hours 1 minute")
    }
}

@Suite struct TimeTextTests {
    @Test func clockIsAdelaideTime() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        // 14:00 UTC on 5 January is 00:30 on the 6th in Adelaide.
        let date = utc.date(from: DateComponents(year: 2027, month: 1, day: 5, hour: 14, minute: 0))!
        let text = TimeText.clock(date, locale: australia)
        #expect(text.hasPrefix("12:30"))
        #expect(text.lowercased().hasSuffix("am"))
        #expect(TimeText.clock(date, locale: Locale(identifier: "en_GB")) == "00:30")
    }

    @Test func dayAndSize() {
        #expect(TimeText.day(ServiceDate(yyyymmdd: 20270430), locale: australia) == "30 Apr 2027")
        #expect(TimeText.weekdayAndDay(adelaide(2027, 1, 5, 9, 0), locale: australia) == "Tuesday 5 January")
        #expect(TimeText.size(bytes: 2_400_000, locale: australia) == "2.4 MB")
    }
}

@Suite struct TripTextTests {
    private let routes = [
        RouteInfo(id: "r-b1x", shortName: "B1X", longName: "Express", mode: .bus),
        RouteInfo(id: "r-b1", shortName: "B1", longName: "All stops", mode: .bus),
        RouteInfo(id: "r-b10", shortName: "B10", longName: "Loop", mode: .bus),
    ]

    @Test func routeSummary() {
        #expect(TripText.routeSummary(filter: nil, routes: routes) == "All routes")
        #expect(TripText.routeSummary(filter: [], routes: routes) == "All routes")
        #expect(TripText.routeSummary(filter: ["r-b1"], routes: routes) == "Route B1")
        #expect(TripText.routeSummary(filter: ["r-b1x", "r-b1"], routes: routes) == "Routes B1, B1X")
        // Numbers sort as numbers, and an unknown id is shown as it is.
        #expect(TripText.routeSummary(filter: ["r-b10", "r-b1", "GLNELG"], routes: routes) == "Routes B1, B10, GLNELG")
    }

    @Test func tripModePrefersOneServingBothEnds() {
        let trainTrip = SavedTrip(origin: PreviewTimetable.city, destination: PreviewTimetable.hilltop)
        #expect(TripText.mode(for: trainTrip) == .train)
        let busTrip = SavedTrip(origin: PreviewTimetable.kingStreet, destination: PreviewTimetable.interchange)
        #expect(TripText.mode(for: busTrip) == .bus)
        let coachOnly = SavedTrip(origin: PreviewTimetable.city, destination: Place(id: 1, name: "Far Town", modes: .coach))
        #expect(TripText.mode(for: coachOnly) == .coach)
        let unknown = SavedTrip(origin: Place(id: 1, name: "A"), destination: Place(id: 2, name: "B"))
        #expect(TripText.mode(for: unknown) == .bus)
    }

    @Test func tripModesAreBothEndsWhenTheyShareNone() {
        let trainTrip = SavedTrip(origin: PreviewTimetable.city, destination: PreviewTimetable.hilltop)
        #expect(TripText.modes(for: trainTrip) == [.train])
        // A bus stop to a station: the origin's mode, then the destination's.
        let mixed = SavedTrip(origin: PreviewTimetable.kingStreet, destination: PreviewTimetable.city)
        #expect(TripText.modes(for: mixed) == [.bus, .train])
        #expect(TripText.modes(for: mixed.reversed()) == [.train, .bus])
        // Coaches serve both ends, though trains are City Station's main mode.
        let coachOnly = SavedTrip(origin: PreviewTimetable.city, destination: Place(id: 1, name: "Far Town", modes: .coach))
        #expect(TripText.modes(for: coachOnly) == [.coach])
        // A place with no modes on record adds nothing.
        let halfKnown = SavedTrip(origin: Place(id: 1, name: "A"), destination: PreviewTimetable.kingStreet)
        #expect(TripText.modes(for: halfKnown) == [.bus])
        let unknown = SavedTrip(origin: Place(id: 1, name: "A"), destination: Place(id: 2, name: "B"))
        #expect(TripText.modes(for: unknown) == [.bus])
        // The first of them is always the single mode `mode(for:)` picks.
        for trip in [trainTrip, mixed, mixed.reversed(), coachOnly, halfKnown, unknown] {
            #expect(TripText.modes(for: trip).first == TripText.mode(for: trip))
        }
    }

    @Test func modeLabels() {
        #expect(TripText.modesLabel([.bus]) == "Bus")
        #expect(TripText.modesLabel([.bus, .train]) == "Bus and train")
        #expect(TripText.modesLabel([.train, .schoolBus]) == "Train and school bus")
        #expect(TripText.modesLabel([]) == "")
    }

    @Test func changesAndDistances() {
        #expect(TripText.changes(0) == "Direct")
        #expect(TripText.changes(1) == "1 change")
        #expect(TripText.changes(3) == "3 changes")
        #expect(TripText.distance(metres: 0) == "0 m")
        #expect(TripText.distance(metres: 150) == "150 m")
        #expect(TripText.distance(metres: 999) == "999 m")
        #expect(TripText.distance(metres: 1000) == "1 km")
        #expect(TripText.distance(metres: 1250) == "1.3 km")
        #expect(TripText.distance(metres: 2040) == "2 km")
        #expect(TripText.spokenDistance(metres: 1) == "1 metre")
        #expect(TripText.spokenDistance(metres: 150) == "150 metres")
        #expect(TripText.spokenDistance(metres: 1000) == "1 kilometre")
        #expect(TripText.spokenDistance(metres: 1250) == "1.3 kilometres")
    }

    @Test func stopDescriptions() {
        #expect(TripText.stopDescription(StopRef(id: 1, name: "Platform", detail: "1 North Tce, City", code: 10100)) == "1 North Tce, City")
        #expect(TripText.stopDescription(StopRef(id: 1, name: "Stop 12", code: 10312)) == "Stop 10312")
        #expect(TripText.stopDescription(StopRef(id: 1, name: "Stop 12", detail: "")) == nil)
        #expect(TripText.placeSubtitle(PreviewTimetable.midway) == "Station")
        #expect(TripText.placeSubtitle(PreviewTimetable.kingStreet) == "10 King St, City")
    }

    @Test func serviceNotes() {
        #expect(Mode.coach.serviceNote == "Booking may be required")
        #expect(Mode.schoolBus.serviceNote == "School service")
        #expect(Mode.bus.serviceNote == nil)
        #expect(Mode.train.serviceNote == nil)
    }
}

@Suite struct RouteColorTests {
    @Test func parsesSixHexDigits() {
        #expect(RGB(hex: "FFFFFF") == .white)
        #expect(RGB(hex: "000000") == .black)
        #expect(RGB(hex: "ff0000") == RGB(red: 1, green: 0, blue: 0))
        #expect(RGB(hex: nil) == nil)
        #expect(RGB(hex: "") == nil)
        #expect(RGB(hex: "FFF") == nil)
        #expect(RGB(hex: "#FFFFF") == nil)
        #expect(RGB(hex: "+12345") == nil)
    }

    @Test func contrastRatio() {
        #expect(abs(RGB.white.contrast(with: .black) - 21) < 0.01)
        #expect(RGB.white.contrast(with: .white) == 1)
    }

    @Test func keepsTheFeedsColoursWhenReadable() {
        let palette = RouteColors.palette(colorHex: "243E8C", textColorHex: "FFFFFF")
        #expect(palette == BadgePalette(background: RGB(hex: "243E8C")!, text: .white))
    }

    @Test func replacesUnreadableOrMissingText() {
        // White on yellow cannot be read; black can.
        #expect(RouteColors.palette(colorHex: "FFD700", textColorHex: "FFFFFF")?.text == .black)
        #expect(RouteColors.palette(colorHex: "FFD700", textColorHex: nil)?.text == .black)
        #expect(RouteColors.palette(colorHex: "1A1A1A", textColorHex: "000000")?.text == .white)
        #expect(RouteColors.palette(colorHex: "FFFFFF", textColorHex: "zzzzzz")?.text == .black)
    }

    @Test func lineColourOnlyWhereItShowsAgainstTheRow() {
        // Dark blue: fine on white, lost on a dark row.
        #expect(RouteColors.line(colorHex: "243E8C", onDarkBackground: false) == RGB(hex: "243E8C"))
        #expect(RouteColors.line(colorHex: "243E8C", onDarkBackground: true) == nil)
        // Yellow: the other way round.
        #expect(RouteColors.line(colorHex: "FFD700", onDarkBackground: false) == nil)
        #expect(RouteColors.line(colorHex: "FFD700", onDarkBackground: true) == RGB(hex: "FFD700"))
        // Mid green shows on both.
        #expect(RouteColors.line(colorHex: "509E2F", onDarkBackground: false) != nil)
        #expect(RouteColors.line(colorHex: "509E2F", onDarkBackground: true) != nil)
        #expect(RouteColors.line(colorHex: nil, onDarkBackground: false) == nil)
    }

    @Test func fallsBackToSystemColoursWithoutARouteColour() {
        #expect(RouteColors.palette(colorHex: nil, textColorHex: "FFFFFF") == nil)
        #expect(RouteColors.palette(colorHex: "nope", textColorHex: nil) == nil)
    }
}

@Suite struct SymbolTests {
    @Test(arguments: Symbol.allCases) func everySymbolExists(_ symbol: Symbol) {
        #expect(UIImage(systemName: symbol.rawValue) != nil, "No SF Symbol named \(symbol.rawValue)")
    }

    @Test(arguments: Mode.allCases) func everyModeHasAnIconAndLabel(_ mode: Mode) {
        #expect(UIImage(systemName: mode.symbol.rawValue) != nil)
        #expect(!mode.label.isEmpty)
    }

    @Test func modesInOrderOfProminence() {
        #expect(ModeSet([.bus, .train]).modes == [.train, .bus])
        #expect(ModeSet([.coach, .schoolBus, .tram]).primaryMode == .tram)
        #expect(ModeSet([]).primaryMode == nil)
    }
}
