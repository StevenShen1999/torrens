import Foundation
import Observation
import TorrensCore

/// The timetable the screens are reading, and the state of updating it.
/// Shared by the trips list and the About screen, so an update found on one
/// shows on the other, and every screen switches to a new timetable together.
@MainActor
@Observable
final class TimetableSession {
    enum UpdateState: Equatable {
        case idle
        case checking
        case upToDate(feedVersion: Int)
        case available(feedVersion: Int, bytes: Int)
        case installing(progress: Double)
        case installed
        case checkFailed(message: String)
        case installFailed(message: String)
    }

    /// The open timetable. Replaced after a successful install.
    private(set) var timetable: any TimetableQuerying
    /// Goes up by one each time `timetable` is replaced.
    private(set) var revision = 0
    private(set) var update: UpdateState = .idle

    private let updater: any BundleUpdating
    /// A quiet check is not repeated sooner than this. A new timetable comes
    /// out every few weeks, and each check is a request to the server.
    static let quietCheckInterval: TimeInterval = 6 * 60 * 60
    /// While the live backend says the timetable is outdated, the new one is
    /// looked for this often: it can take an hour or so to be published.
    static let catchUpInterval: TimeInterval = 10 * 60

    private let open: @MainActor (URL) throws -> any TimetableQuerying
    private let now: @Sendable () -> Date
    private var checkedQuietlyAt: Date?
    private var caughtUpAt: Date?
    private var isUpdatingQuietly = false

    /// - Parameters:
    ///   - now: The clock that spaces the quiet checks.
    ///   - open: Opens an installed bundle and returns the timetable to
    ///     switch to; the app goes through `AppServices.openTimetable(at:)`.
    init(
        timetable: any TimetableQuerying,
        updater: any BundleUpdating,
        now: @escaping @Sendable () -> Date = { Date() },
        open: @escaping @MainActor (URL) throws -> any TimetableQuerying
    ) {
        self.timetable = timetable
        self.updater = updater
        self.now = now
        self.open = open
    }

    private var isBusy: Bool {
        switch update {
        case .checking, .installing: true
        default: false
        }
    }

    /// The update nobody asked for: after the trips list appears, and when
    /// the app comes back after a long time. A new timetable is installed
    /// without asking, since the app is of little use on an old one and the
    /// download is small. Says nothing when there is no update or the check
    /// fails; a failed install shows, so that it can be tried again. Once it
    /// has run, it does nothing for `quietCheckInterval`: an app that stays
    /// open for days still gets a new timetable.
    func checkQuietly() async {
        if let checkedQuietlyAt, now().timeIntervalSince(checkedQuietlyAt) < Self.quietCheckInterval { return }
        if await updateQuietly() { checkedQuietlyAt = now() }
    }

    /// The live backend has moved on to a newer timetable than the one
    /// installed, so there are no live times until the app has it too. Looks
    /// for it now, whenever the last quiet check was, and installs it. Call
    /// it as often as you like: it asks at most every `catchUpInterval`.
    func catchUp() async {
        if let caughtUpAt, now().timeIntervalSince(caughtUpAt) < Self.catchUpInterval { return }
        if await updateQuietly() {
            caughtUpAt = now()
            checkedQuietlyAt = caughtUpAt
        }
    }

    /// Checks, and installs what it finds. `false` when it did not get to
    /// an answer, so that the caller tries again sooner.
    private func updateQuietly() async -> Bool {
        guard !isBusy, !isUpdatingQuietly else { return false }
        isUpdatingQuietly = true
        defer { isUpdatingQuietly = false }
        let status = try? await updater.check()
        // Leaving the screen cancels its task mid-check. That check did not
        // happen: leave it for the next time.
        guard !Task.isCancelled, let status, !isBusy else { return false }
        guard case .available = status else { return true }
        // Not in the caller's task: leaving the screen must not stop a
        // download half way.
        await Task { await install() }.value
        return update == .installed
    }

    /// The "Check for update" button: reports every outcome.
    func check() async {
        guard !isBusy else { return }
        update = .checking
        do {
            switch try await updater.check() {
            case .upToDate(let feedVersion):
                update = .upToDate(feedVersion: feedVersion)
            case .available(let feedVersion, let bytes):
                update = .available(feedVersion: feedVersion, bytes: bytes)
            }
        } catch {
            update = .checkFailed(message: error.localizedDescription)
        }
    }

    /// Downloads and installs the newest timetable, then switches to it. The
    /// current timetable stays in use if anything fails.
    func install() async {
        guard !isBusy else { return }
        update = .installing(progress: 0)
        do {
            let url = try await updater.install { [weak self] value in
                Task { @MainActor in self?.report(progress: value) }
            }
            timetable = try open(url)
            revision += 1
            update = .installed
        } catch {
            update = .installFailed(message: error.localizedDescription)
        }
    }

    private func report(progress value: Double) {
        guard case .installing(let current) = update else { return }
        update = .installing(progress: min(max(current, value), 1))
    }
}
