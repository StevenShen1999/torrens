import Foundation
import Observation
import TorrensCore

/// A line to draw: one ride along its route, or one walk.
struct MapLine: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case ride(RouteInfo)
        case walk
    }

    /// The leg's position in the journey.
    var id: Int
    var kind: Kind
    /// In order, at least two.
    var points: [Coordinate]
}

/// A stop of the journey: where a ride boards or gets off, or where a walk
/// at either end of the journey starts or finishes.
struct MapStop: Identifiable, Equatable, Sendable {
    enum Role: Equatable, Sendable {
        case start
        case change
        case end
    }

    /// The stop id.
    var id: Int
    var name: String
    var coordinate: Coordinate
    var role: Role
    /// What happens here, e.g. "Get off bus B1, walk from here".
    var summary: String

    /// What VoiceOver says for the marker.
    var spokenLabel: String { "\(name). \(summary)" }
}

/// A vehicle running one of the journey's rides.
struct MapVehicle: Identifiable, Equatable, Sendable {
    var id: String
    var coordinate: Coordinate
    /// Degrees clockwise from north, when the feed gives one.
    var bearing: Double?
    var route: RouteInfo
    var headsign: String

    /// What VoiceOver says for the marker, e.g. "Bus B1 to Hilltop".
    var spokenLabel: String { "\(route.mode.label) \(route.badgeText) to \(headsign)" }

    /// E.g. "Heading south-east". `nil` without a bearing.
    var spokenDirection: String? { bearing.map { "Heading \(MapText.compassPoint(bearing: $0))" } }
}

/// The part of the map to show, as a centre and the degrees it spans.
struct MapRegion: Equatable, Sendable {
    var center: Coordinate
    var latitudeSpan: Double
    var longitudeSpan: Double

    /// How much wider than the journey the region is, so stop names and the
    /// ends of lines are not against the edge of the screen.
    static let padding = 1.4
    /// The smallest span, about 450 m north to south: a journey that is one
    /// point, or one short walk, is not shown at rooftop scale.
    static let minimumSpan = 0.004

    /// Central Adelaide, for a journey that has nothing to draw.
    static let fallback = MapRegion(center: Coordinate(latitude: -34.9285, longitude: 138.6007), latitudeSpan: 0.12, longitudeSpan: 0.12)

    /// The region that holds every point, or `nil` when there are none.
    static func fitting(_ points: [Coordinate]) -> MapRegion? {
        guard let first = points.first else { return nil }
        var south = first.latitude
        var north = first.latitude
        var west = first.longitude
        var east = first.longitude
        for point in points.dropFirst() {
            south = min(south, point.latitude)
            north = max(north, point.latitude)
            west = min(west, point.longitude)
            east = max(east, point.longitude)
        }
        return MapRegion(
            center: Coordinate(latitude: (south + north) / 2, longitude: (west + east) / 2),
            latitudeSpan: max((north - south) * padding, minimumSpan),
            longitudeSpan: max((east - west) * padding, minimumSpan)
        )
    }
}

/// Something the map could not show, said in a small note over it.
enum MapNote: Equatable, Sendable, CaseIterable {
    /// The timetable has no positions for this journey.
    case routeUnavailable
    /// The backend failed. The map stays; asking goes on.
    case liveUnavailable
    /// The backend is on a newer timetable. Asking has stopped.
    case timetableOutdated

    var text: String {
        switch self {
        case .routeUnavailable: "This journey can't be drawn on the map."
        case .liveUnavailable: "Live vehicle positions aren't available right now."
        case .timetableOutdated: "Waiting for the new timetable to show live vehicle positions."
        }
    }
}

enum MapText {
    private static let points = ["north", "north-east", "east", "south-east", "south", "south-west", "west", "north-west"]

    /// The nearest of the eight compass points to a bearing in degrees
    /// clockwise from north. Any number of turns is accepted.
    static func compassPoint(bearing: Double) -> String {
        let turn = bearing.truncatingRemainder(dividingBy: 360)
        let degrees = turn < 0 ? turn + 360 : turn
        return points[Int((degrees / 45).rounded()) % 8]
    }
}

