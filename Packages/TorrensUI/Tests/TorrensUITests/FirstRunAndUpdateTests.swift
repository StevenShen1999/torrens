import Foundation
import Testing
import TorrensCore

@testable import TorrensUI

/// Records the bundles a model asked to open.
@MainActor
private final class Opened {
    var urls: [URL] = []
    var failure: TorrensError?

    func open(_ url: URL) throws {
        if let failure { throw failure }
        urls.append(url)
    }
}

@MainActor
@Suite struct FirstRunModelTests {
    @Test func downloadsThenOpensTheTimetable() async {
        let updater = PreviewUpdater()
        let opened = Opened()
        let model = FirstRunModel(updater: updater, open: opened.open)
        #expect(model.phase == .ready)

        await model.download()

        #expect(model.phase == .finished)
        #expect(opened.urls.count == 1)
        #expect(await updater.installCount == 1)
        #expect(await updater.installedBundle() == opened.urls.first)
    }

    @Test func failureShowsTheErrorAndRetryWorks() async {
        let updater = PreviewUpdater(failure: .download("No connection."))
        let opened = Opened()
        let model = FirstRunModel(updater: updater, open: opened.open)

        await model.download()

        #expect(model.phase == .failed(message: "Couldn't download the timetable. No connection."))
        #expect(opened.urls.isEmpty)

        await updater.set(failure: nil)
        await model.download()

        #expect(model.phase == .finished)
        #expect(opened.urls.count == 1)
    }

    @Test func aBundleThatWillNotOpenIsAFailure() async {
        let opened = Opened()
        opened.failure = .unsupportedSchema(found: 2)
        let model = FirstRunModel(updater: PreviewUpdater(), open: opened.open)

        await model.download()

        #expect(model.phase == .failed(message: "This timetable needs a newer version of the app."))
    }

    @Test func showsProgressWhileDownloading() async {
        let updater = GatedUpdater(reporting: [0.25, 0.6, 0.4])
        let opened = Opened()
        let model = FirstRunModel(updater: updater, open: opened.open)

        let download = Task { await model.download() }
        // Progress only moves forward: the late 0.4 is ignored.
        #expect(await eventually { model.phase == .downloading(progress: 0.6) })
        #expect(model.isDownloading)

        // A second tap while downloading does nothing.
        await model.download()
        #expect(model.phase == .downloading(progress: 0.6))

        await updater.release()
        await download.value
        #expect(model.phase == .finished)
        #expect(opened.urls.count == 1)
    }

    @Test func lateProgressDoesNotReviveAFinishedDownload() async {
        let model = FirstRunModel(updater: PreviewUpdater(), open: Opened().open)
        await model.download()
        // PreviewUpdater reports progress just before it returns; let that land.
        try? await Task.sleep(for: .milliseconds(50))
        #expect(model.phase == .finished)
    }
}

@MainActor
@Suite struct TimetableSessionTests {
    /// What the app switches to after an install: a timetable without Midway.
    private static let newTimetable = PreviewTimetable(places: [PreviewTimetable.city, PreviewTimetable.hilltop])

    private func session(
        _ updater: any BundleUpdating, openFailure: TorrensError? = nil, now: @escaping @Sendable () -> Date = { Date() }
    ) -> TimetableSession {
        TimetableSession(timetable: PreviewTimetable(), updater: updater, now: now) { _ in
            if let openFailure { throw openFailure }
            return Self.newTimetable
        }
    }

    @Test func quietCheckInstallsAnUpdateWithoutAsking() async throws {
        let updater = PreviewUpdater(status: .available(feedVersion: 9002, bytes: 2_400_000))
        let session = session(updater)
        #expect(session.update == .idle)

        await session.checkQuietly()

        #expect(session.update == .installed)
        #expect(session.revision == 1)
        #expect(await updater.installCount == 1)
        #expect(try await session.timetable.place(id: PreviewTimetable.midway.id) == nil)
    }

    @Test func quietCheckSaysNothingWhenUpToDate() async {
        let session = session(PreviewUpdater())
        await session.checkQuietly()
        #expect(session.update == .idle)
        #expect(session.revision == 0)
    }

    @Test func quietCheckIgnoresFailures() async {
        let session = session(PreviewUpdater(failure: .download("No connection.")))
        await session.checkQuietly()
        #expect(session.update == .idle)
    }

    @Test func aCancelledQuietCheckRunsAgainNextTime() async {
        let updater = PreviewUpdater(status: .available(feedVersion: 9002, bytes: 1))
        let session = session(updater)
        // Opening a trip cancels the trips list's task while the check runs.
        let cancelled = Task { await session.checkQuietly() }
        cancelled.cancel()
        await cancelled.value
        #expect(session.update == .idle)
        #expect(await updater.installCount == 0)

        await session.checkQuietly()
        #expect(session.update == .installed)
    }

