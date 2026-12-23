#if os(macOS)
    import Foundation
    import Testing
    import TorrensCore

    @testable import TorrensTimetable

    /// Checks the planner against the reference planner
    /// (`tools/journey-reference/router.py`) on a real bundle.
    ///
    /// Skipped unless `TORRENS_JOURNEY_BUNDLE` names a bundle file, so the
    /// normal test run needs neither a real bundle nor Python. The pairs and
    /// moments are chosen for feed 1734 (valid 2026-12-22 to 2027-04-09). On
    /// a release build it takes about four minutes, nearly all of it the
    /// reference in Python. A debug build takes several times as long.
    ///
    ///     TORRENS_JOURNEY_BUNDLE=/path/to/published.sqlite swift test -c release -Xswiftc -enable-testing --package-path Packages/TorrensKit --filter JourneyReference
    ///
    /// The reference leaves two things to chance: the order in which Python
    /// hands back the members of a `set`. Where two rides reach a stop at the
    /// same second, or two walks make a stop ready at the same second, that
    /// order picks the one it keeps. So the reference is run twice:
    ///
    /// - *pinned*, with its sets in ascending order, which is the order the
    ///   Swift planner uses. Every journey must then match ride for ride and
    ///   walk for walk.
    /// - as it is. Every journey must then set off and arrive at the same
    ///   seconds with as many rides. The journeys whose legs differ are
    ///   counted and printed: they are the equal choices.
    @Suite(.enabled(if: JourneyReference.bundle != nil), .serialized)
    struct JourneyReferenceTests {
        @Test func journeysMatchTheReference() async throws {
            let bundle = try #require(JourneyReference.bundle)
            let timetable = try SQLiteTimetable(url: bundle)
            let cases = JourneyReference.pairs.flatMap { pair in
                JourneyReference.moments.map { JourneyReference.Case(origin: pair.0, destination: pair.1, after: Int($0.1.timeIntervalSince1970)) }
            }

            // The reference, three runs side by side.
            async let pinnedTen = JourneyReference.run(cases, count: 10, pinned: true, bundle: bundle)
            async let pinnedTwenty = JourneyReference.run(cases, count: 20, pinned: true, bundle: bundle)
            async let plainTen = JourneyReference.run(cases, count: 10, pinned: false, bundle: bundle)

            var ten: [[Journey]] = []
            var twenty: [[Journey]] = []
            // What `departures` lists for each case, by `Departure.id`.
            var services: [[String: JourneyReference.Row]] = []
            for item in cases {
                let after = Date(timeIntervalSince1970: TimeInterval(item.after))
                let origin = Place(id: item.origin, name: "")
                let destination = Place(id: item.destination, name: "")
                ten.append(try await timetable.journeys(from: origin, to: destination, after: after, limit: 10))
                twenty.append(try await timetable.journeys(from: origin, to: destination, after: after, limit: 20))
                let direct = try await timetable.departures(from: origin, to: destination, routes: nil, after: after, limit: 2000)
                services.append(Dictionary(direct.map { ($0.id, JourneyReference.row(Journey(direct: $0))) }, uniquingKeysWith: { first, _ in first }))
            }

            // Ride for ride and walk for walk against the pinned reference.
            var compared = 0
            var loopServices = 0
            var changesSeen = Set<Int>()
            var emptyCases = 0
            for (found, expected) in [(ten, try await pinnedTen), (twenty, try await pinnedTwenty)] {
                #expect(expected.count == cases.count)
                for (index, item) in cases.enumerated() where index < expected.count {
                    let (theirs, changed) = JourneyReference.asDeparturesListsThem(expected[index], services: services[index])
                    let mine = JourneyReference.withinTheFirstBoard(found[index], of: item, reference: theirs)
                    compared += theirs.count
                    loopServices += changed
                    changesSeen.formUnion(mine.map { $0.legs.filter { $0.trip != nil }.count - 1 })
                    if theirs.isEmpty { emptyCases += 1 }
                    #expect(mine == theirs, "\(item) differs from the pinned reference")
                }
            }

            // Same times and rides against the reference as it is.
            let plain = try await plainTen
            var equalChoices: [String] = []
            for (index, item) in cases.enumerated() where index < plain.count {
                let theirs = JourneyReference.asDeparturesListsThem(plain[index], services: services[index]).rows
                let mine = JourneyReference.withinTheFirstBoard(ten[index], of: item, reference: theirs)
                #expect(mine.map(\.outline) == theirs.map(\.outline), "\(item) differs from the reference in times or rides")
                for (a, b) in zip(mine, theirs) where a != b {
                    equalChoices.append("\(item): \(a.summary) here, \(b.summary) in the reference")
                }
            }

            // The cases cover what they are meant to.
            #expect(changesSeen.isSuperset(of: [0, 1, 2, 3]))
            #expect(emptyCases > 0)
            #expect(JourneyReference.pairs.count >= 40)

            print("Journey reference: \(cases.count) cases, \(compared) journeys match the pinned reference ride for ride.")
            print("\(loopServices) of the reference's rows were a service at another call than departures lists it at.")
            print("Against the reference as it is, \(equalChoices.count) journeys take another of several equal choices:")
            equalChoices.forEach { print("  \($0)") }
        }

        /// A journey that is one ride and no walk is the service `departures`
        /// lists, on the real bundle too.
        @Test func directJourneysAreServicesDeparturesLists() async throws {
            let timetable = try SQLiteTimetable(url: try #require(JourneyReference.bundle))
            var checked = 0
            for pair in JourneyReference.pairs {
                for (_, after) in JourneyReference.moments {
                    let origin = Place(id: pair.0, name: "")
                    let destination = Place(id: pair.1, name: "")
                    let found = try await timetable.journeys(from: origin, to: destination, after: after, limit: 20)
                    let direct = found.filter { $0.legs.count == 1 }
                    guard !direct.isEmpty else { continue }
                    let listed = try await timetable.departures(from: origin, to: destination, routes: nil, after: after, limit: 2000)
                    let byID = Dictionary(listed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    for journey in direct {
                        let ride = journey.rides[0]
                        #expect(byID[ride.id] == ride, "\(pair) at \(after): trip \(ride.tripID)")
                        checked += 1
                    }
                }
            }
            #expect(checked > 0)
            print("Journey reference: \(checked) direct journeys are the rides departures lists.")
        }
    }

    enum JourneyReference {
        /// The bundle to check on, if the environment names one.
        static var bundle: URL? {
            ProcessInfo.processInfo.environment["TORRENS_JOURNEY_BUNDLE"].map { URL(filePath: $0) }
        }

        /// Origin and destination places of feed 1734, by stop id.
        static let pairs: [(Int, Int)] =
            // A direct service.
            [(3107, 101730), (3169, 2379), (6603, 3420), (3928, 3944), (930, 2384), (3123, 3021), (3610, 4562)]
            // A direct service, or one change.
            + [(1150, 100393), (3035, 2061), (101326, 3425), (100337, 481), (4762, 4840), (3932, 50093), (101246, 2103)]
            + [(3570, 1247), (3792, 101676), (4650, 4937)]
            // One change.
            + [(102680, 1102), (1541, 3281), (101564, 6037), (3382, 5022), (4915, 2282), (101866, 219), (955, 3374)]
            // One to three changes.
            + [(100351, 918), (941, 4138), (884, 2487), (1113, 3852), (102102, 101840), (4634, 3350)]
            + [(4494, 1698), (3516, 50019), (1829, 1165), (6962, 5556), (101715, 5344), (1428, 5820), (4824, 3631), (1192, 2117)]
            // Two changes.
            + [(1760, 8060), (2319, 4173), (3367, 1929), (5565, 103224), (102705, 6355), (6643, 100037)]
            // Two or three changes.
            + [(6000, 2822), (4020, 714), (100826, 1291), (5375, 100860), (2703, 103554), (2213, 5725)]
            // Three changes.
            + [(1087, 102926), (1604, 101170), (101061, 5826), (103001, 100825), (100922, 744), (6422, 435)]
            // Far apart: the better part of a day.
            + [(102894, 2612), (102896, 3544), (101227, 102984), (1602, 102253)]
            // No journey.
            + [(1338, 103463), (102734, 103373), (102738, 101920), (102735, 1493)]
            // A service that calls at the origin twice on its way.
            + [(5181, 5198), (102939, 102942), (243, 255), (102299, 103583)]
            // Stations, tram stops and the airport: Adelaide to Gawler Central,
            // Seaford to Outer Harbor, Moseley Square to the Entertainment
            // Centre, the airport to Adelaide, Belair to Grange, Paradise to
            // Flinders, Botanic Gardens to Moseley Square, Adelaide to Victor
            // Harbor, Aldinga to Gawler Central.
            + [(6665, 50087), (50023, 50062), (50115, 50088), (100223, 6665), (50037, 50047), (101704, 50121), (50120, 50115), (6665, 102968), (8135, 50087)]

        /// A weekday afternoon, a late night, just after midnight on a
        /// Saturday, and Sunday 4 April 2027, when the clocks go back at
        /// 03:00: half past midnight, and the second time the clock shows
        /// 02:30.
        static let moments: [(String, Date)] = [
            ("Wed 16:30", adelaide(20270210, 16, 30)),
            ("Wed 23:40", adelaide(20270210, 23, 40)),
            ("Sat 00:15", adelaide(20270213, 0, 15)),
            ("Sun 4 April 00:30", adelaide(20270404, 0, 30)),
            ("Sun 4 April 02:30 again", adelaide(20270404, 1, 30).addingTimeInterval(2 * 3600)),
        ]

        struct Case: Encodable, CustomStringConvertible {
            var origin: Int
            var destination: Int
            /// Seconds since 1970.
            var after: Int

            var description: String {
                let moment = moments.first { Int($0.1.timeIntervalSince1970) == after }?.0 ?? "\(after)"
                return "\(origin) to \(destination), \(moment)"
            }
        }

        /// A journey as the reference prints it. Times are seconds since 1970.
        struct Row: Decodable, Equatable {
            var dep: Int
            var arr: Int
            var legs: [Leg]

            /// When it sets off and arrives, and how many rides it has.
            var outline: [Int] { [dep, arr, legs.filter { $0.trip != nil }.count] }

            var summary: String {
                legs.map { leg in
                    if let trip = leg.trip {
                        "trip \(trip) \(leg.from ?? 0)#\(leg.fromSeq ?? 0)-\(leg.to ?? 0)#\(leg.toSeq ?? 0)"
                    } else {
                        "walk \(leg.walk ?? 0) s \(leg.from.map(String.init) ?? "origin")-\(leg.to.map(String.init) ?? "destination")"
                    }
                }.joined(separator: ", ")
            }
        }

        /// A ride (with `trip`) or a walk (with `walk`, its seconds). A walk
        /// from the origin has no `from`, one to the destination no `to`.
        struct Leg: Decodable, Equatable {
            var trip: Int?
            var date: Int?
            var from: Int?
            var to: Int?
            var fromSeq: Int?
            var toSeq: Int?
            var dep: Int?
            var arr: Int?
            var walk: Int?
        }

        static func row(_ journey: Journey) -> Row {
            let legs = journey.legs.enumerated().map { index, leg in
                switch leg {
                case .ride(let ride):
                    Leg(
                        trip: ride.tripID, date: ride.serviceDate.yyyymmdd, from: ride.boardStop.id, to: ride.alightStop.id, fromSeq: ride.boardSequence,
                        toSeq: ride.alightSequence, dep: Int(ride.departure.timeIntervalSince1970), arr: Int(ride.arrival.timeIntervalSince1970))
                case .walk(let walk):
                    Leg(
                        from: index == 0 ? nil : walk.from.id, to: index == journey.legs.count - 1 ? nil : walk.to.id,
                        walk: Int(walk.end.timeIntervalSince(walk.start)))
                }
            }
            return Row(dep: Int(journey.departure.timeIntervalSince1970), arr: Int(journey.arrival.timeIntervalSince1970), legs: legs)
        }

        /// The planner's rows that the reference can have: it looks 30 hours
        /// ahead, where the planner goes on through the days `departures`
        /// searches when its list is short. A row past the 30 hours counts only if the reference has
        /// that very journey (its last departure times can turn one up). And
        /// where the reference's list lost a row because one service was in
        /// it twice, the planner's list is one row longer: that row is left
        /// out.
        static func withinTheFirstBoard(_ journeys: [Journey], of item: Case, reference: [Row]) -> [Row] {
            let end = item.after + 30 * 3600
            let rows = journeys.map(row).filter { row in row.dep < end || reference.contains(row) }
            return rows.count == reference.count + 1 && Array(rows.dropLast()) == reference ? reference : rows
        }

        /// The reference's rows as the planner is to list them. The one known
        /// difference: a journey that is one ride and no walk is the ride
        /// `departures` lists for that service. Where a loop service calls at
        /// the origin twice the reference can list the second call, or both.
        /// So each such row is replaced by what `departures` lists (`services`,
        /// by `Departure.id`), once. `changed` counts the rows that differed.
        static func asDeparturesListsThem(_ reference: [Row], services: [String: Row]) -> (rows: [Row], changed: Int) {
            var listed = Set<String>()
            var rows: [Row] = []
            var changed = 0
            for row in reference {
                guard row.legs.count == 1, let trip = row.legs[0].trip, let date = row.legs[0].date, let service = services["\(date)-\(trip)"] else {
                    rows.append(row)
                    continue
                }
                if service != row { changed += 1 }
                if listed.insert("\(date)-\(trip)").inserted { rows.append(service) }
            }
            return (rows.sorted { ($0.dep, $0.arr) < ($1.dep, $1.arr) }, changed)
        }

        /// Runs the reference planner on every case and returns its journeys,
        /// `count` at most for each.
        static func run(_ cases: [Case], count: Int, pinned: Bool, bundle: URL) async throws -> [[Row]] {
            let reference = URL(filePath: #filePath).appending(path: "../../../../../tools/journey-reference").standardizedFileURL
            return try await withScratchFolder { folder in
                let input = folder.appending(path: "cases.json")
                let output = folder.appending(path: "journeys.json")
                try JSONEncoder().encode(cases).write(to: input)

                let python = Process()
                python.executableURL = URL(filePath: "/usr/bin/env")
                python.arguments = [
                    "python3", "-I", "-c", driver, reference.path(percentEncoded: false), bundle.path(percentEncoded: false), pinned ? "pinned" : "plain",
                    String(count), input.path(percentEncoded: false), output.path(percentEncoded: false),
                ]
                try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                    python.terminationHandler = { _ in done.resume() }
                    do { try python.run() } catch { done.resume(throwing: error) }
                }
                guard python.terminationStatus == 0 else { throw ScratchError(message: "the reference planner failed with status \(python.terminationStatus)") }
                let decoder = JSONDecoder()
                decoder.keyDecodingStrategy = .convertFromSnakeCase
                return try decoder.decode([[Row]].self, from: Data(contentsOf: output))
            }
        }

        /// Runs `router.board` with the app's settings and writes each
        /// journey as JSON. "pinned" makes every `set` in the reference hand
        /// back its members in ascending order, and the day's services come
        /// in order of id.
        static let driver = """
            import datetime as dt, json, sys
            reference, bundle, mode, count, source, target = sys.argv[1:7]
            sys.path.insert(0, reference)
            import router as R

            if mode == "pinned":
                class Ascending(set):
                    def __iter__(self):
                        return iter(sorted(set.__iter__(self)))
                R.set = Ascending
                active = R.Network.active_services
                R.Network.active_services = lambda self, date: sorted(active(self, date))

            net = R.Network(bundle)
            assert net.load_links(), "the bundle has no link table"
            params = R.Params(max_rides=4, min_change=120, access_walk=True, penalty=300)
            days, out = {}, []
            for case in json.load(open(source)):
                date = R.to_int(dt.datetime.fromtimestamp(case["after"], R.TZ).date())
                if date not in days:
                    days[date] = R.Day(net, date)
                day = days[date]
                journeys, _ = R.board(day, case["origin"], case["destination"], case["after"] - day.zero, int(count), params)
                rows = []
                for journey in journeys:
                    legs = []
                    for leg in journey["legs"]:
                        if leg["kind"] == "walk":
                            legs.append({"walk": leg["seconds"],
                                         "from": None if leg["from"] is None else net.stop_id[leg["from"]],
                                         "to": None if leg["to"] is None else net.stop_id[leg["to"]]})
                        else:
                            legs.append({"trip": leg["trip"], "date": leg["date"],
                                         "from": net.stop_id[leg["from"]], "to": net.stop_id[leg["to"]],
                                         "from_seq": leg["from_seq"], "to_seq": leg["to_seq"],
                                         "dep": day.zero + leg["dep"], "arr": day.zero + leg["arr"]})
                    rows.append({"dep": day.zero + journey["dep"], "arr": day.zero + journey["arr"], "legs": legs})
                out.append(rows)
            json.dump(out, open(target, "w"))
            """
    }
#endif
