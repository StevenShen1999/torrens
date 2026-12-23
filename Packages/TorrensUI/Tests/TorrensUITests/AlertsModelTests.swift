import Foundation
import Testing
import TorrensCore

@testable import TorrensUI

/// A time of day as the app writes it in Australian English, e.g. "5:42 pm".
/// The space before "pm" is not an ordinary one, so tests do not spell it out.
private func clockText(_ hour: Int, _ minute: Int) -> String {
    let text = TimeText.clock(adelaide(2027, 1, 5, hour, minute), locale: australia)
    precondition(text.hasPrefix("\(hour % 12 == 0 ? 12 : hour % 12):") && text.lowercased().hasSuffix(hour < 12 ? "am" : "pm"))
    return text
}

@MainActor
@Suite struct AlertsModelTests {
    // 10:00 on Tuesday 5 January 2027.
    private let clock = TestClock(adelaide(2027, 1, 5, 10, 0))
    private let scope = AlertScope(routeIDs: ["B1", "HILL"], stopIDs: [301, 100], tripIDs: [7, 8])

    private func model(_ live: (any LiveQuerying)?) -> AlertsModel {
        AlertsModel(scope: scope, live: live, now: clock.read, locale: australia)
    }

    private func alert(_ id: String, _ header: String, from start: Date? = nil, to end: Date? = nil, routes: [String] = ["B1"]) -> LiveAlert {
        LiveAlert(id: id, header: header, description: "Details of \(header).", periods: [LiveAlert.Period(start: start, end: end)], routeIDs: routes)
    }

    @Test func startsLoadingAndAsksForTheScope() async {
        let live = FakeLive(alertList: [alert("1", "Detour")])
        let model = model(live)
        #expect(model.phase == .loading)
        #expect(model.count == 0)

        await model.load()

        #expect(model.phase == .loaded)
        #expect(await live.log.alertRequests == [scope])
        #expect(model.active.map(\.title) == ["Detour"])
        #expect(model.count == 1)
        #expect(model.activeCount == 1)
    }

    @Test func activeAlertsComeFirstThenUpcomingAndEndedOnesAreLeftOut() async {
        let live = FakeLive(alertList: [
            alert("a", "Starts tomorrow", from: adelaide(2027, 1, 6, 9, 0), to: adelaide(2027, 1, 6, 17, 0)),
            alert("b", "Ended yesterday", from: adelaide(2027, 1, 4, 9, 0), to: adelaide(2027, 1, 4, 17, 0)),
            alert("c", "Since Monday", from: adelaide(2027, 1, 4, 9, 0)),
            alert("d", "Starts this afternoon", from: adelaide(2027, 1, 5, 14, 0)),
            alert("e", "Since this morning", from: adelaide(2027, 1, 5, 8, 0), to: adelaide(2027, 1, 5, 18, 0)),
            LiveAlert(id: "f", header: "Always", routeIDs: ["HILL"]),
            alert("g", "Ended a minute ago", to: adelaide(2027, 1, 5, 9, 59)),
        ])
        let model = model(live)

        await model.load()

        // Active: newest first, the one with no start last.
        #expect(model.active.map(\.title) == ["Since this morning", "Since Monday", "Always"])
        // Upcoming: soonest first.
        #expect(model.upcoming.map(\.title) == ["Starts this afternoon", "Starts tomorrow"])
        #expect(model.activeCount == 3)
        #expect(model.count == 5)
    }

    @Test func alertsThatStartTogetherAreInHeaderOrderWhateverTheFeedsOrder() async {
        let start = adelaide(2027, 1, 5, 8, 0)
        let alerts = [alert("1", "Route 10 detour", from: start), alert("2", "Route 2 detour", from: start), alert("3", "Route 1 detour", from: start)]
        let forwards = model(FakeLive(alertList: alerts))
        let backwards = model(FakeLive(alertList: alerts.reversed()))

        await forwards.load()
        await backwards.load()

        #expect(forwards.active.map(\.title) == ["Route 1 detour", "Route 2 detour", "Route 10 detour"])
        #expect(backwards.active.map(\.title) == forwards.active.map(\.title))
    }

