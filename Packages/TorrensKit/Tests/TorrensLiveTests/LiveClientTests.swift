import Foundation
import Testing
import TorrensCore

@testable import TorrensLive

// What holds for all three calls: the request itself, failures, cancellation
// and the one-at-a-time queue.

@Suite struct RequestTests {
    @Test(arguments: Endpoint.allCases)
    func sendsAPlainGetThatSaysNothingAboutTheUser(_ endpoint: Endpoint) async throws {
        let server = StubServer(endpoint.emptyAnswer)
        try await endpoint.call(server.client(timeout: .seconds(7)))

        #expect(server.urls == [endpoint.url()])
        let request = try #require(server.requests.first)
        #expect(request.httpMethod == "GET")
        #expect(request.httpBody == nil)
        // `Accept-Encoding` in particular is not set: the session asks for
        // gzip by itself and only then undoes it.
        #expect(request.allHTTPHeaderFields == ["User-Agent": "Torrens", "Accept": "application/json"])
        #expect(request.httpShouldHandleCookies == false)
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(request.timeoutInterval == 7)
    }

    @Test func givesARequestTenSecondsAndABusyBackendTwoMoreTries() {
        let client = LiveClient(baseURL: URL(string: "https://example.invalid")!)
        #expect(client.timeout == .seconds(10))
        #expect(client.retryDelays == [.milliseconds(500), .seconds(1)])
    }

    @Test(arguments: ["", "/", "/live", "/live/", "/?stage=test#top"])
    func putsThePathUnderTheBaseAddress(_ suffix: String) async throws {
        let server = StubServer(Endpoint.alerts.emptyAnswer)
        let client = LiveClient(baseURL: URL(string: "https://\(server.host)\(suffix)")!, session: server.session)
        _ = try await client.alerts(routeIDs: ["GLNELG"], stopIDs: [], tripIDs: [])

        let root = suffix.hasPrefix("/live") ? "/live" : ""
        #expect(server.urls == ["\(root)/v1/alerts?routes=GLNELG"])
    }
}

@Suite struct FailureTests {
    @Test(arguments: Endpoint.allCases, [201, 204, 301, 400, 401, 403, 404, 405, 500, 502, 503, 504])
    func anyOtherStatusIsUnavailable(_ endpoint: Endpoint, status: Int) async {
        // Even with a body that would be a fine answer.
        var answer = endpoint.emptyAnswer
        answer.status = status
        let server = StubServer(answer)
        let error = await #expect(throws: LiveError.self) { try await endpoint.call(server.client()) }

        #expect(error?.isUnavailable == true)
        #expect(server.requests.count == 1)
    }

    @Test(arguments: Endpoint.allCases)
    func anErrorWithTheBackendsBodyIsUnavailable(_ endpoint: Endpoint) async {
        let server = StubServer(.error(502))
        let error = await #expect(throws: LiveError.self) { try await endpoint.call(server.client()) }
        #expect(error == .unavailable("The live service answered with status 502."))
    }

    @Test(arguments: Endpoint.allCases, [1, 2])
    func triesAgainWhenTheBackendIsBusy(_ endpoint: Endpoint, busyAnswers: Int) async throws {
        let server = StubServer { _, index in index < busyAnswers ? .busy : endpoint.emptyAnswer }
        try await endpoint.call(server.client())

        #expect(server.urls == Array(repeating: endpoint.url(), count: busyAnswers + 1))
        #expect(server.mostAtOnce == 1)
    }

    @Test(arguments: Endpoint.allCases)
    func givesUpWhenTheBackendIsBusyThreeTimes(_ endpoint: Endpoint) async {
        let server = StubServer { _, index in index < 3 ? .busy : endpoint.emptyAnswer }
        let error = await #expect(throws: LiveError.self) { try await endpoint.call(server.client()) }

        #expect(error?.isUnavailable == true)
        #expect(server.requests.count == 3)
    }

    @Test func waitsLongerBeforeEachNewTry() async throws {
        let server = StubServer { _, index in index < 2 ? .busy : Endpoint.alerts.emptyAnswer }
        let client = server.client(retryDelays: [.milliseconds(100), .milliseconds(250)])
        let clock = ContinuousClock()

        let took = try await clock.measure { try await Endpoint.alerts.call(client) }
        #expect(took >= .milliseconds(350))
        #expect(server.requests.count == 3)
    }

