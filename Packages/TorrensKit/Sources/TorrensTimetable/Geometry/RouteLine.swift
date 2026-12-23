import Foundation
import TorrensCore

/// One row of the bundle's `shape` table, decoded: the line a pattern's trips
/// follow, and where along it each stop of the pattern is.
struct RouteLine: Hashable, Sendable {
    /// The line's points, in order.
    let points: [Coordinate]
    /// The index into `points` of each stop of the pattern, by stop sequence.
    /// It never goes down. Two stops can share an index, and the first stop's
    /// can be above 0. An index can lie past the end of `points` in a damaged
    /// bundle: `path(from:to:)` checks.
    let stops: [Int]

    init(points: [Coordinate], stops: [Int]) {
        self.points = points
        self.stops = stops
    }

    /// Decodes the two blobs of a `shape` row. Nil when either cannot be
    /// decoded (see `points(in:)` and `stops(in:)`).
    init?(points: Data, stops: Data) {
        guard let points = Self.points(in: points), let stops = Self.stops(in: stops) else { return nil }
        self.init(points: points, stops: stops)
    }

    /// The part of the line from stop sequence `first` to `last`, both ends
    /// included: a single point when the two stops share an index. Nil when
    /// `first` is not below `last` or the line does not cover both.
    func path(from first: Int, to last: Int) -> [Coordinate]? {
        guard first >= 0, first < last, last < stops.count, stops[last] < points.count else { return nil }
        return Array(points[stops[first]...stops[last]])
    }

    /// Stored coordinates are whole multiples of 1e-5 degrees.
    static let unitsPerDegree = 100_000.0

    /// `shape.points`: zigzag varints, the (latitude, longitude) of the first
    /// point and then the step to each next one. Nil for a blob that is not a
    /// whole list of varints, has a latitude without a longitude, or holds a
    /// point that is nowhere on Earth.
    static func points(in blob: Data) -> [Coordinate]? {
        guard let numbers = Varint.numbers(in: blob), numbers.count.isMultiple(of: 2) else { return nil }
        var points: [Coordinate] = []
        points.reserveCapacity(numbers.count / 2)
        var latitude: Int64 = 0
        var longitude: Int64 = 0
        for index in stride(from: 0, to: numbers.count, by: 2) {
            let (nextLatitude, latitudeOverflowed) = latitude.addingReportingOverflow(Varint.zigzag(numbers[index]))
            let (nextLongitude, longitudeOverflowed) = longitude.addingReportingOverflow(Varint.zigzag(numbers[index + 1]))
            // Ranges, not `abs`, which traps on the smallest number there is.
            guard !latitudeOverflowed, !longitudeOverflowed, (-9_000_000...9_000_000).contains(nextLatitude),
                (-18_000_000...18_000_000).contains(nextLongitude)
            else { return nil }
            latitude = nextLatitude
            longitude = nextLongitude
            // Dividing gives the double nearest to the decimal number that was
            // stored; multiplying by 1e-5 would not.
            points.append(Coordinate(latitude: Double(latitude) / unitsPerDegree, longitude: Double(longitude) / unitsPerDegree))
        }
        return points
    }

    /// `shape.stops`: unsigned varints, the index of the first stop and then
    /// the increase to each next one. Nil for a blob that is not a whole list
    /// of varints or holds an index too large to count with.
    static func stops(in blob: Data) -> [Int]? {
        guard let numbers = Varint.numbers(in: blob) else { return nil }
        var stops: [Int] = []
        stops.reserveCapacity(numbers.count)
        var index = 0
        for number in numbers {
            guard let increase = Int(exactly: number) else { return nil }
            let (next, overflowed) = index.addingReportingOverflow(increase)
            guard !overflowed else { return nil }
            index = next
            stops.append(index)
        }
        return stops
    }
}
