import Foundation
import Testing
import TorrensCore
import TorrensFixtures

@testable import TorrensUpdate

@Suite struct FirstInstallTests {
    @Test func installsFromAFileManifest() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let updater = box.updater()

        #expect(await updater.installedBundle() == nil)
        #expect(try await updater.check() == .available(feedVersion: 9001, bytes: 2892))

        let file = try await updater.install()
        #expect(file == box.bundleFile(9001))
        #expect(try Data(contentsOf: file) == Data(contentsOf: Fixtures.miniBundle))
        #expect(await updater.installedBundle() == file)
        #expect(try await updater.check() == .upToDate(feedVersion: 9001))
        #expect(box.stateFiles() == ["installed.json", "torrens-9001.sqlite"])
    }

    @Test func secondInstallDoesNotDownloadAgain() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let updater = box.updater()
        let file = try await updater.install()

        // With the download gone, only the installed copy can satisfy this.
        try FileManager.default.removeItem(at: box.publishedDownload(9001))
        let before = box.state()
        let progress = ProgressLog()
        #expect(try await updater.install { progress.record($0) } == file)
        #expect(box.state() == before)
        #expect(progress.values == [0, 1])
    }

    @Test func newUpdaterSeesTheInstalledBundle() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let file = try await box.updater().install()

        let relaunched = box.updater()
        #expect(await relaunched.installedBundle() == file)
        #expect(try await relaunched.check() == .upToDate(feedVersion: 9001))
        #expect(try Data(contentsOf: file) == Data(contentsOf: Fixtures.miniBundle))
    }

    @Test func createsTheDirectoryAndKeepsItOutOfBackups() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        #expect(!FileManager.default.fileExists(atPath: box.directory.path))

        _ = try await box.updater().install()
        let values = try box.directory.resourceValues(forKeys: [.isDirectoryKey, .isExcludedFromBackupKey])
        #expect(values.isDirectory == true)
        #expect(values.isExcludedFromBackup == true)
        // Nothing lands outside the updater's directory.
        #expect(try FileManager.default.contentsOfDirectory(atPath: box.root.appending(path: "state").path) == ["Timetable"])
    }

    @Test func reportsProgressFromZeroToOne() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let progress = ProgressLog()
        _ = try await box.updater().install { progress.record($0) }
        #expect(progress.isWellFormed, "\(progress.values)")
    }

    @Test func acceptsAnAbsoluteBundleURL() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        // Move the download away from the manifest and point at it in full.
        let elsewhere = box.root.appending(path: "elsewhere.xz")
        try FileManager.default.moveItem(at: box.publishedDownload(9001), to: elsewhere)
        try box.editManifest { $0.bundle.url = elsewhere.absoluteString }

        let file = try await box.updater().install()
        #expect(try Data(contentsOf: file) == Data(contentsOf: Fixtures.miniBundle))
    }

    @Test func acceptsUppercaseChecksums() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.editManifest {
            $0.bundle.sha256 = $0.bundle.sha256.uppercased()
            $0.bundle.uncompressedSHA256 = $0.bundle.uncompressedSHA256.uppercased()
        }
        let updater = box.updater()
        let file = try await updater.install()
        // The stored copy still counts as intact, so nothing is fetched again.
        try FileManager.default.removeItem(at: box.publishedDownload(9001))
        #expect(try await updater.install() == file)
    }
}

@Suite struct UpgradeTests {
    @Test func switchesToANewerVersionAndCleansUpAtTheNextLaunch() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let updater = box.updater()
        let old = try await updater.install()

        let newBundle = try Release.bundle(padding: 4096)
        let release = try box.publish(feedVersion: 9002, bundle: newBundle)
        #expect(try await updater.check() == .available(feedVersion: 9002, bytes: release.download.count))

        let new = try await updater.install()
        #expect(new == box.bundleFile(9002))
        #expect(try Data(contentsOf: new) == newBundle)
        #expect(await updater.installedBundle() == new)
        #expect(try await updater.check() == .upToDate(feedVersion: 9002))
        // The app may still have the old file open, so it has to survive.
        #expect(try Data(contentsOf: old) == Data(contentsOf: Fixtures.miniBundle))
        #expect(box.stateFiles() == ["installed.json", "torrens-9001.sqlite", "torrens-9002.sqlite"])