    @Test func anAlertIsActiveInAnyOfItsPeriodsAndUpcomingBeforeTheNext() async {
        let nightly = LiveAlert(
            id: "n", header: "Night works",
            periods: [
                LiveAlert.Period(start: adelaide(2027, 1, 4, 21, 0), end: adelaide(2027, 1, 5, 4, 0)),
                LiveAlert.Period(start: adelaide(2027, 1, 5, 21, 0), end: adelaide(2027, 1, 6, 4, 0)),
                LiveAlert.Period(start: adelaide(2027, 1, 6, 21, 0), end: adelaide(2027, 1, 7, 4, 0)),
            ], routeIDs: ["HILL"])
        let model = model(FakeLive(alertList: [nightly]))

        // 10:00: between two nights.
        await model.load()
        #expect(model.active.isEmpty)
        #expect(model.upcoming.map(\.period) == ["Today at \(clockText(21, 0)) to tomorrow at \(clockText(4, 0)), and 1 later period"])

        // 22:00: in the second night.
        clock.now = adelaide(2027, 1, 5, 22, 0)
        await model.load()
        #expect(model.upcoming.isEmpty)
        #expect(model.active.map(\.period) == ["Until tomorrow at \(clockText(4, 0)), and 1 later period"])

        // After the last night it is gone.
        clock.now = adelaide(2027, 1, 7, 4, 1)
        await model.load()
        #expect(model.phase == .loaded)
        #expect(model.count == 0)
    }

    @Test func aRowShowsWhatTheAlertHasAndNothingForWhatItLacks() async throws {
        let full = LiveAlert(
            id: "1", header: " Buses replace trains ", description: "Line one.\r\nLine two.\n\n", url: URL(string: "https://example.com/alert"),
            cause: "construction", effect: "modified_service", periods: [LiveAlert.Period(end: adelaide(2027, 1, 5, 17, 42))], routeIDs: ["HILL"])
        // What the real feeds carry today: routes and text, no cause or effect.
        let bare = LiveAlert(id: "2", header: "Stop closed", description: "Stop closed", routeIDs: ["B1", "100"])
        let model = model(FakeLive(alertList: [full, bare]))

        await model.load()

        let first = try #require(model.active.first { $0.id == "1" })
        #expect(first.title == "Buses replace trains")
        #expect(first.body == "Line one.\nLine two.")
        #expect(first.kind == "Modified service · Construction")
        #expect(first.subject == "Route HILL")
        #expect(first.period == "Until today at \(clockText(17, 42))")
        #expect(first.link == URL(string: "https://example.com/alert"))

        let second = try #require(model.active.first { $0.id == "2" })
        #expect(second.title == "Stop closed")
        // A description that only repeats the header is not shown twice.
        #expect(second.body == nil)
        #expect(second.kind == nil)
        #expect(second.subject == "Routes B1, 100")
        #expect(second.period == "Until further notice")
        #expect(second.link == nil)
    }

    @Test func anAlertWithoutAHeaderStillHasATitleAndOnlyWebLinksAreOffered() async throws {
        let alert = LiveAlert(id: "1", description: "Expect delays.", url: URL(string: "tel:131500"), routeIDs: ["B1"])
        let model = model(FakeLive(alertList: [alert]))

        await model.load()

        let item = try #require(model.active.first)
        #expect(item.title == "Service alert")
        #expect(item.body == "Expect delays.")
        #expect(item.link == nil)
    }

    @Test func noAlertsIsLoadedAndEmpty() async {
        let model = model(FakeLive())

        await model.load()

        #expect(model.phase == .loaded)
        #expect(model.count == 0)
        #expect(model.activeCount == 0)
    }

    @Test func withoutABackendItIsNotSetUpAndNeverLoading() async {
        let model = model(nil)
        #expect(model.phase == .notSetUp)

        await model.load()
        await model.retry()

        #expect(model.phase == .notSetUp)
        #expect(model.count == 0)
    }

    @Test func aFailureShowsNoAlerts() async {
        let live = FakeLive(alertList: [alert("1", "Detour")], failure: .unavailable("offline"))
        let model = model(live)

        await model.load()

        #expect(model.phase == .failed)
        #expect(model.count == 0)
        #expect(!AlertsModel.failureMessage.isEmpty)
    }

