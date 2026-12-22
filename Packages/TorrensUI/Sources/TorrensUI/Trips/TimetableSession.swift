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
    private let open: @MainActor (URL) throws -> any TimetableQuerying
    private var hasCheckedQuietly = false

    /// - Parameter open: Opens an installed bundle and returns the timetable
    ///   to switch to; the app goes through `AppServices.openTimetable(at:)`.
    init(
        timetable: any TimetableQuerying,
        updater: any BundleUpdating,
        open: @escaping @MainActor (URL) throws -> any TimetableQuerying
    ) {
        self.timetable = timetable
        self.updater = updater
        self.open = open
    }

    private var isBusy: Bool {
        switch update {
        case .checking, .installing: true
        default: false
        }
    }

    /// The background check after the trips list appears. Runs once, reports
    /// only an available update, and says nothing when the check fails.
    func checkQuietly() async {
        guard !hasCheckedQuietly, update == .idle else { return }
        let status = try? await updater.check()
        // Opening a trip cancels the list's task mid-check. That check did not
        // happen: leave it for the next time the list appears.
        guard !Task.isCancelled else { return }
        hasCheckedQuietly = true
        guard let status, update == .idle else { return }
        if case .available(let feedVersion, let bytes) = status {
            update = .available(feedVersion: feedVersion, bytes: bytes)
        }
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