    @Test func aBusyAnswerDoesNotLetALaterCallGoFirst() async throws {
        let server = StubServer { _, index in index == 0 ? .busy : Endpoint.predictions.emptyAnswer }
        let client = server.client(retryDelays: [.milliseconds(200)])
        let first = Task { try await Endpoint.predictions.call(client, id: 1) }
        try await server.received(1)
        let second = Task { try await Endpoint.predictions.call(client, id: 2) }
        try await first.value
        try await second.value

        #expect(server.urls == [1, 1, 2].map { Endpoint.predictions.url(id: $0) })
    }

    @Test(arguments: Endpoint.allCases, [URLError.Code.cannotConnectToHost, .notConnectedToInternet, .networkConnectionLost, .secureConnectionFailed])
    func aBrokenConnectionIsUnavailable(_ endpoint: Endpoint, code: URLError.Code) async {
        let server = StubServer(Answer(failure: code))
        let error = await #expect(throws: LiveError.self) { try await endpoint.call(server.client()) }

        #expect(error?.isUnavailable == true)
        #expect(server.requests.count == 1)
    }

    @Test func anUnknownHostIsUnavailable() async {
        // No server behind this host: the session fails like a dead address.
        let client = LiveClient(baseURL: URL(string: "https://nobody-\(UUID().uuidString.lowercased()).test")!, session: StubServer(.busy).session)
        let error = await #expect(throws: LiveError.self) { try await Endpoint.alerts.call(client) }
        #expect(error?.isUnavailable == true)
    }

    @Test(arguments: Endpoint.allCases)
    func aBackendThatDoesNotAnswerTimesOut(_ endpoint: Endpoint) async throws {
        let server = StubServer { _, index in index == 0 ? .hanging : endpoint.emptyAnswer }
        let client = server.client(timeout: .milliseconds(150))
        let clock = ContinuousClock()
        let start = clock.now

        let error = await #expect(throws: LiveError.self) { try await endpoint.call(client) }
        #expect(error?.isUnavailable == true)
        #expect(clock.now - start < .seconds(5))
        // Not tried again, and the next call gets its turn.
        try await endpoint.call(client)
        #expect(server.requests.count == 2)
        #expect(server.mostAtOnce == 1)
    }

