import Foundation
import TorrensCore

/// Distances on the map, good to a metre or so across a city: the ground is
/// taken as flat around the points in question.
enum MapGeometry {
    private static let metresPerDegree = 111_320.0

    /// Where a point falls on a line.
    struct Projection: Equatable {
        /// How far the point is from the line.
        var metres: Double
        /// The place on the line nearest the point.
        var point: Coordinate
        /// The index of the line's point that comes just before `point`.
        var segment: Int
        /// How far along the line `point` is, from the line's start.
        var along: Double
    }

    static func metres(from a: Coordinate, to b: Coordinate) -> Double {
        let (x, y) = offset(of: b, from: a)
        return (x * x + y * y).squareRoot()
    }

    /// The length of a line.
    static func length(of line: [Coordinate]) -> Double {
        zip(line, line.dropFirst()).reduce(0) { $0 + metres(from: $1.0, to: $1.1) }
    }

    /// The place on `line` nearest `point`. `nil` for a line without a point.
    /// Where the line passes the point twice, the first pass wins a tie.
    static func project(_ point: Coordinate, onto line: [Coordinate]) -> Projection? {
        guard let first = line.first else { return nil }
        var best = Projection(metres: metres(from: point, to: first), point: first, segment: 0, along: 0)
        var travelled = 0.0
        for (index, (a, b)) in zip(line, line.dropFirst()).enumerated() {
            let (bx, by) = offset(of: b, from: a)
            let (px, py) = offset(of: point, from: a)
            let lengthSquared = bx * bx + by * by
            let along = lengthSquared > 0 ? min(max((px * bx + py * by) / lengthSquared, 0), 1) : 0
            let nearest = Coordinate(
                latitude: a.latitude + (b.latitude - a.latitude) * along, longitude: a.longitude + (b.longitude - a.longitude) * along)
            let distance = metres(from: point, to: nearest)
            let length = lengthSquared.squareRoot()
            if distance < best.metres {
                best = Projection(metres: distance, point: nearest, segment: index, along: travelled + length * along)
            }
            travelled += length
        }
        return best
    }

    /// The part of `line` from `projection` to its end.
    static func rest(of line: [Coordinate], from projection: Projection) -> [Coordinate] {
        [projection.point] + line.dropFirst(projection.segment + 1)
    }

    /// `point` in metres east and north of `origin`.
    private static func offset(of point: Coordinate, from origin: Coordinate) -> (x: Double, y: Double) {
        let east = (point.longitude - origin.longitude) * metresPerDegree * cos(origin.latitude * .pi / 180)
        let north = (point.latitude - origin.latitude) * metresPerDegree
        return (east, north)
    }
}
