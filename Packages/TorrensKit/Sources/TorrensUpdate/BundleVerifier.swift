import CryptoKit
import Foundation
import TorrensCore

/// Checks a download against its manifest entry and decompresses it.
enum BundleVerifier {
    /// The first 16 bytes of every SQLite database file.
    static let sqliteHeader = Data("SQLite format 3".utf8) + [0]

    /// The SQLite file inside the xz `download`.
    ///
    /// - Throws: `TorrensError.checksumMismatch` when a size or SHA-256 differs
    ///   from `file`, before or after decompression; `TorrensError.corruptBundle`
    ///   when the download matches but is not an xz-compressed SQLite file.
    static func unpack(_ download: Data, describedBy file: BundleManifest.File) throws -> Data {
        guard download.count == file.bytes, sha256(of: download) == file.sha256.lowercased() else {
            throw TorrensError.checksumMismatch
        }
        let bundle: Data
        do {
            bundle = try (download as NSData).decompressed(using: .lzma) as Data
        } catch {
            throw TorrensError.corruptBundle("The download could not be decompressed.")
        }
        guard bundle.count == file.uncompressedBytes, sha256(of: bundle) == file.uncompressedSHA256.lowercased() else {
            throw TorrensError.checksumMismatch
        }
        guard bundle.starts(with: sqliteHeader) else {
            throw TorrensError.corruptBundle("The download is not a timetable file.")
        }
        return bundle
    }

    /// SHA-256 as lowercase hex, the form the manifest uses.
    static func sha256(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
