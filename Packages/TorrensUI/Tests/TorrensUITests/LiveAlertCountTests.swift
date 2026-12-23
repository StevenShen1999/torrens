import Foundation
import Testing
import TorrensCore

@testable import TorrensUI

/// The count of alerts on the board's button.
@MainActor
@Suite struct LiveAlertCountTests {
    // 10:02 on Tuesday 5 January 2027.
    private let clock = TestClock(adelaide(2027, 1, 5, 10, 2))
    private let gate = PollGate()

    private func model(live: (any LiveQuerying)?) -> AlertCountModel {
        AlertCountModel(live: live, now: clock.read, pause: gate.pause)
    }

    /// One that applies now, one from this afternoon, one that ended
    /// yesterday.
    private var mixed: [LiveAlert] {
        [
            LiveFixtures.alert("now", until: adelaide(2027, 1, 5, 17, 0)),
            LiveFixtures.alert("later", from: adelaide(2027, 1, 5, 15, 0)),
            LiveFixtures.alert("over", until: adelaide(2027, 1, 4, 17, 0)),
            LiveFixtures.alert("always"),
        ]
    }

    @Test func countsTheAlertsThatApplyNow() async {
        let live = FakeLive(alertList: mixed)
        let model = model(live: live)
        await model.show(routeIDs: ["HILL", "B1", "HILL"])

        let poll = Task { await model.poll() }
        #expect(await settled { await gate.waits.count == 1 })

        // Asked once, for the routes alone, each once and in order.
        let scope = AlertScope(routeIDs: ["B1", "HILL"])
        #expect(await live.log.alertRequests == [scope])
        // "now" and "always": not the one still to come or the one that ended.
        #expect(model.count == 2)
        // The one from this afternoon is counted apart.
        #expect(model.upcoming == 1)
        #expect(model.hasAny)
        // The alerts screen opens for the routes that were counted.
        #expect(model.scope == scope)

        await gate.stop()
        await poll.value
    }

    @Test func theButtonSaysWhatIsNowAndWhatIsToCome() {
        #expect(BoardView.alertsText(active: 1, upcoming: 0) == "1 service alert")
        #expect(BoardView.alertsText(active: 2, upcoming: 0) == "2 service alerts")
        #expect(BoardView.alertsText(active: 0, upcoming: 1) == "1 upcoming service alert")
        #expect(BoardView.alertsText(active: 0, upcoming: 3) == "3 upcoming service alerts")
        #expect(BoardView.alertsText(active: 2, upcoming: 1) == "2 service alerts · 1 upcoming")
    }

    @Test func anAlertStillToComeIsCountedApart() async {
        let live = FakeLive(alertList: [LiveFixtures.alert("later", from: adelaide(2027, 1, 5, 15, 0))])
        let model = model(live: live)
        await model.show(routeIDs: ["HILL"])

        let poll = Task { await model.poll() }
        #expect(await settled { await gate.waits.count == 1 })

        #expect(model.count == 0)
        #expect(model.upcoming == 1)
        #expect(model.hasAny)

        await gate.stop()
        await poll.value
    }

    @Test func noAlertsMeansNoCount() async {
        let live = FakeLive(alertList: [LiveFixtures.alert("over", until: adelaide(2027, 1, 4, 17, 0))])
        let model = model(live: live)
        await model.show(routeIDs: ["HILL"])

        let poll = Task { await model.poll() }
        #expect(await settled { await gate.waits.count == 1 })

        #expect(await live.log.alertRequests.count == 1)
        #expect(model.count == 0)
        #expect(!model.hasAny)

        await gate.stop()
        await poll.value
    }

    @Test func countsAgainEveryFiveMinutes() async {
        let live = ChangingLive(alertList: [LiveFixtures.alert("a")])
        let model = model(live: live)
        await model.show(routeIDs: ["HILL"])

        let poll = Task { await model.poll() }
        #expect(await settled { await gate.waits.count == 1 })
        #expect(model.count == 1)
        #expect(await gate.waits == [.seconds(300)])

        await live.set(alertList: [LiveFixtures.alert("a"), LiveFixtures.alert("b"), LiveFixtures.alert("c")])
        await gate.tick()
        #expect(await settled { await gate.waits.count == 2 })
        #expect(await live.alertRequests.count == 2)
        #expect(model.count == 3)

        await live.set(alertList: [])
        await gate.tick()
        #expect(await settled { await gate.waits.count == 3 })
        #expect(model.count == 0)
        #expect(await gate.waits == [.seconds(300), .seconds(300), .seconds(300)])

        await gate.stop()
        await poll.value
    }

    @Test func aFailureHidesTheCountAndTheNextTickTriesAgain() async {
        let live = ChangingLive(alertList: [LiveFixtures.alert("a")])
        let model = model(live: live)
        await model.show(routeIDs: ["HILL"])

        let poll = Task { await model.poll() }
        #expect(await settled { await gate.waits.count == 1 })
        #expect(model.count == 1)

        await live.set(failure: .unavailable("offline"))
        await gate.tick()
        #expect(await settled { await gate.waits.count == 2 })
        #expect(model.count == 0)

        await live.set(failure: nil)
        await gate.tick()
        #expect(await settled { await gate.waits.count == 3 })
        #expect(model.count == 1)

        await gate.stop()
        await poll.value
    }

    @Test func countsAgainAtOnceWhenTheRoutesChange() async {
        let live = FakeLive(alertList: [LiveFixtures.alert("a")])
        let model = model(live: live)
        await model.show(routeIDs: ["HILL"])

        let poll = Task { await model.poll() }
        #expect(await settled { await gate.waits.count == 1 })

        await model.show(routeIDs: ["B1", "HILL"])
        #expect(await live.log.alertRequests == [AlertScope(routeIDs: ["HILL"]), AlertScope(routeIDs: ["B1", "HILL"])])
        #expect(model.scope == AlertScope(routeIDs: ["B1", "HILL"]))

        // The same routes in another order are not a change.
        await model.show(routeIDs: ["HILL", "B1"])
        #expect(await live.log.alertRequests.count == 2)

        // Nothing on screen: nothing to count, and nothing asked.
        await model.show(routeIDs: [])
        #expect(model.count == 0)
        #expect(model.scope == AlertScope())
        #expect(await live.log.alertRequests.count == 2)

        await gate.stop()
        await poll.value
    }

    @Test func stopsWhenItsTaskIsCancelledAndStartsAgainWhenTheScreenComesBack() async {
        let live = FakeLive(alertList: [LiveFixtures.alert("a")])
        let model = model(live: live)
        await model.show(routeIDs: ["HILL"])

        let first = Task { await model.poll() }
        #expect(await settled { await gate.waits.count == 1 })
        first.cancel()
        await gate.tick()
        await first.value
        #expect(await live.log.alertRequests.count == 1)

        // Away: a change of routes waits for the screen to come back.
        await model.show(routeIDs: ["B1"])
        await model.ask()
        #expect(await live.log.alertRequests.count == 1)

        let second = Task { await model.poll() }
        #expect(await settled { await gate.waits.count == 2 })
        #expect(await live.log.alertRequests == [AlertScope(routeIDs: ["HILL"]), AlertScope(routeIDs: ["B1"])])
        await gate.stop()
        await second.value
    }

    @Test func withoutABackendNothingIsAskedOrCounted() async {
        let model = model(live: nil)
        await model.show(routeIDs: ["HILL"])

        // Returns at once: there is no wait to stop.
        await model.poll()
        await model.ask()

        #expect(model.count == 0)
        #expect(await gate.waits.isEmpty)
    }
}