    @Test func quietCheckIsNotRepeatedSoon() async {
        let clock = TestClock(adelaide(2027, 1, 5, 8, 0))
        let updater = PreviewUpdater()
        let session = session(updater, now: clock.read)
        await session.checkQuietly()
        await updater.set(status: .available(feedVersion: 9002, bytes: 1))
        clock.advance(by: TimetableSession.quietCheckInterval - 1)
        await session.checkQuietly()
        #expect(session.update == .idle)
        #expect(await updater.installCount == 0)
    }

    @Test func quietCheckRunsAgainAfterSixHours() async {
        // The app stayed open: a timetable published meanwhile is installed
        // when it comes back.
        let clock = TestClock(adelaide(2027, 1, 5, 8, 0))
        let updater = PreviewUpdater()
        let session = session(updater, now: clock.read)
        await session.checkQuietly()
        await updater.set(status: .available(feedVersion: 9002, bytes: 1))
        clock.advance(by: TimetableSession.quietCheckInterval)
        await session.checkQuietly()
        #expect(session.update == .installed)
        #expect(session.revision == 1)
    }

    @Test func aLaterQuietCheckInstallsTheTimetableAfterTheOneJustInstalled() async {
        let clock = TestClock(adelaide(2027, 1, 5, 8, 0))
        let updater = PreviewUpdater(status: .available(feedVersion: 9002, bytes: 1))
        let session = session(updater, now: clock.read)
        await session.checkQuietly()
        #expect(session.revision == 1)

        await updater.set(status: .available(feedVersion: 9003, bytes: 2))
        clock.advance(by: 24 * 60 * 60)
        await session.checkQuietly()
        #expect(session.update == .installed)
        #expect(session.revision == 2)
    }

    @Test func aQuietInstallThatFailsShowsAndIsTriedAgain() async {
        let clock = TestClock(adelaide(2027, 1, 5, 8, 0))
        let updater = PreviewUpdater(status: .available(feedVersion: 9002, bytes: 1))
        let session = session(updater, openFailure: .corruptBundle("truncated"), now: clock.read)

        await session.checkQuietly()
        guard case .installFailed = session.update else {
            Issue.record("expected a failed install, got \(session.update)")
            return
        }
        #expect(session.revision == 0)

        // Not counted as a check: the next time the list appears tries again.
        await updater.set(status: .available(feedVersion: 9002, bytes: 1))
        clock.advance(by: 60)
        await session.checkQuietly()
        #expect(await updater.installCount == 2)
    }

    // MARK: Catching up with the live backend

    @Test func catchingUpInstallsTheNewTimetableWhateverTheLastCheckSaid() async {
        // The quiet check ran this morning and found nothing. At noon the
        // backend moves to a new feed, and the timetable for it is out.
        let clock = TestClock(adelaide(2027, 1, 5, 8, 0))
        let updater = PreviewUpdater()
        let session = session(updater, now: clock.read)
        await session.checkQuietly()
        await updater.set(status: .available(feedVersion: 9002, bytes: 1))
        clock.advance(by: 4 * 60 * 60)

        await session.catchUp()

        #expect(session.update == .installed)
        #expect(session.revision == 1)
    }

    @Test func catchingUpAsksAgainEveryTenMinutesUntilTheTimetableIsOut() async {
        let clock = TestClock(adelaide(2027, 1, 5, 12, 0))
        let updater = PreviewUpdater()
        let session = session(updater, now: clock.read)

        // Not published yet.
        await session.catchUp()
        #expect(session.update == .idle)

        // Published a minute later: too soon to ask again.
        await updater.set(status: .available(feedVersion: 9002, bytes: 1))
        clock.advance(by: 60)
        await session.catchUp()
        #expect(session.update == .idle)

        clock.advance(by: TimetableSession.catchUpInterval)
        await session.catchUp()
        #expect(session.update == .installed)
    }

    @Test func catchingUpDoesNothingOnceTheTimetableIsCurrent() async {
        let updater = PreviewUpdater(status: .available(feedVersion: 9002, bytes: 1))
        let session = session(updater)
        await session.check()
        await session.install()
        #expect(await updater.installCount == 1)

        await session.catchUp()
        #expect(await updater.installCount == 1)
        #expect(session.update == .installed)
    }

    @Test func checkReportsUpToDate() async {
        let session = session(PreviewUpdater())
        await session.check()
        #expect(session.update == .upToDate(feedVersion: 9001))
    }

    @Test func checkReportsFailure() async {
        let session = session(PreviewUpdater(failure: .badManifest("not JSON")))
        await session.check()
        #expect(session.update == .checkFailed(message: "The timetable server sent something unexpected."))
    }

