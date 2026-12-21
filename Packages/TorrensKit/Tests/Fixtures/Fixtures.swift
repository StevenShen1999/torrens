import Foundation

/// Test data shared by the package's test targets. See README.md in this
/// folder for what the mini feed contains and how these files are rebuilt.
public enum Fixtures {
    /// A bundle compiled from pipeline/fixtures/gtfs-mini (feed version 9001).
    public static var miniBundle: URL { url("mini.sqlite") }
    /// The same bundle, xz-compressed, as the pipeline publishes it.
    public static var miniBundleXZ: URL { url("torrens-9001.sqlite.xz") }
    /// A manifest describing `miniBundleXZ` by relative URL.
    public static var manifest: URL { url("manifest.json") }

    private static func url(_ name: String) -> URL {
        Bundle.module.resourceURL!.appending(path: "Resources").appending(path: name)
    }
}