        let relaunched = box.updater()
        #expect(box.stateFiles() == ["installed.json", "torrens-9002.sqlite"])
        #expect(await relaunched.installedBundle() == new)
    }

    @Test func aLaterInstallRemovesTheVersionBeforeLast() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let updater = box.updater()
        _ = try await updater.install()
        try box.publish(feedVersion: 9002, bundle: Release.bundle(padding: 4096))
        _ = try await updater.install()
        try box.publish(feedVersion: 9003, bundle: Release.bundle(padding: 8192))
        let newest = try await updater.install()

        #expect(newest == box.bundleFile(9003))
        #expect(box.stateFiles() == ["installed.json", "torrens-9002.sqlite", "torrens-9003.sqlite"])
    }

    @Test func cleanupLeavesTheCurrentBundleAndForeignFilesAlone() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        _ = try await box.updater().install()
        for name in ["torrens-9000.sqlite", "torrens-9000.sqlite-wal", "torrens-9002.sqlite.ABC.tmp", "torrens-9001.sqlite-shm", "notes.txt"] {
            try Data("x".utf8).write(to: box.directory.appending(path: name))
        }

        _ = box.updater()
        #expect(box.stateFiles() == ["installed.json", "notes.txt", "torrens-9001.sqlite", "torrens-9001.sqlite-shm"])
    }

    @Test func anOlderManifestDoesNotDowngrade() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let updater = box.updater()
        try box.publish(feedVersion: 9002, bundle: Release.bundle(padding: 4096))
        let file = try await updater.install()

        try box.publish(.fixture())
        #expect(try await updater.check() == .upToDate(feedVersion: 9002))
        #expect(try await updater.install() == file)
        #expect(box.stateFiles() == ["installed.json", "torrens-9002.sqlite"])
    }

    @Test func aDamagedRecordCountsAsNothingInstalled() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let updater = box.updater()
        _ = try await updater.install()
        try Data("{ not json".utf8).write(to: box.recordURL)

        #expect(await updater.installedBundle() == nil)
        #expect(try await updater.check() == .available(feedVersion: 9001, bytes: 2892))
        let file = try await updater.install()
        #expect(await updater.installedBundle() == file)
        #expect(try Data(contentsOf: file) == Data(contentsOf: Fixtures.miniBundle))
    }

    @Test func aMissingBundleFileCountsAsNothingInstalled() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let updater = box.updater()
        let file = try await updater.install()
        try FileManager.default.removeItem(at: file)

        #expect(await updater.installedBundle() == nil)
        #expect(await box.updater().installedBundle() == nil)
        #expect(try await updater.check() == .available(feedVersion: 9001, bytes: 2892))
        #expect(try await updater.install() == file)
        #expect(try Data(contentsOf: file) == Data(contentsOf: Fixtures.miniBundle))
    }

    @Test func aDamagedBundleOfTheSameVersionIsDownloadedAgain() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let updater = box.updater()
        let file = try await updater.install()
        try Data(repeating: 0, count: 73728).write(to: file)

        #expect(try await updater.install() == file)
        #expect(try Data(contentsOf: file) == Data(contentsOf: Fixtures.miniBundle))
        #expect(box.stateFiles() == ["installed.json", "torrens-9001.sqlite"])
    }
}

/// Ways a published release can be wrong. Each is applied to a freshly
/// published version 9002.
enum Breakage: CaseIterable, Sendable {
    case corruptedDownload
    case truncatedDownload
    case longerDownload
    case wrongBytes
    case wrongSHA256
    case wrongUncompressedBytes
    case wrongUncompressedSHA256
    case schemaVersion3
    case schemaVersion3WithAnotherShape
    case manifestNotJSON
    case manifestMissingFields
    case manifestMissing
    case bundleMissing
    case bundleAddressNotAllowed
    case downloadNotXZ
    case bundleNotSQLite

    var expected: Failure {
        switch self {
        case .corruptedDownload, .truncatedDownload, .longerDownload: .checksumMismatch
        case .wrongBytes, .wrongSHA256, .wrongUncompressedBytes, .wrongUncompressedSHA256: .checksumMismatch
        case .schemaVersion3, .schemaVersion3WithAnotherShape: .unsupportedSchema(3)
        case .manifestNotJSON, .manifestMissingFields, .bundleAddressNotAllowed: .badManifest
        case .manifestMissing, .bundleMissing: .download
        case .downloadNotXZ, .bundleNotSQLite: .corruptBundle
        }
    }

    /// Whether `check()` already fails, because the manifest itself is wrong.
    var breaksCheck: Bool {
        switch self {
        case .schemaVersion3, .schemaVersion3WithAnotherShape, .manifestNotJSON, .manifestMissingFields, .manifestMissing: true
        default: false
        }
    }

