import Foundation
import TorrensCore

/// Reads a timetable bundle (schema/bundle.sql) with the system SQLite.
///
/// The bundle is opened read-only and never written to. The actor owns the
/// connection, so queries run one at a time.
public actor SQLiteTimetable: TimetableQuerying {
    let database: SQLiteDatabase
    let bundleInfo: TimetableInfo
    /// The journey planner's loaded network, built on first use (see `Planner/`).
    var journeyPlanner: JourneyPlanner?
    /// Decoded route lines, kept between map requests (see `Geometry/`).
    var geometryCache: GeometryCache?
    /// The places search reads. Filled by the first search.
    var placeIndex: PlaceIndex?
    /// The lines search reads. Filled by the first search.
    var lineIndex: LineIndex?

    /// How many service days `departures` searches, counting from the Adelaide
    /// date of `after`. The service day before it is always searched as well.
    static let searchDays = 7

    /// Search text longer than this many UTF-8 bytes matches nothing.
    static let longestQuery = 200

    /// Opens the bundle read-only. Throws `TorrensError.unsupportedSchema` if
    /// its schema version is not `BundleSchema.supportedVersion`, and
    /// `TorrensError.corruptBundle` if it cannot be read.
    public init(url: URL) throws {
        let database = try SQLiteDatabase(readingFileAt: url)
        let pairs = try database.rows("SELECT key, value FROM meta") { ($0.text(0), $0.text(1)) }
        let meta = Dictionary(pairs, uniquingKeysWith: { first, _ in first })

        func number(_ key: String) throws -> Int {
            guard let value = meta[key].flatMap({ Int($0) }) else { throw TorrensError.corruptBundle("meta has no usable \(key)") }
            return value
        }

        let schemaVersion = try number("schema_version")
        guard schemaVersion == BundleSchema.supportedVersion else { throw TorrensError.unsupportedSchema(found: schemaVersion) }
        self.bundleInfo = TimetableInfo(
            feedVersion: try number("feed_version"),
            validFrom: ServiceDate(yyyymmdd: try number("feed_start")),
            validTo: ServiceDate(yyyymmdd: try number("feed_end")),
            schemaVersion: schemaVersion)
        self.database = database
    }

    public func info() async throws -> TimetableInfo {
        bundleInfo
    }

    // MARK: Places

    /// Finds places by name, stop number, street or suburb. Words match
    /// whatever their case, accents and punctuation, and a street type
    /// matches in either form: "wright road" finds "Stop 42 Wright Rd".
    ///
    /// A stop number or a name that starts with the query ranks first, so
    /// "Victoria Sq" finds the tram stop "Victoria Square" ahead of the bus
    /// stops "Stop G2 Victoria Sq". Then a match at the start of a later
    /// word, a match inside a word, a match in the address (which ends with
    /// the suburb), and last the query's words in any order across both.
    public func searchPlaces(matching text: String, limit: Int) async throws -> [Place] {
        // No name is anywhere near this long.
        guard text.utf8.count <= Self.longestQuery, limit > 0, let query = PlaceQuery(text) else { return [] }
        return try loadPlaceIndex().search(query, limit: limit)
    }

    /// The places search reads, loaded on the first search and kept.
    private func loadPlaceIndex() throws -> PlaceIndex {
        if let placeIndex { return placeIndex }
        // A stop code is a number. A station has none of its own: its
        // platforms' codes count.
        var codes: [Int: [String]] = [:]
        let pairs = try database.rows("SELECT IFNULL(parent, id), code FROM stop WHERE code IS NOT NULL", []) { ($0.int(0), $0.int(1)) }
        for (id, code) in pairs {
            codes[id, default: []].append(String(code))
        }
        let sql = """
            SELECT id, name, descr, code, is_station, modes FROM stop
            WHERE parent IS NULL AND modes <> 0
            ORDER BY name COLLATE \(NameOrder.collationName), id
            """
        let places = try database.rows(sql, []) { Self.place($0, at: 0) }
        let index = PlaceIndex(entries: places.map { PlaceIndex.Entry(place: $0, codes: codes[$0.id] ?? []) })
        placeIndex = index
        return index
    }

    // MARK: Lines

    public func searchRoutes(matching text: String, limit: Int) async throws -> [RouteInfo] {
        guard text.utf8.count <= Self.longestQuery, limit > 0 else { return [] }
        return try loadLineIndex().search(text, limit: limit)
    }

    /// The lines search reads, loaded on the first search and kept.
    private func loadLineIndex() throws -> LineIndex {
        if let lineIndex { return lineIndex }
        let sql = "SELECT \(Self.routeColumns) FROM route r ORDER BY r.short COLLATE \(NameOrder.collationName), r.gtfs_id"
        let index = LineIndex(entries: try database.rows(sql, []) { LineIndex.Entry(route: Self.route($0, at: 0)) })
        lineIndex = index
        return index
    }

    public func stops(onRoute routeID: String) async throws -> [LineDirection] {
        // The line's patterns, by direction: the one with the most stops
        // first, as it sets the order the others are fitted into.
        let patternSQL = """
            SELECT t.direction, t.pattern, COUNT(*), (SELECT COUNT(*) FROM pattern_stop ps WHERE ps.pattern_id = t.pattern) AS stops
            FROM trip t JOIN route r ON r.id = t.route
            WHERE r.gtfs_id = ?1
            GROUP BY t.direction, t.pattern
            ORDER BY t.direction, stops DESC, COUNT(*) DESC, t.pattern
            """
        let patterns = try database.rows(patternSQL, [.text(routeID)]) { (direction: $0.int(0), pattern: $0.int(1)) }
        guard !patterns.isEmpty else { return [] }
        // Where each direction is heading: what most trips of its longest
        // pattern say, as the trips of a short working name a nearer place.
        let headsignSQL = """
            SELECT h.text
            FROM trip t JOIN route r ON r.id = t.route JOIN headsign h ON h.id = t.headsign
            WHERE r.gtfs_id = ?1 AND t.pattern = ?2
            GROUP BY h.text
            ORDER BY COUNT(*) DESC, h.text
            LIMIT 1
            """
        var headsigns: [Int: String] = [:]
        for item in patterns where headsigns[item.direction] == nil {
            headsigns[item.direction] = try database.rows(headsignSQL, [.text(routeID), .int(item.pattern)]) { $0.text(0) }.first ?? ""
        }
        // A station stands for its platforms, and a place nothing calls at
        // is not there to choose.
        let stopSQL = """
            SELECT p.id, p.name, p.descr, p.code, p.is_station, p.modes
            FROM pattern_stop ps JOIN stop s ON s.id = ps.stop_id JOIN stop p ON p.id = IFNULL(s.parent, s.id)
            WHERE ps.pattern_id = ?1 AND p.modes <> 0
            ORDER BY ps.seq
            """
        var places: [Int: Place] = [:]
        var directions: [LineDirection] = []
        var order: [Int] = []
        for direction in patterns.map(\.direction) where !order.contains(direction) { order.append(direction) }
        for direction in order {
            var lists: [[Int]] = []
            for item in patterns where item.direction == direction {
                let stops = try database.rows(stopSQL, [.int(item.pattern)]) { Self.place($0, at: 0) }
                for place in stops { places[place.id] = place }
                lists.append(stops.map(\.id))
            }
            let stops = LineOrder.merged(lists).compactMap { places[$0] }
            if !stops.isEmpty { directions.append(LineDirection(headsign: headsigns[direction] ?? "", stops: stops)) }
        }
        // A train line's two directions serve the same stations: once is enough.
        if directions.count == 2, Set(directions[0].stops.map(\.id)) == Set(directions[1].stops.map(\.id)) {
            return [LineDirection(headsign: "", stops: directions[0].stops)]
        }
        return directions
    }

    public func place(id: Int) async throws -> Place? {
        let sql = "SELECT id, name, descr, code, is_station, modes FROM stop WHERE id = ?1 AND parent IS NULL"
        return try database.rows(sql, [.int(id)]) { Self.place($0, at: 0) }.first
    }

    public func destinations(from origin: Place) async throws -> [Place] {
        let originIDs = try stopIDs(of: origin)
        guard !originIDs.isEmpty else { return [] }

        var bindings = SQLBindings()
        let originID = bindings.add(.int(origin.id))
        let sql = """
            SELECT DISTINCT p.id, p.name, p.descr, p.code, p.is_station, p.modes
            \(Self.legJoin)
            JOIN stop s ON s.id = pb.stop_id
            JOIN stop p ON p.id = IFNULL(s.parent, s.id)
            WHERE pa.stop_id IN (\(bindings.list(originIDs.map(SQLValue.int))))
              AND \(Self.canBoardAndAlight)
              AND p.id <> \(originID)
            ORDER BY p.name COLLATE \(NameOrder.collationName), p.id
            """
        return try database.rows(sql, bindings.values) { Self.place($0, at: 0) }
    }

    // MARK: Services

    public func routes(from origin: Place, to destination: Place) async throws -> [RouteInfo] {
        let originIDs = try stopIDs(of: origin)
        let destinationIDs = try stopIDs(of: destination)
        guard !originIDs.isEmpty, !destinationIDs.isEmpty else { return [] }

        var bindings = SQLBindings()
        let sql = """
            SELECT DISTINCT \(Self.routeColumns)
            \(Self.legJoin)
            JOIN trip t ON t.pattern = pa.pattern_id
            JOIN route r ON r.id = t.route
            WHERE pa.stop_id IN (\(bindings.list(originIDs.map(SQLValue.int))))
              AND pb.stop_id IN (\(bindings.list(destinationIDs.map(SQLValue.int))))
              AND \(Self.canBoardAndAlight)
            ORDER BY r.short COLLATE \(NameOrder.collationName), r.gtfs_id
            """
        return try database.rows(sql, bindings.values) { Self.route($0, at: 0) }
    }

    public func departures(from origin: Place, to destination: Place, routes: Set<String>?, after: Date, limit: Int) async throws -> [Departure] {
        guard limit > 0, routes?.isEmpty != true else { return [] }
        let originIDs = try stopIDs(of: origin)
        let destinationIDs = try stopIDs(of: destination)
        guard !originIDs.isEmpty, !destinationIDs.isEmpty else { return [] }

        let today = AdelaideCalendar.serviceDate(for: after)
        var found: [Departure] = []
        // The day before comes first: its trips can run past midnight.
        for offset in -1..<Self.searchDays {
            let day = AdelaideCalendar.adding(days: offset, to: today)
            if day > bundleInfo.validTo { break }
            // Stop once the list is full and this day starts too late to
            // change it. A full list alone is not enough: yesterday's 24:30
            // leaves after today's 00:05.
            if found.count >= limit, found[limit - 1].departure <= AdelaideCalendar.date(on: day, secondsIntoServiceDay: 0) { break }

            found += try departures(
                on: day, from: originIDs, to: destinationIDs, routes: routes?.sorted(),
                notBefore: Self.wholeSecondsUp(from: AdelaideCalendar.date(on: day, secondsIntoServiceDay: 0), to: after), limit: limit)
            found.sort(by: Self.inDepartureOrder)
        }
        return Array(found.prefix(limit))
    }

    /// Timetable times are whole seconds. Rounding `after` up keeps a service
    /// that left half a second ago off the list.
    static func wholeSecondsUp(from start: Date, to after: Date) -> Int {
        Int(after.timeIntervalSince(start).rounded(.up))
    }

    public func calls(tripID: Int, serviceDate: ServiceDate) async throws -> [StopCall] {
        let sql = """
            SELECT ps.seq, t.start + o.arr, t.start + o.dep, ps.flags, s.id, s.name, s.descr, s.code
            FROM trip t
            JOIN pattern_stop ps ON ps.pattern_id = t.pattern
            JOIN timing_offset o ON o.timing_id = t.timing AND o.seq = ps.seq
            JOIN stop s ON s.id = ps.stop_id
            WHERE t.id = ?1
            ORDER BY ps.seq
            """
        return try database.rows(sql, [.int(tripID)]) { row in
            let flags = row.int(3)
            return StopCall(
                sequence: row.int(0),
                stop: Self.stopRef(row, at: 4),
                arrival: AdelaideCalendar.date(on: serviceDate, secondsIntoServiceDay: row.int(1)),
                departure: AdelaideCalendar.date(on: serviceDate, secondsIntoServiceDay: row.int(2)),
                canBoard: flags & 3 != 1,
                canAlight: (flags >> 2) & 3 != 1)
        }
    }

    // MARK: Queries

    /// The place's own stop id plus its children: the ids that can appear in
    /// `pattern_stop`. Empty if the bundle does not have the place.
    func stopIDs(of place: Place) throws -> [Int] {
        try database.rows("SELECT id FROM stop WHERE id = ?1 OR parent = ?1", [.int(place.id)]) { $0.int(0) }
    }

    /// The services of one service day that leave any of `origins` at or after
    /// `seconds` into that day and call later at any of `destinations`.
    ///
    /// One row per trip: its earliest such boarding and, for that boarding,
    /// the earliest alighting. A loop pattern or a station with both platforms
    /// in one pattern pairs a trip several times; `GROUP BY` keeps the pair
    /// with the smallest (departure, arrival), which SQLite guarantees is the
    /// row the other columns come from when a query has a single `MIN`.
    func departures(on day: ServiceDate, from origins: [Int], to destinations: [Int], routes: [String]?, notBefore seconds: Int, limit: Int) throws
        -> [Departure]
    {
        var bindings = SQLBindings()
        let date = bindings.add(.int(day.yyyymmdd))
        let weekday = bindings.add(.int(AdelaideCalendar.weekdayIndex(of: day)))
        let threshold = bindings.add(.int(seconds))
        let rowLimit = bindings.add(.int(limit))
        let originList = bindings.list(origins.map(SQLValue.int))
        let destinationList = bindings.list(destinations.map(SQLValue.int))
        let routeFilter = routes.map { "AND r.gtfs_id IN (\(bindings.list($0.map(SQLValue.text))))" } ?? ""
        let sql = """
            WITH active(id) AS (
              SELECT id FROM service
              WHERE start <= \(date) AND "end" >= \(date) AND (days >> \(weekday)) & 1 = 1
                AND id NOT IN (SELECT service_id FROM service_exception WHERE date = \(date) AND type = 2)
              UNION
              SELECT service_id FROM service_exception WHERE date = \(date) AND type = 1
            )
            SELECT t.id, t.start + oa.dep AS dep, t.start + ob.arr AS arr, \(Self.routeColumns), h.text,
                   sa.id, sa.name, sa.descr, sa.code, sb.id, sb.name, sb.descr, sb.code,
                   MIN((t.start + oa.dep) * 1000000 + t.start + ob.arr), pa.seq, pb.seq
            \(Self.legJoin)
            JOIN trip t ON t.pattern = pa.pattern_id
            JOIN timing_offset oa ON oa.timing_id = t.timing AND oa.seq = pa.seq
            JOIN timing_offset ob ON ob.timing_id = t.timing AND ob.seq = pb.seq
            JOIN route r ON r.id = t.route
            JOIN headsign h ON h.id = t.headsign
            JOIN stop sa ON sa.id = pa.stop_id
            JOIN stop sb ON sb.id = pb.stop_id
            WHERE pa.stop_id IN (\(originList))
              AND pb.stop_id IN (\(destinationList))
              AND \(Self.canBoardAndAlight)
              AND t.service IN (SELECT id FROM active)
              AND t.start + oa.dep >= \(threshold)
              \(routeFilter)
            GROUP BY t.id
            ORDER BY dep, arr, t.id
            LIMIT \(rowLimit)
            """
        return try database.rows(sql, bindings.values) { row in
            Departure(
                tripID: row.int(0),
                serviceDate: day,
                route: Self.route(row, at: 3),
                headsign: row.text(9),
                departure: AdelaideCalendar.date(on: day, secondsIntoServiceDay: row.int(1)),
                arrival: AdelaideCalendar.date(on: day, secondsIntoServiceDay: row.int(2)),
                boardStop: Self.stopRef(row, at: 10),
                alightStop: Self.stopRef(row, at: 14),
                boardSequence: row.int(19),
                alightSequence: row.int(20))
        }
    }

    // MARK: SQL fragments

    /// Every pair of a stop (`pa`) and a later stop (`pb`) of one pattern.
    static let legJoin = """
        FROM pattern_stop pa
        JOIN pattern_stop pb ON pb.pattern_id = pa.pattern_id AND pb.seq > pa.seq
        """

    /// Pickup or drop-off type 1 means "not available" (see `pattern_stop.flags`).
    static let canBoardAndAlight = "(pa.flags & 3) <> 1 AND ((pb.flags >> 2) & 3) <> 1"

    /// The columns `route(_:at:)` reads, for a `route` table aliased `r`.
    static let routeColumns = "r.gtfs_id, r.short, r.long, r.type, r.color, r.text_color"

    // MARK: Rows

    /// Reads `id, name, descr, code, is_station, modes` starting at `column`.
    static func place(_ row: SQLRow, at column: Int32) -> Place {
        Place(
            id: row.int(column), name: row.text(column + 1), detail: row.optionalText(column + 2), code: row.optionalInt(column + 3),
            isStation: row.int(column + 4) != 0, modes: ModeSet(rawValue: row.int(column + 5)))
    }

    /// Reads `id, name, descr, code` starting at `column`.
    static func stopRef(_ row: SQLRow, at column: Int32) -> StopRef {
        StopRef(id: row.int(column), name: row.text(column + 1), detail: row.optionalText(column + 2), code: row.optionalInt(column + 3))
    }

    /// Reads `routeColumns` starting at `column`.
    static func route(_ row: SQLRow, at column: Int32) -> RouteInfo {
        RouteInfo(
            id: row.text(column), shortName: row.text(column + 1), longName: row.text(column + 2), mode: Mode(routeType: row.int(column + 3)),
            colorHex: row.optionalText(column + 4), textColorHex: row.optionalText(column + 5))
    }

    // MARK: Ordering

    /// Names are put in order by SQLite (see `NameOrder`); departures from
    /// several service days are merged here.
    static func inDepartureOrder(_ lhs: Departure, _ rhs: Departure) -> Bool {
        if lhs.departure != rhs.departure { return lhs.departure < rhs.departure }
        if lhs.arrival != rhs.arrival { return lhs.arrival < rhs.arrival }
        if lhs.serviceDate != rhs.serviceDate { return lhs.serviceDate < rhs.serviceDate }
        return lhs.tripID < rhs.tripID
    }
}