    @Test func aSlowAnswerWithinTheLimitIsFine() async throws {
        let server = StubServer(.json(#"{"as_of": 1797990240, "alerts": [{"id": "a-1"}]}"#, delay: 0.2))
        let alerts = try await server.client(timeout: .seconds(5)).alerts(routeIDs: ["GLNELG"], stopIDs: [], tripIDs: [])
        #expect(alerts.alerts == [LiveAlert(id: "a-1")])
    }

    /// Bodies of a `200` that are not an answer. `LIST` stands for the
    /// endpoint's own list, `OTHER` for a value of the wrong kind.
    static let unreadableBodies = [
        "", " ", "not json", "<html><body>Bad gateway</body></html>", "null", "[]", "12", "{}",
        #"{"feed": 1734}"#,
        #"{"as_of": 1797990240}"#,
        #"{"LIST": EMPTY}"#,
        #"{"as_of": null, "LIST": EMPTY}"#,
        #"{"as_of": "12:14 pm", "LIST": EMPTY}"#,
        #"{"as_of": 1797990240, "LIST": null}"#,
        #"{"as_of": 1797990240, "LIST": OTHER}"#,
        #"{"as_of": 1797990240, "LIST": "none"}"#,
        #"{"as_of": 1797990240, "LIST": EMPTY"#,
        #"{"as_of": 1797990240, "LIST": EMPTY} trailing"#,
    ]

    @Test(arguments: Endpoint.allCases, unreadableBodies)
    func anAnswerThatCannotBeReadIsUnavailable(_ endpoint: Endpoint, body: String) async {
        let (list, empty, other) =
            switch endpoint {
            case .predictions: ("trips", "{}", "[]")
            case .vehicles: ("vehicles", "[]", "{}")
            case .alerts: ("alerts", "[]", "{}")
            }
        let body = body.replacingOccurrences(of: "LIST", with: list).replacingOccurrences(of: "EMPTY", with: empty)
            .replacingOccurrences(of: "OTHER", with: other)
        let server = StubServer(.json(body))
        let error = await #expect(throws: LiveError.self) { try await endpoint.call(server.client()) }

        #expect(error == .unavailable("The live service sent an answer that can't be read."), "\(body)")
        #expect(server.requests.count == 1)
    }

    @Test(arguments: Endpoint.allCases, ["", "not json", "{}", #"{"feed": null}"#, #"{"feed": "newer"}"#, #"{"error": "outdated"}"#])
    func aNewerTimetableWithoutItsVersionIsUnavailable(_ endpoint: Endpoint, body: String) async {
        let server = StubServer(.json(body, status: 409))
        let error = await #expect(throws: LiveError.self) { try await endpoint.call(server.client()) }
        #expect(error?.isUnavailable == true)
    }

    @Test func aFailureInALaterRequestFailsTheWholeCall() async {
        let server = StubServer { _, index in index == 1 ? .error(502) : Endpoint.predictions.emptyAnswer }
        let error = await #expect(throws: LiveError.self) { try await server.client().predictions(feedVersion: 1734, tripIDs: Array(1...60)) }

        #expect(error?.isUnavailable == true)
        #expect(server.requests.count == 2)
    }
}

@Suite struct CancellationTests {
    @Test(arguments: Endpoint.allCases)
    func cancellingARequestThrowsCancellation(_ endpoint: Endpoint) async throws {
        let server = StubServer { _, index in index == 0 ? .hanging : endpoint.emptyAnswer }
        let client = server.client()
        let task = Task { try await endpoint.call(client) }
        try await server.received(1)
        task.cancel()

        #expect(await failure(of: { try await task.value }) is CancellationError)
        // The cancelled request gave up its turn.
        try await endpoint.call(client)
        #expect(server.requests.count == 2)
        #expect(server.mostAtOnce == 1)
    }

    @Test(arguments: Endpoint.allCases)
    func cancellingWhileWaitingForATurnDoesNotHoldUpTheOthers(_ endpoint: Endpoint) async throws {
        let server = StubServer { _, index in index == 0 ? endpoint.emptyAnswer.held() : endpoint.emptyAnswer }
        let client = server.client()
        let first = Task { try await endpoint.call(client, id: 1) }
        try await server.received(1)
        let second = Task { try await endpoint.call(client, id: 2) }
        try await eventually { await client.queue.waiting == 1 }
        let third = Task { try await endpoint.call(client, id: 3) }
        try await eventually { await client.queue.waiting == 2 }

        second.cancel()
        // Thrown at once, while the first request is still running.
        #expect(await failure(of: { try await second.value }) is CancellationError)
        #expect(await client.queue.waiting == 1)
        #expect(server.requests.count == 1)

        server.release()
        try await first.value
        try await third.value
        // The cancelled call never reached the backend.
        #expect(server.urls == [endpoint.url(id: 1), endpoint.url(id: 3)])
        #expect(server.mostAtOnce == 1)
    }

    @Test func cancellingBetweenTriesThrowsCancellation() async throws {
        let server = StubServer(.busy)
        let client = server.client(retryDelays: [.seconds(60), .seconds(60)])
        let clock = ContinuousClock()
        let start = clock.now
        let task = Task { try await Endpoint.predictions.call(client) }
        try await server.received(1)
        task.cancel()

        #expect(await failure(of: { try await task.value }) is CancellationError)
        #expect(clock.now - start < .seconds(10))
        #expect(server.requests.count == 1)
    }

    @Test(arguments: Endpoint.allCases)
    func aCancelledCallerSendsNothing(_ endpoint: Endpoint) async {
        let server = StubServer(endpoint.emptyAnswer)
        let client = server.client()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await endpoint.call(client)
        }

        #expect(await failure(of: { try await task.value }) is CancellationError)
        #expect(server.requests.isEmpty)
    }

    @Test func cancellingBetweenTheRequestsOfOneCallStopsIt() async throws {
        let server = StubServer { _, index in index == 1 ? .hanging : Endpoint.predictions.emptyAnswer }
        let client = server.client()
        let task = Task { try await client.predictions(feedVersion: 1734, tripIDs: Array(1...60)) }
        try await server.received(2)
        task.cancel()

        #expect(await failure(of: { _ = try await task.value }) is CancellationError)
        #expect(server.requests.count == 2)
    }
}

@Suite struct QueueTests {
    @Test func callsFromManyTasksReachTheBackendOneAtATime() async throws {
        let server = StubServer { request, _ in
            var answer = Endpoint.allCases.first { request.url?.path() == "/v1/\($0.rawValue)" }?.emptyAnswer ?? .error(404)
            answer.delay = 0.005
            return answer
        }
        let client = server.client()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for number in 0..<36 {
                group.addTask { try await Endpoint.allCases[number % 3].call(client, id: number) }
            }
            // And a call that takes three requests of its own.
            group.addTask { _ = try await client.predictions(feedVersion: 1734, tripIDs: Array(1000..<1045)) }
            try await group.waitForAll()
        }

        #expect(server.requests.count == 39)
        #expect(server.mostAtOnce == 1)
    }

    @Test func sendsRequestsInTheOrderTheyWereAskedFor() async throws {
        let order: [(endpoint: Endpoint, id: Int)] = [
            (.alerts, 1), (.predictions, 2), (.vehicles, 3), (.vehicles, 4), (.alerts, 5), (.predictions, 6), (.predictions, 7),
        ]
        let server = StubServer { request, index in
            let answer = Endpoint.allCases.first { request.url?.path() == "/v1/\($0.rawValue)" }?.emptyAnswer ?? .error(404)
            return index == 0 ? answer.held() : answer
        }
        let client = server.client()
        var tasks: [Task<Void, any Error>] = []
        for (position, call) in order.enumerated() {
            tasks.append(Task { try await call.endpoint.call(client, id: call.id) })
            // The first is at the backend; each of the others has joined the
            // queue before the next is asked for.
            if position == 0 {
                try await server.received(1)
            } else {
                try await eventually { await client.queue.waiting == position }
            }
        }
        #expect(server.requests.count == 1)

        server.release()
        for task in tasks { try await task.value }
        #expect(server.urls == order.map { $0.endpoint.url(id: $0.id) })
        #expect(server.mostAtOnce == 1)
    }

    @Test func copiesOfAClientShareTheQueue() async throws {
        let server = StubServer { _, index in index == 0 ? Endpoint.alerts.emptyAnswer.held() : Endpoint.vehicles.emptyAnswer }
        let client = server.client()
        let copy = client
        let first = Task { try await Endpoint.alerts.call(client) }
        try await server.received(1)
        let second = Task { try await Endpoint.vehicles.call(copy) }
        try await eventually { await client.queue.waiting == 1 }
        #expect(server.requests.count == 1)

        server.release()
        try await first.value
        try await second.value
        #expect(server.requests.count == 2)
        #expect(server.mostAtOnce == 1)
    }

    /// Shows that the pretend backend would notice two requests at once:
    /// clients that were made apart do not share a queue.
    @Test func clientsMadeApartDoNotWaitForEachOther() async throws {
        let server = StubServer(Endpoint.alerts.emptyAnswer.held())
        let (one, other) = (server.client(), server.client())
        let first = Task { try await Endpoint.alerts.call(one) }
        let second = Task { try await Endpoint.alerts.call(other) }
        try await server.received(2)

        server.release()
        try await first.value
        try await second.value
        #expect(server.mostAtOnce == 2)
    }

    @Test func aFailedRequestGivesUpItsTurn() async throws {
        let server = StubServer { _, index in index == 0 ? .error(500) : Endpoint.alerts.emptyAnswer }
        let client = server.client()

        await #expect(throws: LiveError.self) { try await Endpoint.alerts.call(client) }
        try await Endpoint.alerts.call(client)
        #expect(await client.queue.waiting == 0)
        #expect(server.requests.count == 2)
    }
}