    @Test func retryLoadsAgainAfterAFailure() async {
        let live = ScriptedLive([.failure(.unavailable("offline")), .alerts([alert("1", "Detour")])])
        let model = model(live)
        await model.load()
        #expect(model.phase == .failed)

        await model.retry()

        #expect(model.phase == .loaded)
        #expect(model.active.map(\.title) == ["Detour"])
        #expect(await live.alertRequests == 2)
    }

    @Test func aRefreshThatFailsReplacesTheListWithTheFailure() async {
        let live = ScriptedLive([.alerts([alert("1", "Detour")]), .failure(.unavailable("offline"))])
        let model = model(live)
        await model.load()
        #expect(model.count == 1)

        await model.load()

        #expect(model.phase == .failed)
        #expect(model.count == 0)
    }

    @Test func aRefreshUsesTheNewAnswersIdsOnly() async {
        // The feed gives the same alert a new id at every refresh.
        let live = ScriptedLive([.alerts([alert("first-id", "Detour")]), .alerts([alert("second-id", "Detour")])])
        let model = model(live)

        await model.load()
        #expect(model.active.map(\.id) == ["first-id"])
        await model.load()
        #expect(model.active.map(\.id) == ["second-id"])
        #expect(model.count == 1)
    }
}

@Suite struct AlertsTextTests {
    private let now = adelaide(2027, 1, 5, 10, 0)

    private func describe(from start: Date? = nil, to end: Date? = nil) -> String {
        AlertText.describe(LiveAlert.Period(start: start, end: end), now: now, locale: australia)
    }

    @Test func effectsAndCausesAreReadableAndUnknownOnesSayNothing() {
        #expect(AlertText.effect("detour") == "Detour")
        #expect(AlertText.effect("no_service") == "No service")
        #expect(AlertText.effect("significant_delays") == "Significant delays")
        #expect(AlertText.effect("ACCESSIBILITY_ISSUE") == "Accessibility issue")
        #expect(AlertText.effect(nil) == nil)
        #expect(AlertText.effect("") == nil)
        #expect(AlertText.effect("unknown_effect") == nil)
        #expect(AlertText.effect("other_effect") == nil)
        #expect(AlertText.effect("no_effect") == nil)
        #expect(AlertText.cause("police_activity") == "Police activity")
        #expect(AlertText.cause("unknown_cause") == nil)
        #expect(AlertText.cause("other_cause") == nil)
        #expect(AlertText.cause(nil) == nil)
    }

    @Test func kindJoinsWhatThereIs() {
        #expect(AlertText.kind(effect: "detour", cause: "construction") == "Detour · Construction")
        #expect(AlertText.kind(effect: "detour", cause: nil) == "Detour")
        #expect(AlertText.kind(effect: nil, cause: "weather") == "Weather")
        #expect(AlertText.kind(effect: nil, cause: nil) == nil)
        #expect(AlertText.kind(effect: "unknown_effect", cause: "unknown_cause") == nil)
    }

    @Test func subjectNamesTheRoutesWithTheTripsOwnFirst() {
        let scope = AlertScope(routeIDs: ["HILL", "B1"], stopIDs: [301], tripIDs: [7])
        func subject(_ routes: [String], limit: Int = 6) -> String? {
            AlertText.subject(of: LiveAlert(id: "1", routeIDs: routes), scope: scope, limit: limit)
        }
        #expect(subject(["B1"]) == "Route B1")
        #expect(subject(["100", "HILL", "B1", "99", "100"]) == "Routes B1, HILL, 99, 100")
        #expect(subject(["1", "2", "3", "4", "HILL"], limit: 3) == "Routes HILL, 1, 2 and 2 more")
        #expect(subject([]) == nil)
        #expect(AlertText.subject(of: LiveAlert(id: "1", routeIDs: ["B1"], isNetworkWide: true), scope: scope) == "All services")
        #expect(AlertText.subject(of: LiveAlert(id: "1", tripIDs: [7]), scope: scope) == "This service")
        #expect(AlertText.subject(of: LiveAlert(id: "1", stopIDs: [301]), scope: scope) == "Stops on this trip")
        #expect(AlertText.subject(of: LiveAlert(id: "1", stopIDs: [999]), scope: scope) == nil)
    }