    func apply(to box: Sandbox) throws {
        let download = box.publishedDownload(9002)
        switch self {
        case .corruptedDownload:
            var data = try Data(contentsOf: download)
            data[data.count / 2] ^= 0xFF
            try data.write(to: download)
        case .truncatedDownload:
            try Data(contentsOf: download).dropLast(10).write(to: download)
        case .longerDownload:
            try (Data(contentsOf: download) + Data(repeating: 0, count: 10)).write(to: download)
        case .wrongBytes:
            try box.editManifest { $0.bundle.bytes += 1 }
        case .wrongSHA256:
            try box.editManifest { $0.bundle.sha256 = String(repeating: "0", count: 64) }
        case .wrongUncompressedBytes:
            try box.editManifest { $0.bundle.uncompressedBytes += 1 }
        case .wrongUncompressedSHA256:
            try box.editManifest { $0.bundle.uncompressedSHA256 = String(repeating: "0", count: 64) }
        case .schemaVersion3:
            try box.editManifest { $0.schemaVersion = 3 }
        case .schemaVersion3WithAnotherShape:
            try Data(#"{"schema_version": 3, "bundles": []}"#.utf8).write(to: box.manifestURL)
        case .manifestNotJSON:
            try Data("<html>Not Found</html>".utf8).write(to: box.manifestURL)
        case .manifestMissingFields:
            try Data(#"{"schema_version": 2, "feed_version": 9002}"#.utf8).write(to: box.manifestURL)
        case .manifestMissing:
            try FileManager.default.removeItem(at: box.manifestURL)
        case .bundleMissing:
            try FileManager.default.removeItem(at: download)
        case .bundleAddressNotAllowed:
            try box.editManifest { $0.bundle.url = "ftp://files.test/torrens-9002.sqlite.xz" }
        case .downloadNotXZ:
            let plain = try Release.bundle(padding: 4096)
            try plain.write(to: download)
            try box.editManifest {
                $0.bundle.bytes = plain.count
                $0.bundle.sha256 = sha256(plain)
            }
        case .bundleNotSQLite:
            try box.publish(feedVersion: 9002, bundle: Data(repeating: 0x41, count: 5000))
        }
    }
}

@Suite struct FailureTests {
    @Test(arguments: Breakage.allCases, [false, true])
    func aFailedInstallChangesNothing(breakage: Breakage, afterAnInstall: Bool) async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let updater = box.updater()
        if afterAnInstall { _ = try await updater.install() }
        let before = box.state()
        #expect(before.keys.sorted() == (afterAnInstall ? ["installed.json", "torrens-9001.sqlite"] : []))

        let good = try box.publish(feedVersion: 9002, bundle: Release.bundle(padding: 4096))
        try breakage.apply(to: box)

        let error = await #expect(throws: TorrensError.self) { try await updater.install() }
        #expect(breakage.expected.matches(error), "\(String(describing: error))")
        // Same files with the same bytes: the previous bundle and its record
        // are untouched and no temporary file is left.
        #expect(box.state() == before)
        #expect(await updater.installedBundle() == (afterAnInstall ? box.bundleFile(9001) : nil))

        if breakage.breaksCheck {
            let checkError = await #expect(throws: TorrensError.self) { try await updater.check() }
            #expect(breakage.expected.matches(checkError), "\(String(describing: checkError))")
        } else {
            #expect(try await updater.check() == .available(feedVersion: 9002, bytes: box.currentManifest().bundle.bytes))
        }

        // Once the release is fixed, the same updater installs it.
        try box.publish(good)
        #expect(try await updater.install() == box.bundleFile(9002))
        #expect(try await updater.check() == .upToDate(feedVersion: 9002))
    }

    @Test func aBundleTheReaderCannotOpenIsNotInstalled() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let updater = box.updater()
        let current = try await updater.install()
        let before = box.state()

        // Published with correct checksums and a manifest that says schema 2,
        // but the file itself is in a schema this app does not read.
        try box.publish(feedVersion: 9002, bundle: Release.bundle(schemaVersion: 3))
        let error = await #expect(throws: TorrensError.self) { try await updater.install() }
        #expect(error == .unsupportedSchema(found: 3), "\(String(describing: error))")
        #expect(box.state() == before)

        // The next launch still has the old timetable, and the bad release
        // still counts as not installed.
        let relaunched = box.updater()
        #expect(await relaunched.installedBundle() == current)
        #expect(try await relaunched.check() == .available(feedVersion: 9002, bytes: box.currentManifest().bundle.bytes))
    }

