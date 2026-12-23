import Foundation
import Synchronization
import TorrensCore

@testable import TorrensLive

// MARK: - The pretend backend

/// What the pretend backend does with one request.
struct Answer: Sendable {
    var status = 200
    var body = Data()
    /// Seconds before the answer is sent.
    var delay: TimeInterval = 0
    /// Fail like a broken connection instead of answering.
    var failure: URLError.Code?
    /// Answer only once the test calls `StubServer.release()`.
    var isHeld = false
    /// Never answer.
    var hangs = false

    static func json(_ text: String, status: Int = 200, delay: TimeInterval = 0) -> Answer {
        Answer(status: status, body: Data(text.utf8), delay: delay)
    }

    /// A JSON body built from dictionaries and arrays.
    static func json(_ object: Any, delay: TimeInterval = 0) -> Answer {
        Answer(body: try! JSONSerialization.data(withJSONObject: object), delay: delay)
    }

    /// An error the way the backend sends it: a status and a small JSON body.
    static func error(_ status: Int) -> Answer {
        json(#"{"error": "something went wrong"}"#, status: status)
    }

    static let busy = Answer(status: 429)
    static let hanging = Answer(hangs: true)

    func held() -> Answer {
        var answer = self
        answer.isHeld = true
        return answer
    }
}

/// A pretend backend: a `URLSession` that answers from a closure instead of
/// the network. Each server has its own host name, so tests can run side by
/// side.
struct StubServer: Sendable {
    let host = "\(UUID().uuidString.lowercased()).test"

    /// - Parameter respond: The answer to a request. `index` counts the
    ///   requests this server has received, from 0.
    init(_ respond: @escaping @Sendable (_ request: URLRequest, _ index: Int) -> Answer) {
        StubProtocol.servers.withLock { $0[host] = StubProtocol.Server(respond: respond) }
    }

    /// A server that gives every request the same answer.
    init(_ answer: Answer) {
        self.init { _, _ in answer }
    }

    var baseURL: URL { URL(string: "https://\(host)")! }

    var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: configuration)
    }

    /// A client of this server that does not make a test wait: short pauses
    /// between tries, and a timeout that only a hanging server reaches.
    func client(timeout: Duration = .seconds(20), retryDelays: [Duration] = [.milliseconds(10), .milliseconds(20)]) -> LiveClient {
        LiveClient(baseURL: baseURL, session: session, timeout: timeout, retryDelays: retryDelays)
    }

    /// Every request received, in order.
    var requests: [URLRequest] {
        StubProtocol.servers.withLock { $0[host]?.requests ?? [] }
    }

    /// The path and query of every request received, in order.
    var urls: [String] {
        requests.map { String(($0.url?.absoluteString ?? "").dropFirst("https://\(host)".count)) }
    }

    /// The most requests that were being answered at the same moment.
    var mostAtOnce: Int {
        StubProtocol.servers.withLock { $0[host]?.mostAtOnce ?? 0 }
    }

    /// Sends the answers that were held back.
    func release() {
        let held = StubProtocol.servers.withLock { servers in
            defer { servers[host]?.held = [] }
            return servers[host]?.held ?? []
        }
        held.forEach { $0() }
    }

    /// Returns once the server has received `count` requests.
    func received(_ count: Int) async throws {
        try await eventually { requests.count >= count }
    }
}

/// The values of a comma-separated query item, such as `trips`.
func ids(_ name: String, in request: URLRequest) -> [String] {
    let items = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems ?? []
    return items.first { $0.name == name }?.value?.split(separator: ",").map(String.init) ?? []
}

struct NeverHappened: Error {}

/// Returns once `condition` holds; fails after five seconds.
func eventually(_ condition: @Sendable () async -> Bool) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(5)
    while !(await condition()) {
        guard clock.now < deadline else { throw NeverHappened() }
        try await Task.sleep(for: .milliseconds(2))
    }
}

