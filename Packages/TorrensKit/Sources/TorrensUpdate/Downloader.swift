import Foundation
import TorrensCore

/// Loads the manifest and the bundle download into memory.
///
/// `file://` URLs are read directly, so they behave the same whatever the
/// session is; `http(s)` goes through the session.
struct Downloader: Sendable {
    /// The resource is larger than the caller allowed.
    struct TooLarge: Error {}

    let session: URLSession

    /// The whole resource at `url`.
    ///
    /// - Parameters:
    ///   - limit: The most bytes to accept. More than this throws `TooLarge`
    ///     and stops the transfer.
    ///   - progress: Called with rising fractions of `limit`, at most 1. Only
    ///     HTTP transfers report it.
    /// - Throws: `TorrensError.download` for a missing file, a network failure
    ///   or a status outside 200–299; `CancellationError` when cancelled.
    func data(from url: URL, limit: Int, progress: (@Sendable (Double) -> Void)? = nil) async throws -> Data {
        if url.isFileURL {
            return try read(url, limit: limit)
        }
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            throw TorrensError.download("The address \(url.absoluteString) can't be loaded.")
        }
        // Always ask the server: a cached manifest would hide a new timetable.
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (bytes, response) = try await session.bytes(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw TorrensError.download("The server answered with status \(http.statusCode).")
            }
            var received: [UInt8] = []
            received.reserveCapacity(min(max(limit, 0), Self.largestReservation))
            for try await byte in bytes {
                guard received.count < limit else { throw TooLarge() }
                received.append(byte)
                if received.count % Self.progressStep == 0 {
                    progress?(Double(received.count) / Double(limit))
                }
            }
            return Data(received)
        } catch let error as TorrensError {
            throw error
        } catch let error as TooLarge {
            throw error
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            throw TorrensError.download(error.localizedDescription)
        }
    }

    private func read(_ url: URL, limit: Int) throws -> Data {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw TorrensError.download(error.localizedDescription)
        }
        guard data.count <= limit else { throw TooLarge() }
        return data
    }

    private static let progressStep = 32 << 10
    private static let largestReservation = 64 << 20
}