    @Test func aFileThatIsNotATimetableIsNotInstalled() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        // A SQLite header followed by noise passes every checksum.
        try box.publish(feedVersion: 9002, bundle: BundleVerifier.sqliteHeader + Data(repeating: 7, count: 8192))
        let updater = box.updater()

        let error = await #expect(throws: TorrensError.self) { try await updater.install() }
        #expect(Failure.corruptBundle.matches(error), "\(String(describing: error))")
        #expect(await updater.installedBundle() == nil)
        #expect(box.stateFiles() == [])
    }

    @Test func aBundleInstalledByAnotherAppVersionCountsAsNothingInstalled() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        _ = try await box.updater().install()
        // What an app that read schema 3 would have left behind.
        var record = try JSONDecoder().decode(BundleManifest.self, from: Data(contentsOf: box.recordURL))
        record.schemaVersion = 3
        try JSONEncoder().encode(record).write(to: box.recordURL)

        let updater = box.updater()
        #expect(await updater.installedBundle() == nil)
        #expect(try await updater.check() == .available(feedVersion: 9001, bytes: box.currentManifest().bundle.bytes))
        #expect(try await updater.install() == box.bundleFile(9001))
        #expect(await updater.installedBundle() == box.bundleFile(9001))
    }

    @Test func aRecordThatCannotBeWrittenLeavesNoNewBundleBehind() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        // A folder with something in it sits where the record belongs, so the
        // very last step of the install fails.
        try FileManager.default.createDirectory(at: box.recordURL, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: box.recordURL.appending(path: "in-the-way"))
        let updater = box.updater()

        let error = await #expect(throws: TorrensError.self) { try await updater.install() }
        #expect(Failure.download.matches(error), "\(String(describing: error))")
        #expect(try FileManager.default.contentsOfDirectory(atPath: box.directory.path) == ["installed.json"])
        #expect(await updater.installedBundle() == nil)
    }
}

extension Sandbox {
    func currentManifest() throws -> BundleManifest {
        try JSONDecoder().decode(BundleManifest.self, from: Data(contentsOf: manifestURL))
    }
}

@Suite struct HTTPTests {
    private func updater(_ server: StubServer, _ box: Sandbox) -> BundleUpdater {
        BundleUpdater(manifestURL: server.manifestURL, directory: box.directory, session: server.session)
    }

    @Test func installsOverHTTPResolvingARelativeBundleURL() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let server = StubServer()
        try server.serve(.fixture())
        let updater = updater(server, box)

        #expect(try await updater.check() == .available(feedVersion: 9001, bytes: 2892))
        let progress = ProgressLog()
        let file = try await updater.install { progress.record($0) }
        #expect(try Data(contentsOf: file) == Data(contentsOf: Fixtures.miniBundle))
        #expect(await updater.installedBundle() == file)
        #expect(progress.isWellFormed, "\(progress.values)")
        #expect(server.requests("torrens/torrens-9001.sqlite.xz") == 1)

