import Foundation
import TorrensCore

extension SQLiteTimetable {
    public func journeys(from origin: Place, to destination: Place, options: JourneyOptions, after: Date, limit: Int) async throws -> [Journey] {
        // A route filter asks for direct services on those routes and nothing else.
        if let routes = options.routes {
            return try await departures(from: origin, to: destination, routes: routes, after: after, limit: limit).map(Journey.init(direct:))
        }
        guard limit > 0 else { return [] }
        let planned = try planner().journeys(
            from: origin.id, to: destination.id, after: after, limit: limit, maxChanges: options.maxChanges, lastDay: bundleInfo.validTo)
        return try journeys(planned)
    }

    /// The planner, with the network read from the bundle on first use.
    func planner() throws -> JourneyPlanner {
        if let journeyPlanner { return journeyPlanner }
        let planner = try JourneyPlanner(reading: database)
        journeyPlanner = planner
        return planner
    }

    /// Adds what the planner leaves in the database: each ride's route and
    /// headsign, and each stop's name, address and code.
    private func journeys(_ planned: [PlannedJourney]) throws -> [Journey] {
        var tripIDs = Set<Int>()
        var stopIDs = Set<Int>()
        for leg in planned.flatMap(\.legs) {
            switch leg {
            case .ride(let ride):
                tripIDs.insert(ride.tripID)
                stopIDs.formUnion([ride.boardStop, ride.alightStop])
            case .walk(let walk):
                stopIDs.formUnion([walk.from, walk.to])
            }
        }
        guard !tripIDs.isEmpty else { return [] }

        var bindings = SQLBindings()
        let services = try database.rows(
            """
            SELECT t.id, \(Self.routeColumns), h.text
            FROM trip t
            JOIN route r ON r.id = t.route
            JOIN headsign h ON h.id = t.headsign
            WHERE t.id IN (\(bindings.list(tripIDs.sorted().map(SQLValue.int))))
            """, bindings.values
        ) { row in
            (row.int(0), (route: Self.route(row, at: 1), headsign: row.text(7)))
        }
        bindings = SQLBindings()
        let stops = try database.rows(
            "SELECT id, name, descr, code FROM stop WHERE id IN (\(bindings.list(stopIDs.sorted().map(SQLValue.int))))", bindings.values
        ) { row in
            (row.int(0), Self.stopRef(row, at: 0))
        }
        let service = Dictionary(services, uniquingKeysWith: { first, _ in first })
        let stop = Dictionary(stops, uniquingKeysWith: { first, _ in first })

        func named(_ id: Int) throws -> StopRef {
            guard let found = stop[id] else { throw TorrensError.corruptBundle("stop \(id) is used but not in the stop table") }
            return found
        }
        return try planned.map { journey in
            Journey(
                legs: try journey.legs.map { leg in
                    switch leg {
                    case .walk(let walk):
                        return .walk(Walk(from: try named(walk.from), to: try named(walk.to), metres: walk.metres, start: walk.start, end: walk.end))
                    case .ride(let ride):
                        guard let found = service[ride.tripID] else { throw TorrensError.corruptBundle("trip \(ride.tripID) has no route or headsign") }
                        return .ride(
                            Departure(
                                tripID: ride.tripID, serviceDate: ride.serviceDate, route: found.route, headsign: found.headsign,
                                departure: ride.departure, arrival: ride.arrival, boardStop: try named(ride.boardStop), alightStop: try named(ride.alightStop),
                                boardSequence: ride.boardSequence, alightSequence: ride.alightSequence))
                    }
                })
        }
    }
}
