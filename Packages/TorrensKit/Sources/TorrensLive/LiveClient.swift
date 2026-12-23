import Foundation
import TorrensCore

/// Talks to the Torrens backend over HTTP. The contract is in
/// `backend/README.md`.
///
/// The backend runs one request at a time and refuses the rest, so the
/// client sends its requests one after another, in the order they were asked
/// for. Copies of a client share that queue. Nothing is cached here: the
/// backend caches, and the screens decide when to ask again.
public struct LiveClient: LiveQuerying {
    /// The most trips one predictions request may name.
    static let predictionTrips = 20
    /// The most ids of one kind a vehicles or alerts request may name.
    static let idsOfAKind = 50

    private let baseURL: URL
    private let session: URLSession
    /// How long one request may take.
    let timeout: Duration
    /// How long to wait before each new try after the backend said it was
    /// busy. One more busy answer after the last of them is a failure.
    let retryDelays: [Duration]
    let queue = RequestQueue()

    /// - Parameter baseURL: The backend's address without a path, for example
    ///   a Lambda function URL. Requests go to `/v1/...` under it.
    public init(baseURL: URL, session: URLSession = .shared) {
        self.init(baseURL: baseURL, session: session, timeout: .seconds(10), retryDelays: [.milliseconds(500), .seconds(1)])
    }

    init(baseURL: URL, session: URLSession, timeout: Duration, retryDelays: [Duration]) {
        self.baseURL = baseURL
        self.session = session
        self.timeout = timeout
        self.retryDelays = retryDelays
    }

    // MARK: - LiveQuerying

    public func predictions(feedVersion: Int, tripIDs: [Int]) async throws -> LivePredictions {
        let answers: [PredictionsAnswer] = try await answers(
            "predictions", feedVersion: feedVersion, ids: [("trips", tripIDs.map(String.init))], limit: Self.predictionTrips)
        // No two requests name the same trip, so no answer replaces another's.
        let trips = answers.reduce(into: [Int: [LiveStopTime]]()) { trips, answer in trips.merge(answer.trips) { first, _ in first } }
        return LivePredictions(asOf: Self.oldest(answers.map(\.asOf)), trips: trips)
    }

    public func vehicles(feedVersion: Int, tripIDs: [Int], routeIDs: [String]) async throws -> LiveVehicles {
        let answers: [VehiclesAnswer] = try await answers(
            "vehicles", feedVersion: feedVersion, ids: [("trips", tripIDs.map(String.init)), ("routes", routeIDs)], limit: Self.idsOfAKind)
        // A vehicle can match two requests: one by its trip, one by its route.
        // It is kept once, as it reported last.
        var vehicles: [LiveVehicle] = []
        var places: [String: Int] = [:]
        for answer in answers {
            let earlier = places
            for vehicle in answer.vehicles {
                if let place = earlier[vehicle.id] {
                    if let at = vehicle.at, at > vehicles[place].at ?? .distantPast { vehicles[place] = vehicle }
                } else {
                    places[vehicle.id] = places[vehicle.id] ?? vehicles.count
                    vehicles.append(vehicle)
                }
            }
        }
        return LiveVehicles(asOf: Self.oldest(answers.map(\.asOf)), vehicles: vehicles)
    }

    public func alerts(routeIDs: [String], stopIDs: [Int], tripIDs: [Int]) async throws -> LiveAlerts {
        let answers: [AlertsAnswer] = try await answers(
            "alerts", feedVersion: nil, ids: [("routes", routeIDs), ("stops", stopIDs.map(String.init)), ("trips", tripIDs.map(String.init))],
            limit: Self.idsOfAKind)
        // An alert can match two requests, and network-wide ones come with
        // every answer. An alert's id changes when the feed refreshes, so one
        // that only differs in its id is the same alert too.
        var alerts: [LiveAlert] = []
        var ids: Set<String> = []
        var contents: Set<LiveAlert> = []
        for answer in answers {
            let earlier = (ids, contents)
            for alert in answer.alerts {
                var content = alert
                content.id = ""
                guard !earlier.0.contains(alert.id), !earlier.1.contains(content) else { continue }
                ids.insert(alert.id)
                contents.insert(content)
                alerts.append(alert)
            }
        }
        return LiveAlerts(asOf: Self.oldest(answers.map(\.asOf)), alerts: alerts)
    }

