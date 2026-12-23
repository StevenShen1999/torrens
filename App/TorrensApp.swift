import SwiftUI
import TorrensCore
import TorrensLive
import TorrensTimetable
import TorrensUI
import TorrensUpdate

@main
struct TorrensApp: App {
    @State private var services = AppServices.live()
    private let now = TorrensApp.clock()

    var body: some Scene {
        WindowGroup {
            RootView(now: now)
                .environment(services)
        }
    }

    /// The wall clock. With `TORRENS_NOW` set (ISO 8601, for example
    /// `2027-01-03T20:45:00Z`) the clock is shifted so that the app launches
    /// at that moment and ticks on from there. UI tests use it, because the
    /// fixture timetable covers fixed dates.
    static func clock() -> @Sendable () -> Date {
        guard let text = ProcessInfo.processInfo.environment["TORRENS_NOW"],
            let start = try? Date(text, strategy: .iso8601)
        else { return { Date() } }
        let shift = start.timeIntervalSinceNow
        return { Date().addingTimeInterval(shift) }
    }
}

extension AppServices {
    /// The real services. Launch environment variables, for tests and local runs:
    /// - `TORRENS_STATE_DIR`: folder for saved trips and the installed timetable
    ///   (default: Application Support/Torrens).
    /// - `TORRENS_MANIFEST_URL`: overrides the manifest URL from Info.plist.
    ///   `file://` works.
    /// - `TORRENS_BUNDLE_PATH`: opens this bundle file directly at launch.
    /// - `TORRENS_PREVIEW=1`: uses the in-memory preview services instead, so
    ///   the UI can be run without a timetable bundle.
    /// - `TORRENS_NOW`: see `TorrensApp.clock()`.
    /// - `TORRENS_LIVE_URL`: overrides the backend address from Info.plist.
    ///   Empty means no live data.
    static func live() -> AppServices {
        let environment = ProcessInfo.processInfo.environment
        if environment["TORRENS_PREVIEW"] == "1" { return .preview() }
        let stateDirectory =
            environment["TORRENS_STATE_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? URL.applicationSupportDirectory.appending(path: "Torrens", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)

        let manifestString =
            environment["TORRENS_MANIFEST_URL"]
            ?? Bundle.main.object(forInfoDictionaryKey: "TorrensManifestURL") as? String
            ?? ""
        let manifestURL = URL(string: manifestString) ?? URL(string: "https://example.invalid/manifest.json")!

        // Live data is optional: without an address the app is timetable only.
        let liveString =
            environment["TORRENS_LIVE_URL"]
            ?? Bundle.main.object(forInfoDictionaryKey: "TorrensLiveURL") as? String
            ?? ""
        let live = URL(string: liveString).flatMap { url in
            url.scheme?.hasPrefix("http") == true && url.host != nil ? LiveClient(baseURL: url) : nil
        }

        let services = AppServices(
            savedTrips: SavedTripStore(fileURL: stateDirectory.appending(path: "saved-trips.json")),
            updater: BundleUpdater(
                manifestURL: manifestURL,
                directory: stateDirectory.appending(path: "Timetable", directoryHint: .isDirectory)
            ),
            live: live,
            open: { try SQLiteTimetable(url: $0) }
        )
        if let path = environment["TORRENS_BUNDLE_PATH"] {
            try? services.openTimetable(at: URL(fileURLWithPath: path))
        }
        return services
    }
}
