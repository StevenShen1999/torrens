import Foundation
import TorrensCore

/// Downloads and installs timetable bundles described by a manifest.
///
/// Foundation stub: the `update` slice replaces this file. The type name and
/// initialiser are fixed by the contract; the app target calls them.
public actor BundleUpdater: BundleUpdating {
    /// - Parameters:
    ///   - manifestURL: Where `manifest.json` lives. `file://` URLs must work.
    ///   - directory: A folder this updater owns, for the installed bundle and
    ///     its bookkeeping. Created if missing.
    public init(manifestURL: URL, directory: URL, session: URLSession = .shared) {}

    public func installedBundle() async -> URL? { nil }
    public func check() async throws -> UpdateStatus { throw TorrensError.notImplemented }
    public func install(progress: (@Sendable (Double) -> Void)?) async throws -> URL { throw TorrensError.notImplemented }
}
