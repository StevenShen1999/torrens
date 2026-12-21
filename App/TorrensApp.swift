import SwiftUI
import TorrensCore
import TorrensTimetable
import TorrensUI
import TorrensUpdate

@main
struct TorrensApp: App {
    @State private var services = AppServices.live()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(services)
        }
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

        let services = AppServices(
            savedTrips: SavedTripStore(fileURL: stateDirectory.appending(path: "saved-trips.json")),
            updater: BundleUpdater(
                manifestURL: manifestURL,
                directory: stateDirectory.appending(path: "Timetable", directoryHint: .isDirectory)
            ),
            open: { try SQLiteTimetable(url: $0) }
        )
        if let path = environment["TORRENS_BUNDLE_PATH"] {
            try? services.openTimetable(at: URL(fileURLWithPath: path))
        }
        return services
    }
}
