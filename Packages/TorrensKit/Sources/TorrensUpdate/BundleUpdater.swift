import Foundation
import TorrensCore

/// Keeps the timetable bundle in `directory` current with a published manifest.
///
/// The updater owns `directory` and lays it out like this:
/// - `torrens-<feed_version>.sqlite`: one bundle file per version.
/// - `installed.json`: the manifest of the installed bundle. It is written
///   last, so it only ever names a complete, verified file.
///
/// An install never touches the bundle that was current when it began, because
/// the app may still have it open in SQLite. Files of older versions are
/// removed when an updater is created (a launch) and at the start of the next
/// download. Use one updater per directory.
public actor BundleUpdater: BundleUpdating {
    private let manifestURL: URL
    private let store: BundleStore
    private let downloader: Downloader
    /// The install in flight, shared by callers that arrive while it runs.
    private var running: Task<URL, any Error>?

    /// - Parameters:
    ///   - manifestURL: Where `manifest.json` lives. `file://` URLs must work.
    ///   - directory: A folder this updater owns, for the installed bundle and
    ///     its bookkeeping. Created if missing.
    public init(manifestURL: URL, directory: URL, session: URLSession = .shared) {
        self.manifestURL = manifestURL
        self.store = BundleStore(directory: directory)
        self.downloader = Downloader(session: session)
        // Nothing has a bundle open this early, so leftovers can go.
        try? store.prepare()
        store.removeStaleFiles()
    }

    public func installedBundle() async -> URL? {
        store.installed()?.file
    }

    public func check() async throws -> UpdateStatus {
        let manifest = try await fetchManifest()
        if let installed = store.installed(), installed.manifest.feedVersion >= manifest.feedVersion {
            return .upToDate(feedVersion: installed.manifest.feedVersion)
        }
        return .available(feedVersion: manifest.feedVersion, bytes: manifest.bundle.bytes)
    }

    public func install(progress: (@Sendable (Double) -> Void)?) async throws -> URL {
        if let running {
            // Two installs at once would fight over the same files. Join the
            // one that is already under way.
            progress?(0)
            let url = try await running.value
            progress?(1)
            return url
        }
        let task = Task { try await self.performInstall(progress: progress) }
        running = task
        defer { running = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func performInstall(progress: (@Sendable (Double) -> Void)?) async throws -> URL {
        progress?(0)
        let manifest = try await fetchManifest()
        // Same rule as `check()`: an older manifest never replaces a newer
        // bundle that is still good.
        if let installed = store.installed(), installed.manifest.feedVersion >= manifest.feedVersion, store.isIntact(installed) {
            progress?(1)
            return installed.file
        }

        let source = try bundleURL(for: manifest)
        do {
            try store.prepare()
        } catch {
            throw TorrensError.download(error.localizedDescription)
        }
        store.removeStaleFiles()

        let download: Data
        do {
            // The download takes the first 90% of the progress bar.
            download = try await downloader.data(from: source, limit: manifest.bundle.bytes) { progress?(0.9 * $0) }
        } catch is Downloader.TooLarge {
            throw TorrensError.checksumMismatch
        }
        let bundle = try BundleVerifier.unpack(download, describedBy: manifest.bundle)
        progress?(0.95)

        try Task.checkCancellation()
        let file: URL
        do {
            file = try store.install(bundle, manifest: manifest)
        } catch let error as TorrensError {
            throw error
        } catch {
            throw TorrensError.download(error.localizedDescription)
        }
        progress?(1)
        return file
    }

    /// Fetches and decodes the manifest, refusing a schema this app cannot read.
    private func fetchManifest() async throws -> BundleManifest {
        let data: Data
        do {
            data = try await downloader.data(from: manifestURL, limit: Self.manifestByteLimit)
        } catch is Downloader.TooLarge {
            throw TorrensError.badManifest("The manifest is too large.")
        }
        // Read the schema version on its own first: a newer schema may change
        // the rest of the manifest, and that should read as "update the app".
        guard let probe = try? JSONDecoder().decode(SchemaProbe.self, from: data) else {
            throw TorrensError.badManifest("The manifest is not valid JSON or has no schema version.")
        }
        guard probe.schemaVersion == BundleSchema.supportedVersion else {
            throw TorrensError.unsupportedSchema(found: probe.schemaVersion)
        }
        do {
            return try JSONDecoder().decode(BundleManifest.self, from: data)
        } catch {
            throw TorrensError.badManifest("The manifest is missing fields.")
        }
    }

    /// The download address: absolute, or relative to the manifest's own URL.
    ///
    /// The manifest URL as configured is the base, not wherever a redirect
    /// led, so a bare file name stays next to `releases/latest/download/`.
    private func bundleURL(for manifest: BundleManifest) throws -> URL {
        guard let url = URL(string: manifest.bundle.url, relativeTo: manifestURL)?.absoluteURL, let scheme = url.scheme?.lowercased() else {
            throw TorrensError.badManifest("The bundle address is not a URL.")
        }
        switch scheme {
        case "https", "http":
            return url
        case "file" where manifestURL.isFileURL:
            // Only a local manifest may point at local files.
            return url
        default:
            throw TorrensError.badManifest("The bundle address is not allowed.")
        }
    }

    private static let manifestByteLimit = 1 << 20

    private struct SchemaProbe: Decodable {
        var schemaVersion: Int

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
        }
    }
}