/// Everything the journey map draws, as plain values: the line of each ride
/// and walk, the stops, the region to start on, the vehicles running the
/// rides, and what could not be shown.
@MainActor
@Observable
final class JourneyMapModel {
    /// The time between two requests for vehicle positions.
    static let pollInterval: Duration = .seconds(15)
    /// A vehicle that reported its position longer ago than this is left out.
    static let stalePositionAge: TimeInterval = 5 * 60
    /// Trip ids repeat every service day, so a vehicle is only looked for
    /// while its ride is at most this far away in time. The same margin as
    /// `LivePredictions.largestDeviation`.
    static let largestRideDistance: TimeInterval = 6 * 3600

    let journey: Journey
    let userLocation: UserLocation

    /// `false` until the lines and stops have been read from the timetable.
    private(set) var isLoaded = false
    private(set) var lines: [MapLine] = []
    private(set) var stops: [MapStop] = []
    /// The region that holds the whole journey. `nil` when nothing of it can
    /// be drawn.
    private(set) var region: MapRegion?
    private(set) var vehicles: [MapVehicle] = []
    /// What the map says it cannot show, most important first.
    private(set) var notes: [MapNote] = []

    private let timetable: any TimetableQuerying
    private let live: (any LiveQuerying)?
    private let now: @Sendable () -> Date
    private let pause: @Sendable (Duration) async throws -> Void

    private var feedVersion: Int?
    private var reported: [LiveVehicle] = []
    /// When `reported` was received.
    private var reportedAt: Date?
    private var liveNote: MapNote?
    /// The backend is on a newer timetable than the map's: there are no
    /// vehicles until the app has it too.
    var needsNewTimetable: Bool { liveNote == .timetableOutdated }
    private var hasNothingToDraw = false

    /// - Parameters:
    ///   - timetable: The timetable the journey came from. The map keeps it
    ///     even if a newer one is installed while it is on screen.
    ///   - live: `nil` without a backend: no vehicles, and nothing is asked.
    ///   - pause: Waits between two requests for vehicles and throws when
    ///     the wait is cancelled. Tests pass their own, so they do not sleep.
    init(
        journey: Journey,
        timetable: any TimetableQuerying,
        live: (any LiveQuerying)?,
        now: @escaping @Sendable () -> Date,
        location: any LocationAuthority,
        pause: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.journey = journey
        self.timetable = timetable
        self.live = live
        self.now = now
        self.pause = pause
        userLocation = UserLocation(authority: location)
    }

    // MARK: Lines and stops

    /// Reads the journey's lines and stop positions. Does the work once; a
    /// part the timetable cannot give is left out without failing the rest.
    func load() async {
        guard !isLoaded else { return }
        let visits = Self.visits(of: journey)
        var positions = (try? await timetable.coordinates(ofStops: visits.map(\.stop.id))) ?? [:]

        var paths: [Int: [Coordinate]] = [:]
        for (index, leg) in journey.legs.enumerated() {
            guard case .ride(let ride) = leg else { continue }
            let found = try? await timetable.path(tripID: ride.tripID, serviceDate: ride.serviceDate, from: ride.boardSequence, to: ride.alightSequence)
            let points = found ?? []
            paths[index] = points
            // A line starts and ends at its stops, so it can place a stop the
            // timetable has no position for.
            if positions[ride.boardStop.id] == nil, let first = points.first {
                positions[ride.boardStop.id] = first
            }
            if positions[ride.alightStop.id] == nil, points.count > 1, let last = points.last {
                positions[ride.alightStop.id] = last
            }
        }
        // The screen went away mid-read: leave it for the next time it opens.
        guard !Task.isCancelled, !isLoaded else { return }

        var drawn: [MapLine] = []
        for (index, leg) in journey.legs.enumerated() {
            switch leg {
            case .ride(let ride):
                if let points = paths[index], points.count > 1 {
                    drawn.append(MapLine(id: index, kind: .ride(ride.route), points: points))
                }
            case .walk(let walk):
                if let from = positions[walk.from.id], let to = positions[walk.to.id], from != to {
                    drawn.append(MapLine(id: index, kind: .walk, points: [from, to]))
                }
            }
        }
        let placed = visits.enumerated().compactMap { index, visit -> MapStop? in
            guard let coordinate = positions[visit.stop.id] else { return nil }
            let role: MapStop.Role = index == 0 ? .start : index == visits.count - 1 ? .end : .change
            return MapStop(id: visit.stop.id, name: visit.stop.name, coordinate: coordinate, role: role, summary: visit.summary)
        }

        lines = drawn
        stops = placed
        region = MapRegion.fitting(drawn.flatMap(\.points) + placed.map(\.coordinate))
        hasNothingToDraw = drawn.isEmpty && placed.isEmpty
        isLoaded = true
        updateNotes()
    }

