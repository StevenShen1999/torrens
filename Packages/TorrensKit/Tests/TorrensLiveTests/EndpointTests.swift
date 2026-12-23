import Foundation
import Testing
import TorrensCore

@testable import TorrensLive

// The three calls: what each sends, and what it makes of the answer.

@Suite struct PredictionsTests {
    @Test func asksForTheTripsOfOneTimetable() async throws {
        let server = StubServer(Endpoint.predictions.emptyAnswer)
        let predictions = try await server.client().predictions(feedVersion: 1734, tripIDs: [681204, 681377, 12])

        #expect(server.urls == ["/v1/predictions?feed=1734&trips=681204,681377,12"])
        #expect(predictions == LivePredictions(asOf: date(1797990240), trips: [:]))
    }

    @Test func namesATripOnce() async throws {
        let server = StubServer(Endpoint.predictions.emptyAnswer)
        _ = try await server.client().predictions(feedVersion: 1734, tripIDs: [7, 8, 7, 7, 9, 8])

        #expect(server.urls == ["/v1/predictions?feed=1734&trips=7,8,9"])
    }

    @Test func decodesAFullAnswer() async throws {
        // The real feed gives arrivals only; the second trip is what the
        // contract allows beyond that.
        let server = StubServer(
            .json(
                """
                {
                  "feed": 1734,
                  "as_of": 1797990240,
                  "trips": {
                    "681204": [
                      {"seq": 1, "stop": 16281, "arrival": 1797990300, "departure": null},
                      {"seq": 2, "stop": 16283, "arrival": 1797990420, "departure": null},
                      {"seq": 999, "stop": 13602, "arrival": 1797991500, "departure": null}
                    ],
                    "681377": [
                      {"seq": 4, "stop": 16281, "arrival": 1797990900.5, "departure": 1797990930},
                      {"seq": 5, "stop": 16283, "arrival": null, "departure": 1797991000},
                      {"seq": 6, "stop": 16285, "arrival": null, "departure": null},
                      {"seq": 7, "stop": 16287}
                    ]
                  }
                }
                """))
        let predictions = try await server.client().predictions(feedVersion: 1734, tripIDs: [681204, 681377, 681999])

        #expect(predictions.asOf == date(1797990240))
        #expect(
            predictions.trips == [
                681204: [
                    LiveStopTime(sequence: 1, stopID: 16281, arrival: date(1797990300)),
                    LiveStopTime(sequence: 2, stopID: 16283, arrival: date(1797990420)),
                    LiveStopTime(sequence: 999, stopID: 13602, arrival: date(1797991500)),
                ],
                681377: [
                    LiveStopTime(sequence: 4, stopID: 16281, arrival: date(1797990900.5), departure: date(1797990930)),
                    LiveStopTime(sequence: 5, stopID: 16283, departure: date(1797991000)),
                    LiveStopTime(sequence: 6, stopID: 16285),
                    LiveStopTime(sequence: 7, stopID: 16287),
                ],
            ])
        // The trip the feed does not mention is simply not there.
        #expect(predictions.trips[681999] == nil)
    }

    @Test func splitsMoreThanTwentyTripsAndMergesTheAnswers() async throws {
        let server = StubServer { request, index in
            let stops = [["seq": 1, "stop": 16281, "arrival": 1797990300]]
            let trips = Dictionary(uniqueKeysWithValues: ids("trips", in: request).map { ($0, stops) })
            return .json(["feed": 1734, "as_of": [1797990300, 1797990100, 1797990200][index], "trips": trips] as [String: Any])
        }
        let predictions = try await server.client().predictions(feedVersion: 1734, tripIDs: Array(1...45))

        let firstTwenty = (1...20).map(String.init).joined(separator: ",")
        let nextTwenty = (21...40).map(String.init).joined(separator: ",")
        let expected = [firstTwenty, nextTwenty, "41,42,43,44,45"].map { "/v1/predictions?feed=1734&trips=\($0)" }
        #expect(server.urls == expected)
        #expect(server.mostAtOnce == 1)
        #expect(predictions.trips.keys.sorted() == Array(1...45))
        #expect(predictions.trips[45] == [LiveStopTime(sequence: 1, stopID: 16281, arrival: date(1797990300))])
        // As old as the oldest part.
        #expect(predictions.asOf == date(1797990100))
    }

    @Test func twentyTripsFitOneRequest() async throws {
        let server = StubServer(Endpoint.predictions.emptyAnswer)
        _ = try await server.client().predictions(feedVersion: 1734, tripIDs: Array(1...20))
        #expect(server.requests.count == 1)
    }

    @Test func noTripsNeedNoRequest() async throws {
        let server = StubServer(.error(500))
        let predictions = try await server.client().predictions(feedVersion: 1734, tripIDs: [])

        #expect(predictions.trips.isEmpty)
        #expect(abs(predictions.asOf.timeIntervalSinceNow) < 60)
        #expect(server.requests.isEmpty)
    }

    @Test func reportsANewerTimetable() async {
        let server = StubServer(.json(#"{"feed": 1735}"#, status: 409))
        let error = await #expect(throws: LiveError.self) { try await server.client().predictions(feedVersion: 1734, tripIDs: [681204]) }

        #expect(error == .outdatedTimetable(current: 1735))
        #expect(server.requests.count == 1)
    }

    @Test func stopsAskingAfterANewerTimetable() async {
        let server = StubServer { _, index in index == 0 ? Endpoint.predictions.emptyAnswer : .json(#"{"feed": 1735}"#, status: 409) }
        let error = await #expect(throws: LiveError.self) { try await server.client().predictions(feedVersion: 1734, tripIDs: Array(1...45)) }

        #expect(error == .outdatedTimetable(current: 1735))
        #expect(server.requests.count == 2)
    }

    @Test func keepsWhatItCanReadOfAPartlyBrokenAnswer() async throws {
        let server = StubServer(
            .json(
                """
                {
                  "as_of": 1797990240,
                  "generation": "next",
                  "trips": {
                    "681204": [
                      {"seq": 1, "stop": 16281, "arrival": 1797990300, "delay": 60, "platform": {"code": "2"}},
                      {"seq": 2, "arrival": 1797990420},
                      null,
                      "soon",
                      {"seq": "3", "stop": "16285", "arrival": "later", "departure": 1797990500},
                      {"seq": 4.5, "stop": 16287}
                    ],
                    "ADL-7": [{"seq": 1, "stop": 16281}],
                    "681377": null,
                    "681378": "cancelled",
                    "681379": []
                  }
                }
                """))
        let predictions = try await server.client().predictions(feedVersion: 1734, tripIDs: [681204])

        #expect(
            predictions.trips == [
                681204: [
                    LiveStopTime(sequence: 1, stopID: 16281, arrival: date(1797990300)),
                    LiveStopTime(sequence: 3, stopID: 16285, departure: date(1797990500)),
                ],
                681379: [],
            ])
    }
}

@Suite struct VehiclesTests {
    @Test func asksByTripAndByRoute() async throws {
        let server = StubServer(Endpoint.vehicles.emptyAnswer)
        let client = server.client()
        let vehicles = try await client.vehicles(feedVersion: 1734, tripIDs: [681204, 681377], routeIDs: ["GLNELG", "H30", "G10-A_x"])
        _ = try await client.vehicles(feedVersion: 1734, tripIDs: [681204], routeIDs: [])
        _ = try await client.vehicles(feedVersion: 1734, tripIDs: [], routeIDs: ["GLNELG", "GLNELG", "H30"])

        #expect(
            server.urls == [
                "/v1/vehicles?feed=1734&trips=681204,681377&routes=GLNELG,H30,G10-A_x",
                "/v1/vehicles?feed=1734&trips=681204",
                "/v1/vehicles?feed=1734&routes=GLNELG,H30",
            ])
        #expect(vehicles == LiveVehicles(asOf: date(1797990240), vehicles: []))
    }

    @Test func decodesAFullAnswer() async throws {
        // The first vehicle is what the real feed carries; the others are
        // what the contract allows beyond that.
        let server = StubServer(
            .json(
                """
                {
                  "feed": 1734,
                  "as_of": 1797990240,
                  "vehicles": [
                    {"trip": "681204", "route": "GLNELG", "lat": -34.9285, "lon": 138.6007, "bearing": 212.5, "speed": 8.3,
                     "seq": null, "stop": null, "status": null, "at": 1797990231, "label": "204"},
                    {"trip": null, "route": null, "lat": -34.98, "lon": 138.51, "bearing": null, "speed": null,
                     "seq": 12, "stop": 16281, "status": "stopped", "at": null, "label": null},
                    {"trip": "681377", "route": "H30", "lat": -35, "lon": 138, "bearing": 0, "speed": 0, "status": "in_transit"},
                    {"trip": "681378", "route": "H30", "lat": -34.91, "lon": 138.61, "status": "incoming"}
                  ]
                }
                """))
        let vehicles = try await server.client().vehicles(feedVersion: 1734, tripIDs: [], routeIDs: ["GLNELG", "H30"])

        #expect(vehicles.asOf == date(1797990240))
        #expect(
            vehicles.vehicles == [
                LiveVehicle(
                    tripID: 681204, routeID: "GLNELG", coordinate: Coordinate(latitude: -34.9285, longitude: 138.6007), bearing: 212.5, speed: 8.3,
                    at: date(1797990231), label: "204"),
                LiveVehicle(coordinate: Coordinate(latitude: -34.98, longitude: 138.51), sequence: 12, stopID: 16281, status: .stopped),
                LiveVehicle(tripID: 681377, routeID: "H30", coordinate: Coordinate(latitude: -35, longitude: 138), bearing: 0, speed: 0, status: .inTransit),
                LiveVehicle(tripID: 681378, routeID: "H30", coordinate: Coordinate(latitude: -34.91, longitude: 138.61), status: .incoming),
            ])
    }

    @Test func splitsMoreThanFiftyOfAKindAndMergesTheAnswers() async throws {
        @Sendable func vehicle(_ label: String, at: Int, latitude: Double) -> [String: Any] {
            ["trip": "681204", "route": "GLNELG", "lat": latitude, "lon": 138.6, "at": at, "label": label]
        }
        let server = StubServer { _, index in
            let answers: [(asOf: Int, vehicles: [[String: Any]])] = [
                (1797990300, [vehicle("204", at: 1797990200, latitude: -34.1), vehicle("117", at: 1797990200, latitude: -34.2)]),
                // The feed moved on between the requests: 204 reported again.
                (1797990320, [vehicle("204", at: 1797990215, latitude: -34.3), vehicle("3301", at: 1797990215, latitude: -34.4)]),
                (1797990290, [vehicle("117", at: 1797990185, latitude: -34.5), vehicle("1104", at: 1797990185, latitude: -34.6)]),
            ]
            return .json(["feed": 1734, "as_of": answers[index].asOf, "vehicles": answers[index].vehicles] as [String: Any])
        }
        let routes = (1...60).map { "R\($0)" }
        let vehicles = try await server.client().vehicles(feedVersion: 1734, tripIDs: Array(1...120), routeIDs: routes)

        func list(_ range: ClosedRange<Int>, prefix: String = "") -> String {
            range.map { "\(prefix)\($0)" }.joined(separator: ",")
        }
        #expect(
            server.urls == [
                "/v1/vehicles?feed=1734&trips=\(list(1...50))&routes=\(list(1...50, prefix: "R"))",
                "/v1/vehicles?feed=1734&trips=\(list(51...100))&routes=\(list(51...60, prefix: "R"))",
                "/v1/vehicles?feed=1734&trips=\(list(101...120))",
            ])
        #expect(server.mostAtOnce == 1)
        // Each vehicle once, in the order first seen, as it reported last.
        #expect(vehicles.vehicles.map(\.label) == ["204", "117", "3301", "1104"])
        #expect(vehicles.vehicles.map(\.coordinate.latitude) == [-34.3, -34.2, -34.4, -34.6])
        #expect(vehicles.asOf == date(1797990290))
    }

    @Test func oneAnswerIsKeptAsItIs() async throws {
        // Two vehicles that look alike in one answer are the feed's business.
        let server = StubServer(
            .json(
                """
                {"as_of": 1797990240, "vehicles": [
                  {"lat": -34.9, "lon": 138.6, "label": "204", "at": 1797990200},
                  {"lat": -34.8, "lon": 138.5, "label": "204", "at": 1797990230}
                ]}
                """))
        let vehicles = try await server.client().vehicles(feedVersion: 1734, tripIDs: [681204], routeIDs: [])
        #expect(vehicles.vehicles.map(\.coordinate.latitude) == [-34.9, -34.8])
    }

    @Test func nothingToAskForNeedsNoRequest() async throws {
        let server = StubServer(.error(500))
        let vehicles = try await server.client().vehicles(feedVersion: 1734, tripIDs: [], routeIDs: [])

        #expect(vehicles.vehicles.isEmpty)
        #expect(abs(vehicles.asOf.timeIntervalSinceNow) < 60)
        #expect(server.requests.isEmpty)
    }

    @Test func reportsANewerTimetable() async {
        let server = StubServer(.json(#"{"feed": 1735}"#, status: 409))
        let error = await #expect(throws: LiveError.self) {
            try await server.client().vehicles(feedVersion: 1734, tripIDs: [], routeIDs: ["GLNELG"])
        }
        #expect(error == .outdatedTimetable(current: 1735))
    }

    @Test func keepsWhatItCanReadOfAPartlyBrokenAnswer() async throws {
        let server = StubServer(
            .json(
                """
                {
                  "as_of": 1797990240,
                  "vehicles": [
                    {"trip": "681204", "route": "GLNELG", "lat": -34.9285, "lon": 138.6007, "status": "boarding", "occupancy": "full"},
                    {"trip": "681205", "route": "GLNELG", "lon": 138.6007},
                    {"trip": "681206", "route": "GLNELG", "lat": -34.9285},
                    {"trip": "681207", "route": "GLNELG", "lat": null, "lon": null},
                    {"trip": "681208", "route": "GLNELG", "lat": -134.9285, "lon": 138.6007},
                    {"trip": "681209", "route": "GLNELG", "lat": -34.9285, "lon": 538.6007},
                    {"trip": "tram-7", "route": "GLNELG", "lat": -34.93, "lon": 138.59, "label": "107"},
                    {"trip": 681210, "route": 30, "lat": -34.94, "lon": 138.58, "bearing": "north", "speed": "fast", "seq": "x", "stop": [], "at": "now",
                     "label": 12},
                    null,
                    7
                  ]
                }
                """))
        let vehicles = try await server.client().vehicles(feedVersion: 1734, tripIDs: [], routeIDs: ["GLNELG"])

        #expect(
            vehicles.vehicles == [
                LiveVehicle(tripID: 681204, routeID: "GLNELG", coordinate: Coordinate(latitude: -34.9285, longitude: 138.6007)),
                LiveVehicle(routeID: "GLNELG", coordinate: Coordinate(latitude: -34.93, longitude: 138.59), label: "107"),
                LiveVehicle(tripID: 681210, coordinate: Coordinate(latitude: -34.94, longitude: 138.58)),
            ])
    }
}