    @Test func aPeriodUnderWayIsSaidByItsEnd() {
        #expect(describe() == "Until further notice")
        #expect(describe(to: adelaide(2027, 1, 5, 17, 42)) == "Until today at \(clockText(17, 42))")
        #expect(describe(from: adelaide(2027, 1, 4, 9, 0), to: adelaide(2027, 1, 6, 4, 0)) == "Until tomorrow at \(clockText(4, 0))")
        #expect(describe(from: adelaide(2027, 1, 4, 9, 0)) == "Since yesterday at \(clockText(9, 0))")
        #expect(describe(from: adelaide(2027, 1, 5, 10, 0)) == "Since today at \(clockText(10, 0))")
    }

    @Test func aPeriodToComeIsSaidByItsStart() {
        #expect(describe(from: adelaide(2027, 1, 6, 9, 0)) == "From tomorrow at \(clockText(9, 0))")
        #expect(describe(from: adelaide(2027, 1, 5, 14, 0), to: adelaide(2027, 1, 5, 18, 30)) == "Today, \(clockText(14, 0)) to \(clockText(18, 30))")
        #expect(describe(from: adelaide(2027, 1, 6, 21, 0), to: adelaide(2027, 1, 7, 4, 0)).hasPrefix("Tomorrow at \(clockText(21, 0)) to "))
    }

    @Test func otherDaysAreNamedByWeekdayAndDate() {
        // Friday 8 January 2027.
        let friday = AlertText.day(adelaide(2027, 1, 8, 9, 0), now: now, locale: australia)
        #expect(friday.contains("Fri"))
        #expect(friday.contains("8"))
        #expect(friday.contains("Jan"))
        #expect(!friday.contains("2027"))
        #expect(describe(to: adelaide(2027, 1, 8, 17, 0)) == "Until \(friday) at \(clockText(17, 0))")
        // Another year carries its year.
        #expect(AlertText.day(adelaide(2028, 2, 1, 9, 0), now: now, locale: australia) == "1 Feb 2028")
        #expect(AlertText.day(adelaide(2026, 12, 20, 9, 0), now: now, locale: australia) == "20 Dec 2026")
    }

    @Test func daysAreAdelaideDays() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        // 14:00 UTC on 5 January is 00:30 on the 6th in Adelaide.
        let date = utc.date(from: DateComponents(year: 2027, month: 1, day: 5, hour: 14, minute: 0))!
        #expect(AlertText.moment(date, now: now, locale: australia) == "tomorrow at \(clockText(0, 30))")
        // Seen from 23:50 on the 5th it is still tomorrow; from 00:10 on the 6th, today.
        #expect(AlertText.day(date, now: adelaide(2027, 1, 5, 23, 50), locale: australia) == "tomorrow")
        #expect(AlertText.day(date, now: adelaide(2027, 1, 6, 0, 10), locale: australia) == "today")
    }

    @Test func whenAnAlertWithoutPeriodsApplies() {
        #expect(AlertText.applies(LiveAlert(id: "1"), now: now, locale: australia) == "Until further notice")
    }

    @Test func cleanedText() {
        #expect(AlertText.cleaned("  Detour \n") == "Detour")
        #expect(AlertText.cleaned("One\r\nTwo\rThree") == "One\nTwo\nThree")
        #expect(AlertText.cleaned(" \n ") == nil)
        #expect(AlertText.cleaned(nil) == nil)
    }

    @Test func compactTextHasNoBlankLines() {
        #expect(AlertText.compact("One.\n\nTwo.\n \n\nThree.") == "One.\nTwo.\nThree.")
        #expect(AlertText.compact("One line") == "One line")
        #expect(AlertText.compact("") == "")
    }

    @Test func sortingDoesNotNeedAModel() {
        let ended = LiveAlert(id: "1", header: "Ended", periods: [LiveAlert.Period(end: now.addingTimeInterval(-1))])
        let current = LiveAlert(id: "2", header: "Current", periods: [LiveAlert.Period(end: now)])
        let next = LiveAlert(id: "3", header: "Next", periods: [LiveAlert.Period(start: now.addingTimeInterval(1))])
        let sorted = AlertsModel.sort([next, ended, current], now: now)
        #expect(sorted.active.map(\.id) == ["2"])
        #expect(sorted.upcoming.map(\.id) == ["3"])
    }
}
