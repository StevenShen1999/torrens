import CryptoKit
import Foundation
import SQLite3
import Synchronization
import TorrensCore
import TorrensFixtures

@testable import TorrensUpdate

// MARK: - Published files

/// What the pipeline would publish for one feed version: the manifest and the
/// xz download it describes.
struct Release {
    var manifest: BundleManifest
    var download: Data

    var fileName: String { "torrens-\(manifest.feedVersion).sqlite.xz" }
    var manifestData: Data { try! JSONEncoder().encode(manifest) }

    /// The fixture release: feed version 9001.
    static func fixture() throws -> Release {
        let manifest = try JSONDecoder().decode(BundleManifest.self, from: Data(contentsOf: Fixtures.manifest))
        return Release(manifest: manifest, download: try Data(contentsOf: Fixtures.miniBundleXZ))
    }

    /// A release of `bundle` as `feedVersion`, compressed and described the
    /// way the pipeline does it.
    static func make(feedVersion: Int, bundle: Data) throws -> Release {
        var manifest = try fixture().manifest
        let download = try (bundle as NSData).compressed(using: .lzma) as Data
        manifest.feedVersion = feedVersion
        manifest.bundle.url = "torrens-\(feedVersion).sqlite.xz"
        manifest.bundle.bytes = download.count
        manifest.bundle.sha256 = sha256(download)
        manifest.bundle.uncompressedBytes = bundle.count
        manifest.bundle.uncompressedSHA256 = sha256(bundle)
        return Release(manifest: manifest, download: download)
    }

    /// The fixture bundle with padding after it, so each version has its own
    /// bytes and still starts like a SQLite file.
    static func bundle(padding: Int) throws -> Data {
        try Data(contentsOf: Fixtures.miniBundle) + Data(repeating: 0, count: padding)
    }

