import Foundation
import TorrensCore

/// The files in the updater's directory: bundles, one per version, and the
/// record of which one is installed.
struct BundleStore: Sendable {
    struct Installed: Sendable {
        var manifest: BundleManifest
        var file: URL
    }

    let directory: URL

    private var recordURL: URL { directory.appending(path: "installed.json") }

    func bundleURL(feedVersion: Int) -> URL {
        directory.appending(path: "torrens-\(feedVersion).sqlite")
    }

    /// Creates the directory and keeps it out of backups: the bundle can
    /// always be downloaded again.
    func prepare() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var folder = directory
        try? folder.setResourceValues(values)
    }

    /// The recorded bundle, if its file still exists. A missing or damaged
    /// record counts as nothing installed, and so does a bundle in a schema
    /// this app cannot read (one left behind by another version of the app).
    func installed() -> Installed? {
        guard let data = try? Data(contentsOf: recordURL), let manifest = try? JSONDecoder().decode(BundleManifest.self, from: data),
            manifest.schemaVersion == BundleSchema.supportedVersion
        else {
            return nil
        }
        let file = bundleURL(feedVersion: manifest.feedVersion)
        guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
        return Installed(manifest: manifest, file: file)
    }

    /// Whether the installed file still has the size and SHA-256 it was
    /// installed with.
    func isIntact(_ installed: Installed) -> Bool {
        guard let data = try? Data(contentsOf: installed.file, options: .mappedIfSafe) else { return false }
        let expected = installed.manifest.bundle
        return data.count == expected.uncompressedBytes && BundleVerifier.sha256(of: data) == expected.uncompressedSHA256.lowercased()
    }

    /// Makes `bundle` the installed one and returns its file.
    ///
    /// The bundle goes to a temporary file in the same folder, is checked to
    /// be a timetable in the schema this app reads, is moved to its final
    /// name, and only then is the record replaced, atomically. If a step
    /// fails, the record still names the previous bundle and nothing new is
    /// left behind.
    ///
    /// - Throws: `TorrensError.corruptBundle` or `.unsupportedSchema` when the
    ///   reader could not open the bundle; any other error is a file error.
    func install(_ bundle: Data, manifest: BundleManifest) throws -> URL {
        let files = FileManager.default
        let destination = bundleURL(feedVersion: manifest.feedVersion)
        let temporary = directory.appending(path: "\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        // Only a damaged copy of this same version can be the current bundle
        // here; an intact one is never downloaded again.
        let repairsCurrent = installed()?.file == destination
        var placed = false
        do {
            try bundle.write(to: temporary)
            let handle = try FileHandle(forWritingTo: temporary)
            try handle.synchronize()
            try handle.close()
            // The checksums only prove this is the published file. Installing
            // one the reader cannot open would strand the app without a
            // timetable at the next launch.
            let schema = try BundleProbe.schemaVersion(of: temporary)
            guard schema == BundleSchema.supportedVersion else { throw TorrensError.unsupportedSchema(found: schema) }
            if files.fileExists(atPath: destination.path) {
                try files.removeItem(at: destination)
            }
            try files.moveItem(at: temporary, to: destination)
            placed = true
            try JSONEncoder().encode(manifest).write(to: recordURL, options: .atomic)
            return destination
        } catch {
            try? files.removeItem(at: temporary)
            if placed && !repairsCurrent {
                try? files.removeItem(at: destination)
            }
            throw error
        }
    }

    /// Removes bundle files of other versions and unfinished temporary files.
    ///
    /// Keeps the installed bundle, SQLite's side files for it, the record, and
    /// anything this type did not name.
    func removeStaleFiles() {
        let files = FileManager.default
        let current = installed()?.file.lastPathComponent
        let names = (try? files.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix("torrens-") && name.contains(".sqlite") {
            if let current, name == current || name.hasPrefix(current + "-") { continue }
            try? files.removeItem(at: directory.appending(path: name))
        }
    }
}
