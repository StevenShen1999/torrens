import Foundation
import Observation

/// The app's shared services, placed in the SwiftUI environment by the app
/// target. Views read `timetable`; it is `nil` until a bundle is installed.
@MainActor
@Observable
public final class AppServices {
    /// The open timetable, or `nil` before the first download.
    public private(set) var timetable: (any TimetableQuerying)?
    public let savedTrips: SavedTripStore
    public let updater: any BundleUpdating

    private let open: @Sendable (URL) throws -> any TimetableQuerying

    /// - Parameter open: Opens a bundle file as a timetable. The app passes
    ///   `SQLiteTimetable.init(url:)`.
    public init(
        timetable: (any TimetableQuerying)? = nil,
        savedTrips: SavedTripStore,
        updater: any BundleUpdating,
        open: @escaping @Sendable (URL) throws -> any TimetableQuerying
    ) {
        self.timetable = timetable
        self.savedTrips = savedTrips
        self.updater = updater
        self.open = open
    }

    /// Opens the already-installed bundle, if there is one and nothing is open
    /// yet. Call once at launch; afterwards `timetable == nil` means the
    /// first-run download is needed.
    public func bootstrap() async {
        guard timetable == nil, let url = await updater.installedBundle() else { return }
        try? openTimetable(at: url)
    }

    /// Switches to the bundle at `url`. Call with the result of
    /// `updater.install()`.
    public func openTimetable(at url: URL) throws {
        timetable = try open(url)
    }
}