    /// A bundle that barely compresses, for downloads big enough to report
    /// byte progress: the fixture bundle with random bytes after it.
    static func incompressibleBundle(bytes: Int) throws -> Data {
        var generator = SystemRandomNumberGenerator()
        return try Data(contentsOf: Fixtures.miniBundle) + Data((0..<bytes).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    /// The fixture bundle declaring another schema version in its `meta`
    /// table, as a later pipeline would write it.
    static func bundle(schemaVersion: Int) throws -> Data {
        let file = FileManager.default.temporaryDirectory.appending(path: "torrens-schema-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        try FileManager.default.copyItem(at: Fixtures.miniBundle, to: file)
        var database: OpaquePointer?
        defer { sqlite3_close_v2(database) }
        guard sqlite3_open_v2(file.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
            sqlite3_exec(database, "UPDATE meta SET value = '\(schemaVersion)' WHERE key = 'schema_version'", nil, nil, nil) == SQLITE_OK
        else { throw TorrensError.corruptBundle("Could not edit the fixture bundle.") }
        return try Data(contentsOf: file)
    }
}

func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

// MARK: - Folders

/// A throwaway folder holding published files (`published/`) and the
/// updater's own directory (`state/Timetable`, not created up front).
struct Sandbox {
    let root: URL

    var published: URL { root.appending(path: "published") }
    var directory: URL { root.appending(path: "state").appending(path: "Timetable") }
    var manifestURL: URL { published.appending(path: "manifest.json") }
    var recordURL: URL { directory.appending(path: "installed.json") }

    /// Starts with the fixture release (9001) published.
    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "torrens-update-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: published, withIntermediateDirectories: true)
        try publish(.fixture())
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    func updater(session: URLSession = .shared) -> BundleUpdater {
        BundleUpdater(manifestURL: manifestURL, directory: directory, session: session)
    }

    func bundleFile(_ feedVersion: Int) -> URL {
        directory.appending(path: "torrens-\(feedVersion).sqlite")
    }

    func publishedDownload(_ feedVersion: Int) -> URL {
        published.appending(path: "torrens-\(feedVersion).sqlite.xz")
    }

    func publish(_ release: Release) throws {
        try release.download.write(to: published.appending(path: release.fileName))
        try release.manifestData.write(to: manifestURL)
    }

    @discardableResult
    func publish(feedVersion: Int, bundle: Data) throws -> Release {
        let release = try Release.make(feedVersion: feedVersion, bundle: bundle)
        try publish(release)
        return release
    }

    func editManifest(_ edit: (inout BundleManifest) -> Void) throws {
        var manifest = try JSONDecoder().decode(BundleManifest.self, from: Data(contentsOf: manifestURL))
        edit(&manifest)
        try JSONEncoder().encode(manifest).write(to: manifestURL)
    }

    /// Every file in the updater's directory with its bytes. Equal snapshots
    /// mean nothing was added, removed or changed.
    func state() -> [String: Data] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return Dictionary(uniqueKeysWithValues: names.map { ($0, (try? Data(contentsOf: directory.appending(path: $0))) ?? Data()) })
    }

    func stateFiles() -> [String] {
        state().keys.sorted()
    }
}

// MARK: - Progress

final class ProgressLog: Sendable {
    private let recorded = Mutex<[Double]>([])

    var values: [Double] { recorded.withLock { $0 } }

    func record(_ value: Double) {
        recorded.withLock { $0.append(value) }
    }

    /// Starts at 0, ends at 1, and every value is larger than the one before.
    var isWellFormed: Bool {
        let values = values
        return values.first == 0 && values.last == 1 && zip(values, values.dropFirst()).allSatisfy { $0 < $1 }
    }
}

// MARK: - Errors

/// The kind of failure a test expects, ignoring the wording of reasons.
enum Failure: Sendable {
    case checksumMismatch
    case unsupportedSchema(Int)
    case badManifest
    case download
    case corruptBundle

    func matches(_ error: TorrensError?) -> Bool {
        switch (self, error) {
        case (.checksumMismatch, .checksumMismatch), (.badManifest, .badManifest), (.download, .download), (.corruptBundle, .corruptBundle):
            true
        case (.unsupportedSchema(let expected), .unsupportedSchema(let found)):
            expected == found
        default:
            false
        }
    }
}

// MARK: - HTTP

/// A pretend web server: a `URLSession` that answers from a table instead of
/// the network. Each server has its own host name, so tests can run side by
/// side.
struct StubServer {
    let host = "\(UUID().uuidString.lowercased()).test"

    var manifestURL: URL { url("torrens/manifest.json") }

    var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: configuration)
    }

    func url(_ path: String) -> URL {
        URL(string: "https://\(host)/\(path)")!
    }

    func serve(_ path: String, status: Int = 200, body: Data = Data()) {
        StubProtocol.serve(url(path), status: status, body: body)
    }

    /// Serves the manifest and its download next to each other under `torrens/`.
    func serve(_ release: Release) {
        serve("torrens/\(release.fileName)", body: release.download)
        serve("torrens/manifest.json", body: release.manifestData)
    }

    /// How many requests were made for `path`.
    func requests(_ path: String) -> Int {
        StubProtocol.requestCount(url(path))
    }
}

/// Answers every request of its session from a table. A URL that is not in
/// the table fails like an unreachable server, so nothing reaches the network.
final class StubProtocol: URLProtocol {
    private struct Table {
        var answers: [String: (status: Int, body: Data)] = [:]
        var requests: [String: Int] = [:]
    }

    private static let table = Mutex(Table())

    static func serve(_ url: URL, status: Int, body: Data) {
        table.withLock { $0.answers[url.absoluteString] = (status, body) }
    }

    static func requestCount(_ url: URL) -> Int {
        table.withLock { $0.requests[url.absoluteString] ?? 0 }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let answer = Self.table.withLock { table in
            table.requests[url.absoluteString, default: 0] += 1
            return table.answers[url.absoluteString]
        }
        guard let answer else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let headers = ["Content-Length": "\(answer.body.count)"]
        let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // Several pieces, like a real transfer.
        var rest = answer.body[...]
        while !rest.isEmpty {
            client?.urlProtocol(self, didLoad: Data(rest.prefix(16 << 10)))
            rest = rest.dropFirst(16 << 10)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