    @Test func installSwitchesToTheNewTimetable() async throws {
        let updater = PreviewUpdater(status: .available(feedVersion: 9002, bytes: 2_400_000))
        let session = session(updater)
        await session.check()
        #expect(session.update == .available(feedVersion: 9002, bytes: 2_400_000))
        #expect(try await session.timetable.place(id: PreviewTimetable.midway.id) != nil)

        await session.install()

        #expect(session.update == .installed)
        #expect(session.revision == 1)
        #expect(await updater.installCount == 1)
        #expect(try await session.timetable.place(id: PreviewTimetable.midway.id) == nil)

        // The updater now reports the new version as current.
        await session.check()
        #expect(session.update == .upToDate(feedVersion: 9002))
    }

    @Test func failedInstallKeepsTheCurrentTimetableAndCanBeRetried() async throws {
        let updater = PreviewUpdater(status: .available(feedVersion: 9002, bytes: 2_400_000))
        let session = session(updater)
        await session.check()
        await updater.set(failure: .checksumMismatch)

        await session.install()

        #expect(session.update == .installFailed(message: "The timetable download was incomplete. Try again."))
        #expect(session.revision == 0)
        #expect(try await session.timetable.place(id: PreviewTimetable.midway.id) != nil)

        await updater.set(failure: nil)
        await session.install()

        #expect(session.update == .installed)
        #expect(session.revision == 1)
    }

    @Test func aBundleThatWillNotOpenKeepsTheCurrentTimetable() async throws {
        let session = session(PreviewUpdater(), openFailure: .corruptBundle("truncated"))

        await session.install()

        #expect(session.update == .installFailed(message: "The timetable file is damaged. Download it again."))
        #expect(session.revision == 0)
        #expect(try await session.timetable.place(id: PreviewTimetable.midway.id) != nil)
    }

    @Test func showsProgressWhileInstalling() async {
        let updater = GatedUpdater(reporting: [0.5])
        let session = session(updater)

        let install = Task { await session.install() }
        #expect(await eventually { session.update == .installing(progress: 0.5) })

        // Checking is refused while an install is running.
        await session.check()
        #expect(session.update == .installing(progress: 0.5))

        await updater.release()
        await install.value
        #expect(session.update == .installed)
    }
}

@MainActor
@Suite struct AboutModelTests {
    private func session(_ timetable: any TimetableQuerying) -> TimetableSession {
        TimetableSession(timetable: timetable, updater: PreviewUpdater()) { _ in PreviewTimetable() }
    }

    @Test func showsTheTimetablesVersionAndValidity() async {
        let clock = TestClock(adelaide(2027, 1, 5, 9, 0))
        let model = AboutModel(session: session(PreviewTimetable()), now: clock.read, appVersion: "0.1.0 (1)")

        await model.load()

        #expect(model.info?.feedVersion == 9001)
        #expect(model.info?.validFrom == ServiceDate(yyyymmdd: 20270104))
        #expect(model.info?.validTo == ServiceDate(yyyymmdd: 20270430))
        #expect(!model.isOutOfDate)
        #expect(model.errorMessage == nil)
        #expect(model.appVersion == "0.1.0 (1)")
    }

    @Test func outOfDateOnceTheLastDayHasPassedInAdelaide() async {
        let clock = TestClock(adelaide(2027, 4, 30, 23, 59))
        let model = AboutModel(session: session(PreviewTimetable()), now: clock.read)

        await model.load()
        #expect(!model.isOutOfDate)

        clock.now = adelaide(2027, 5, 1, 0, 1)
        await model.load()
        #expect(model.isOutOfDate)
    }

    @Test func reportsAnUnreadableTimetable() async {
        let model = AboutModel(session: session(PreviewTimetable(failure: .corruptBundle("bad page"))), now: { Date() })

        await model.load()

        #expect(model.info == nil)
        #expect(model.errorMessage == "The timetable file is damaged. Download it again.")
        #expect(!model.isOutOfDate)
    }

    @Test func readsTheNewTimetableAfterAnInstall() async {
        let session = TimetableSession(timetable: PreviewTimetable(), updater: PreviewUpdater()) { _ in
            FakeTimetable(validTo: ServiceDate(yyyymmdd: 20270815))
        }
        let model = AboutModel(session: session, now: { adelaide(2027, 1, 5, 9, 0) })
        await model.load()
        #expect(model.info?.validTo == ServiceDate(yyyymmdd: 20270430))

        await session.install()
        await model.load()

        #expect(model.info?.validTo == ServiceDate(yyyymmdd: 20270815))
    }

    @Test func attributionWording() {
        #expect(
            AboutModel.attribution
                == "Timetable data: Adelaide Metro – Department for Infrastructure and Transport, South Australia. Licensed under Creative Commons Attribution."
        )
        #expect(AboutModel.disclaimer == "Torrens is not affiliated with Adelaide Metro.")
    }
}