    /// The oldest of the answers' times, so the result never claims to be
    /// newer than any part of it. Nothing was asked: now.
    private static func oldest(_ dates: [Date]) -> Date {
        dates.min() ?? Date()
    }

    // MARK: - Requests

    /// The answers to as many requests as it takes to name every id, in
    /// order. No ids at all: no request and no answer.
    private func answers<Answer: Decodable & Sendable>(
        _ endpoint: String, feedVersion: Int?, ids: [(name: String, values: [String])], limit: Int
    ) async throws -> [Answer] {
        let feed = feedVersion.map { [URLQueryItem(name: "feed", value: String($0))] } ?? []
        var answers: [Answer] = []
        for page in Self.pages(ids, limit: limit) {
            let request = try request(endpoint, query: feed + page)
            answers.append(try await queue.run { try await answer(to: request) })
        }
        return answers
    }

    /// The query items of each request: the first carries the first `limit`
    /// ids of every kind, the second the next, and so on. The backend
    /// answers for any of the ids it is given, so the kinds need not line up.
    static func pages(_ ids: [(name: String, values: [String])], limit: Int) -> [[URLQueryItem]] {
        let ids = ids.map { (name: $0.name, values: unique($0.values)) }
        let count = ids.map { ($0.values.count + limit - 1) / limit }.max() ?? 0
        return (0..<count).map { page in
            ids.compactMap { kind in
                let values = kind.values.dropFirst(page * limit).prefix(limit)
                return values.isEmpty ? nil : URLQueryItem(name: kind.name, value: values.joined(separator: ","))
            }
        }
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }

    private func request(_ endpoint: String, query: [URLQueryItem]) throws -> URLRequest {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true) else {
            throw LiveError.unavailable("The live service's address can't be used.")
        }
        let root = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = "\(root)/v1/\(endpoint)"
        components.queryItems = query
        components.fragment = nil
        guard let url = components.url else {
            throw LiveError.unavailable("The live service's address can't be used.")
        }
        // Always ask the backend: it caches, and a stored answer would be old.
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.seconds(timeout))
        // Nothing about the person or the device. `Accept-Encoding` is left
        // to the session, which then also undoes the compression.
        request.setValue("Torrens", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpShouldHandleCookies = false
        return request
    }

    /// Sends the request, again after a pause each time the backend is busy.
    private func answer<Answer: Decodable>(to request: URLRequest) async throws -> Answer {
        var delays = retryDelays[...]
        while true {
            let (body, status) = try await send(request)
            switch status {
            case 200:
                guard let answer = try? JSONDecoder().decode(Answer.self, from: body) else {
                    throw LiveError.unavailable("The live service sent an answer that can't be read.")
                }
                return answer
            case 409:
                guard let current = try? JSONDecoder().decode(OutdatedAnswer.self, from: body).feed else {
                    throw LiveError.unavailable("The live service answered with status 409.")
                }
                throw LiveError.outdatedTimetable(current: current)
            case 429:
                guard let delay = delays.popFirst() else {
                    throw LiveError.unavailable("The live service is busy.")
                }
                try await Task.sleep(for: delay)
            default:
                throw LiveError.unavailable("The live service answered with status \(status).")
            }
        }
    }

    /// The body and status of the backend's answer.
    ///
    /// - Throws: `LiveError.unavailable` when there is no answer within
    ///   `timeout`; `CancellationError` when cancelled.
    private func send(_ request: URLRequest) async throws -> (body: Data, status: Int) {
        do {
            // The request's own timeout only counts the time nothing arrives,
            // so a second task holds the whole exchange to the limit.
            let (body, response) = try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
                defer { group.cancelAll() }
                group.addTask { try await session.data(for: request) }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    throw URLError(.timedOut)
                }
                guard let first = try await group.next() else { throw URLError(.unknown) }
                return first
            }
            guard let http = response as? HTTPURLResponse else {
                throw LiveError.unavailable("The live service did not answer over HTTP.")
            }
            return (body, http.statusCode)
        } catch let error as LiveError {
            throw error
        } catch {
            if Task.isCancelled || error is CancellationError {
                throw CancellationError()
            }
            throw LiveError.unavailable(error.localizedDescription)
        }
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        TimeInterval(duration.components.seconds) + TimeInterval(duration.components.attoseconds) / 1e18
    }
}