        #expect(try await updater.check() == .upToDate(feedVersion: 9001))
        #expect(try await updater.install() == file)
        #expect(server.requests("torrens/torrens-9001.sqlite.xz") == 1)
        #expect(server.requests("torrens/manifest.json") == 4)
    }

    @Test func installsFromAnAbsoluteBundleURLOnAnotherHost() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let server = StubServer()
        let files = StubServer()
        var release = try Release.fixture()
        release.manifest.bundle.url = files.url("downloads/bundle.xz").absoluteString
        files.serve("downloads/bundle.xz", body: release.download)
        server.serve("torrens/manifest.json", body: release.manifestData)

        let file = try await updater(server, box).install()
        #expect(try Data(contentsOf: file) == Data(contentsOf: Fixtures.miniBundle))
        #expect(files.requests("downloads/bundle.xz") == 1)
    }

    @Test func upgradesOverHTTPWithByteProgress() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let server = StubServer()
        try server.serve(.fixture())
        let updater = updater(server, box)
        _ = try await updater.install()

        let bundle = try Release.incompressibleBundle(bytes: 300_000)
        let release = try Release.make(feedVersion: 9002, bundle: bundle)
        server.serve(release)
        #expect(try await updater.check() == .available(feedVersion: 9002, bytes: release.download.count))

        let progress = ProgressLog()
        let file = try await updater.install { progress.record($0) }
        #expect(try Data(contentsOf: file) == bundle)
        #expect(progress.isWellFormed, "\(progress.values)")
        // 0, 0.95 and 1 are always there; the rest are steps of the download.
        #expect(progress.values.count > 6, "\(progress.values)")
        #expect(box.stateFiles() == ["installed.json", "torrens-9001.sqlite", "torrens-9002.sqlite"])
    }

    @Test(arguments: [404, 500])
    func aManifestErrorStatusFailsAndChangesNothing(status: Int) async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let server = StubServer()
        try server.serve(.fixture())
        let updater = updater(server, box)
        _ = try await updater.install()
        let before = box.state()

        server.serve("torrens/manifest.json", status: status, body: Data("<html>Oops</html>".utf8))
        let checkError = await #expect(throws: TorrensError.self) { try await updater.check() }
        #expect(checkError == .download("The server answered with status \(status)."))
        let installError = await #expect(throws: TorrensError.self) { try await updater.install() }
        #expect(installError == .download("The server answered with status \(status)."))
        #expect(box.state() == before)
        #expect(await updater.installedBundle() == box.bundleFile(9001))
    }

    @Test(arguments: [404, 500], [false, true])
    func aDownloadErrorStatusFailsAndChangesNothing(status: Int, afterAnInstall: Bool) async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let server = StubServer()
        try server.serve(.fixture())
        let updater = updater(server, box)
        if afterAnInstall { _ = try await updater.install() }
        let before = box.state()

        // The error page is as long as the manifest says the download is, so
        // only the status can give it away.
        let release = try Release.make(feedVersion: 9002, bundle: Release.bundle(padding: 4096))
        server.serve(release)
        server.serve("torrens/\(release.fileName)", status: status, body: Data(repeating: 0x20, count: release.download.count))

        #expect(try await updater.check() == .available(feedVersion: 9002, bytes: release.download.count))
        let error = await #expect(throws: TorrensError.self) { try await updater.install() }
        #expect(error == .download("The server answered with status \(status)."))
        #expect(box.state() == before)
        #expect(await updater.installedBundle() == (afterAnInstall ? box.bundleFile(9001) : nil))

        server.serve(release)
        #expect(try await updater.install() == box.bundleFile(9002))
    }

    @Test func anUnreachableServerFailsWithADownloadError() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let server = StubServer()
        let updater = updater(server, box)

        let checkError = await #expect(throws: TorrensError.self) { try await updater.check() }
        #expect(Failure.download.matches(checkError), "\(String(describing: checkError))")
        let installError = await #expect(throws: TorrensError.self) { try await updater.install() }
        #expect(Failure.download.matches(installError), "\(String(describing: installError))")
        #expect(box.state().isEmpty)
    }

    @Test func aCorruptedHTTPDownloadFailsAndChangesNothing() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let server = StubServer()
        var release = try Release.fixture()
        release.download[release.download.count / 2] ^= 0xFF
        server.serve(release)
        let updater = updater(server, box)

        await #expect(throws: TorrensError.checksumMismatch) { try await updater.install() }
        #expect(box.state().isEmpty)
    }

    @Test func anOversizedHTTPDownloadIsCutOff() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let server = StubServer()
        var release = try Release.fixture()
        release.download += Data(repeating: 0, count: 1_000_000)
        server.serve(release)

        await #expect(throws: TorrensError.checksumMismatch) { try await updater(server, box).install() }
        #expect(box.state().isEmpty)
    }

    @Test func aRemoteManifestMayNotPointAtALocalFile() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let server = StubServer()
        var release = try Release.fixture()
        release.manifest.bundle.url = box.publishedDownload(9001).absoluteString
        server.serve(release)

        let error = await #expect(throws: TorrensError.self) { try await updater(server, box).install() }
        #expect(Failure.badManifest.matches(error), "\(String(describing: error))")
        #expect(box.state().isEmpty)
    }

    @Test func installsAtTheSameTimeShareOneDownload() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let server = StubServer()
        try server.serve(.fixture())
        let updater = updater(server, box)

        async let first = updater.install()
        async let second = updater.install()
        async let third = updater.install()
        let files = try await [first, second, third]
        #expect(files == Array(repeating: box.bundleFile(9001), count: 3))
        #expect(server.requests("torrens/torrens-9001.sqlite.xz") == 1)
        #expect(box.stateFiles() == ["installed.json", "torrens-9001.sqlite"])
    }
}