@Suite struct AlertsTests {
    @Test func asksByRouteStopAndTrip() async throws {
        let server = StubServer(Endpoint.alerts.emptyAnswer)
        let client = server.client()
        let alerts = try await client.alerts(routeIDs: ["GLNELG", "H30"], stopIDs: [16281, 13602], tripIDs: [681204])
        _ = try await client.alerts(routeIDs: ["GLNELG"], stopIDs: [], tripIDs: [])
        _ = try await client.alerts(routeIDs: [], stopIDs: [16281, 16281], tripIDs: [])
        _ = try await client.alerts(routeIDs: [], stopIDs: [], tripIDs: [681204, 681377])

        // No `feed`: alerts do not depend on the timetable version.
        #expect(
            server.urls == [
                "/v1/alerts?routes=GLNELG,H30&stops=16281,13602&trips=681204",
                "/v1/alerts?routes=GLNELG",
                "/v1/alerts?stops=16281",
                "/v1/alerts?trips=681204,681377",
            ])
        #expect(alerts == LiveAlerts(asOf: date(1797990240), alerts: []))
    }

    @Test func decodesAFullAnswer() async throws {
        // The first alert is what the real feed carries; the second is what
        // the contract allows beyond that.
        let server = StubServer(
            .json(
                """
                {
                  "as_of": 1798028040,
                  "alerts": [
                    {
                      "id": "8f3a1c52-0",
                      "header": "Glenelg tram: buses replace trams",
                      "description": "Buses replace trams between South Terrace and Moseley Square.\\n\\nAllow extra time.\\nStops are signed.",
                      "url": "https://example.org/alerts/glenelg?id=12&lang=en",
                      "cause": null,
                      "effect": null,
                      "periods": [{"start": 1797950000, "end": 1798036400}, {"start": 1798100000, "end": null}],
                      "routes": ["GLNELG", "BTANIC"],
                      "stops": [],
                      "trips": [],
                      "network": false
                    },
                    {
                      "id": "network-1",
                      "header": null,
                      "description": null,
                      "url": null,
                      "cause": "strike",
                      "effect": "reduced_service",
                      "periods": [{"start": null, "end": 1798036400}, {"start": null, "end": null}],
                      "routes": [],
                      "stops": [16281, 13602],
                      "trips": ["681204", "681377"],
                      "network": true
                    },
                    {"id": "bare"}
                  ]
                }
                """))
        let alerts = try await server.client().alerts(routeIDs: ["GLNELG"], stopIDs: [16281], tripIDs: [])

        #expect(alerts.asOf == date(1798028040))
        #expect(
            alerts.alerts == [
                LiveAlert(
                    id: "8f3a1c52-0", header: "Glenelg tram: buses replace trams",
                    description: "Buses replace trams between South Terrace and Moseley Square.\n\nAllow extra time.\nStops are signed.",
                    url: URL(string: "https://example.org/alerts/glenelg?id=12&lang=en"),
                    periods: [.init(start: date(1797950000), end: date(1798036400)), .init(start: date(1798100000))],
                    routeIDs: ["GLNELG", "BTANIC"]),
                LiveAlert(
                    id: "network-1", cause: "strike", effect: "reduced_service", periods: [.init(end: date(1798036400)), .init()],
                    stopIDs: [16281, 13602], tripIDs: [681204, 681377], isNetworkWide: true),
                LiveAlert(id: "bare"),
            ])
    }

    @Test func decodesALongDescription() async throws {
        let description = String(repeating: "Buses replace trams on this line.\n", count: 118).prefix(4000)
        let alert: [String: Any] = ["id": "long", "description": String(description), "routes": ["GLNELG"]]
        let server = StubServer(.json(["as_of": 1798028040, "alerts": [alert]] as [String: Any]))
        let alerts = try await server.client().alerts(routeIDs: ["GLNELG"], stopIDs: [], tripIDs: [])

        #expect(alerts.alerts.first?.description == String(description))
        #expect(alerts.alerts.first?.description?.count == 4000)
    }

    @Test func splitsMoreThanFiftyOfAKindAndMergesTheAnswers() async throws {
        @Sendable func alert(_ id: String, _ header: String, routes: [String] = [], network: Bool = false) -> [String: Any] {
            ["id": id, "header": header, "routes": routes, "stops": [Int](), "trips": [String](), "network": network]
        }
        let server = StubServer { _, index in
            let answers: [(asOf: Int, alerts: [[String: Any]])] = [
                (1798028100, [alert("a-1", "Detour on R7", routes: ["R7"]), alert("n-1", "Public holiday timetable", network: true)]),
                // The feed refreshed between the requests, so the network-wide
                // alert came back under another id.
                (
                    1798028040,
                    [
                        alert("a-1", "Detour on R7", routes: ["R7"]), alert("n-2", "Public holiday timetable", network: true),
                        alert("b-1", "Stop closed on R55", routes: ["R55"]),
                    ]
                ),
            ]
            return .json(["as_of": answers[index].asOf, "alerts": answers[index].alerts] as [String: Any])
        }
        let routes = (1...70).map { "R\($0)" }
        let alerts = try await server.client().alerts(routeIDs: routes, stopIDs: [16281, 16283, 16285], tripIDs: [])

        #expect(
            server.urls == [
                "/v1/alerts?routes=\(routes[..<50].joined(separator: ","))&stops=16281,16283,16285",
                "/v1/alerts?routes=\(routes[50...].joined(separator: ","))",
            ])
        #expect(server.mostAtOnce == 1)
        #expect(alerts.alerts.map(\.id) == ["a-1", "n-1", "b-1"])
        #expect(alerts.asOf == date(1798028040))
    }

    @Test func splitsEachKindOnItsOwn() async throws {
        let server = StubServer(Endpoint.alerts.emptyAnswer)
        _ = try await server.client().alerts(routeIDs: ["GLNELG"], stopIDs: Array(1...51), tripIDs: Array(1...101))

        let firstFifty = (1...50).map(String.init).joined(separator: ",")
        let nextFifty = (51...100).map(String.init).joined(separator: ",")
        let expected = ["/v1/alerts?routes=GLNELG&stops=\(firstFifty)&trips=\(firstFifty)", "/v1/alerts?stops=51&trips=\(nextFifty)", "/v1/alerts?trips=101"]
        #expect(server.urls == expected)
    }

    @Test func nothingToAskForNeedsNoRequest() async throws {
        let server = StubServer(.error(500))
        let alerts = try await server.client().alerts(routeIDs: [], stopIDs: [], tripIDs: [])

        #expect(alerts.alerts.isEmpty)
        #expect(abs(alerts.asOf.timeIntervalSinceNow) < 60)
        #expect(server.requests.isEmpty)
    }

    @Test(arguments: [
        "", " ", "not an address", "/alerts/12", "example.org/alerts", "javascript:alert(1)", "tel:+61800000000", "file:///etc/hosts", "https://",
        "https://exa mple.org/",
    ])
    func dropsAnAddressABrowserCannotOpen(_ address: String) async throws {
        let server = StubServer(.json(["as_of": 1798028040, "alerts": [["id": "a-1", "header": "Detour", "url": address]]] as [String: Any]))
        let alerts = try await server.client().alerts(routeIDs: ["GLNELG"], stopIDs: [], tripIDs: [])

        #expect(alerts.alerts == [LiveAlert(id: "a-1", header: "Detour")])
    }

    @Test func keepsWhatItCanReadOfAPartlyBrokenAnswer() async throws {
        let server = StubServer(
            .json(
                """
                {
                  "as_of": 1798028040,
                  "alerts": [
                    {"header": "No id"},
                    {"id": null, "header": "No id either"},
                    {
                      "id": "a-1", "header": 12, "description": ["x"], "url": 5, "cause": {}, "effect": false, "severity": "high",
                      "periods": [{"start": "soon", "end": 1798036400}, 7, null, {}, {"start": 1798100000, "until": 3}],
                      "routes": ["GLNELG", 30, null, "H30"],
                      "stops": [16281, "13602", "Stop 12", null, 1.5],
                      "trips": ["681204", "tram-7", 681377, null],
                      "network": "yes"
                    },
                    {"id": "a-2", "periods": "always", "routes": "GLNELG", "stops": 16281, "trips": null},
                    "alert",
                    null
                  ]
                }
                """))
        let alerts = try await server.client().alerts(routeIDs: ["GLNELG"], stopIDs: [], tripIDs: [])

        #expect(
            alerts.alerts == [
                LiveAlert(
                    id: "a-1", periods: [.init(end: date(1798036400)), .init(), .init(start: date(1798100000))], routeIDs: ["GLNELG", "H30"],
                    stopIDs: [16281, 13602], tripIDs: [681204, 681377]),
                LiveAlert(id: "a-2"),
            ])
    }
}