    /// A stop of the journey with everything that happens there.
    private struct Visit {
        var stop: StopRef
        var events: [String]

        var summary: String {
            let text = events.joined(separator: ", ")
            return text.prefix(1).uppercased() + text.dropFirst()
        }
    }

    /// The journey's stops in the order they are reached, each once.
    private static func visits(of journey: Journey) -> [Visit] {
        var visits: [Visit] = []
        func add(_ stop: StopRef, _ event: String) {
            if let index = visits.firstIndex(where: { $0.stop.id == stop.id }) {
                visits[index].events.append(event)
            } else {
                visits.append(Visit(stop: stop, events: [event]))
            }
        }
        for leg in journey.legs {
            switch leg {
            case .ride(let ride):
                let service = "\(ride.route.mode.label.lowercased()) \(ride.route.badgeText)"
                add(ride.boardStop, "board \(service)")
                add(ride.alightStop, "get off \(service)")
            case .walk(let walk):
                add(walk.from, "walk from here")
                add(walk.to, "walk to here")
            }
        }
        return visits
    }

    // MARK: Vehicles

    /// Asks for the vehicles running the journey's rides, now and then every
    /// `pollInterval`, until the task it runs in is cancelled or the backend
    /// says the timetable is outdated. Returns at once without a backend.
    /// Run it while the map is on screen and the app is active.
    func pollVehicles() async {
        guard let live, liveNote != .timetableOutdated else { return }
        while !Task.isCancelled {
            await refreshVehicles(from: live)
            if liveNote == .timetableOutdated { return }
            do {
                try await pause(Self.pollInterval)
            } catch {
                return
            }
        }
    }

    private func refreshVehicles(from live: any LiveQuerying) async {
        // Back after a while away: positions that went stale meanwhile go
        // before the answer comes, not after.
        vehicles = shown(reported, at: now())
        let tripIDs = currentTripIDs(at: now())
        if tripIDs.isEmpty {
            // No ride is near enough in time to have a vehicle of its own.
            reported = []
            liveNote = nil
        } else {
            do {
                let version = try await currentFeedVersion()
                reported = try await live.vehicles(feedVersion: version, tripIDs: tripIDs, routeIDs: []).vehicles
                reportedAt = now()
                liveNote = nil
            } catch LiveError.outdatedTimetable {
                reported = []
                liveNote = .timetableOutdated
            } catch {
                // Leaving the screen cancels the request: that is not a failure.
                guard !Task.isCancelled else { return }
                liveNote = .liveUnavailable
            }
        }
        // After a failure the last positions stay until they are stale.
        vehicles = shown(reported, at: now())
        updateNotes()
    }

    private func currentFeedVersion() async throws -> Int {
        if let feedVersion { return feedVersion }
        let version = try await timetable.info().feedVersion
        feedVersion = version
        return version
    }

    /// The trip ids of the rides that could have a vehicle out at `date`.
    private func currentTripIDs(at date: Date) -> [Int] {
        var ids: [Int] = []
        for ride in journey.rides where !ids.contains(ride.tripID) {
            let isNear =
                date >= ride.departure.addingTimeInterval(-Self.largestRideDistance)
                && date <= ride.arrival.addingTimeInterval(Self.largestRideDistance)
            if isNear { ids.append(ride.tripID) }
        }
        return ids
    }

    /// The vehicles to draw: on one of the journey's trips, with a position
    /// that is not stale, each once.
    private func shown(_ reported: [LiveVehicle], at date: Date) -> [MapVehicle] {
        var result: [MapVehicle] = []
        for vehicle in reported {
            guard let ride = journey.rides.first(where: { $0.tripID == vehicle.tripID }) else { continue }
            // A position without a time of its own is as old as its answer.
            if let at = vehicle.at ?? reportedAt, date.timeIntervalSince(at) > Self.stalePositionAge { continue }
            guard !result.contains(where: { $0.id == vehicle.id }) else { continue }
            result.append(MapVehicle(id: vehicle.id, coordinate: vehicle.coordinate, bearing: vehicle.bearing, route: ride.route, headsign: ride.headsign))
        }
        return result
    }

    private func updateNotes() {
        notes = [hasNothingToDraw ? MapNote.routeUnavailable : nil, liveNote].compactMap { $0 }
    }
}