/// Answers every request of its session from its server's closure. A host
/// without a server fails like an unreachable one, so nothing reaches the
/// network.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    struct Server: Sendable {
        var respond: @Sendable (URLRequest, Int) -> Answer
        var requests: [URLRequest] = []
        var running = 0
        var mostAtOnce = 0
        var held: [@Sendable () -> Void] = []
    }

    static let servers = Mutex<[String: Server]>([:])

    /// Whether this request has been answered or given up.
    private let isOver = Mutex(false)

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let request = request
        let host = request.url?.host() ?? ""
        let found = Self.servers.withLock { servers -> (respond: @Sendable (URLRequest, Int) -> Answer, index: Int)? in
            guard var server = servers[host] else { return nil }
            defer { servers[host] = server }
            server.requests.append(request)
            server.running += 1
            server.mostAtOnce = max(server.mostAtOnce, server.running)
            return (server.respond, server.requests.count - 1)
        }
        guard let found else {
            isOver.withLock { $0 = true }
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let answer = found.respond(request, found.index)
        if answer.hangs {
            return
        } else if answer.isHeld {
            Self.servers.withLock { $0[host]?.held.append { self.send(answer) } }
        } else if answer.delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + answer.delay) { self.send(answer) }
        } else {
            send(answer)
        }
    }

    /// Called when the request is over, also when it was cancelled.
    override func stopLoading() {
        _ = finish()
    }

    private func send(_ answer: Answer) {
        guard finish(), let url = request.url else { return }
        if let failure = answer.failure {
            client?.urlProtocol(self, didFailWithError: URLError(failure))
            return
        }
        let headers = ["Content-Type": "application/json", "Content-Length": "\(answer.body.count)"]
        let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    /// Counts the request as no longer running, once. `false` when it
    /// already was over.
    private func finish() -> Bool {
        let wasOver = isOver.withLock { isOver in
            defer { isOver = true }
            return isOver
        }
        guard !wasOver else { return false }
        let host = request.url?.host() ?? ""
        Self.servers.withLock { $0[host]?.running -= 1 }
        return true
    }
}

// MARK: - Calls and errors

/// The three calls of the client, for tests that hold for each of them.
enum Endpoint: String, CaseIterable, Sendable {
    case predictions, vehicles, alerts

    /// Makes the call with one id, so it takes one request.
    func call(_ client: LiveClient, id: Int = 101) async throws {
        switch self {
        case .predictions: _ = try await client.predictions(feedVersion: 1734, tripIDs: [id])
        case .vehicles: _ = try await client.vehicles(feedVersion: 1734, tripIDs: [id], routeIDs: [])
        case .alerts: _ = try await client.alerts(routeIDs: [], stopIDs: [], tripIDs: [id])
        }
    }

    /// The smallest answer the backend gives.
    var emptyAnswer: Answer {
        switch self {
        case .predictions: .json(#"{"feed": 1734, "as_of": 1797990240, "trips": {}}"#)
        case .vehicles: .json(#"{"feed": 1734, "as_of": 1797990240, "vehicles": []}"#)
        case .alerts: .json(#"{"as_of": 1797990240, "alerts": []}"#)
        }
    }

    /// The path and query of `call(_:id:)`'s request.
    func url(id: Int = 101) -> String {
        switch self {
        case .predictions: "/v1/predictions?feed=1734&trips=\(id)"
        case .vehicles: "/v1/vehicles?feed=1734&trips=\(id)"
        case .alerts: "/v1/alerts?trips=\(id)"
        }
    }
}

extension LiveError {
    var isUnavailable: Bool {
        if case .unavailable = self { true } else { false }
    }
}

/// The error `operation` throws, or `nil` when it returns.
func failure(of operation: () async throws -> Void) async -> (any Error)? {
    do {
        try await operation()
        return nil
    } catch {
        return error
    }
}

func date(_ unixSeconds: TimeInterval) -> Date {
    Date(timeIntervalSince1970: unixSeconds)
}
