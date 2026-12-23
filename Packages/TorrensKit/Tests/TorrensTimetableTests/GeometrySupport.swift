import Foundation
import TorrensCore

@testable import TorrensTimetable

/// Points written as (latitude, longitude) pairs.
func line(_ points: (Double, Double)...) -> [Coordinate] {
    points.map { Coordinate(latitude: $0.0, longitude: $0.1) }
}

/// The bytes a string of hex digits stands for.
func bytes(_ hex: String) -> Data {
    var data = Data()
    var rest = Substring(hex)
    while !rest.isEmpty {
        data.append(UInt8(rest.prefix(2), radix: 16)!)
        rest = rest.dropFirst(2)
    }
    return data
}

/// The five lines of the mini bundle, as `Tests/Fixtures/README.md` lists them
/// under "Route lines".
enum MiniLines {
    /// The outbound train: stops 100, 201, 203 at indexes 0, 3, 5.
    static let shape1 = line(
        (-34.92110, 138.59590), (-34.93000, 138.59650), (-34.94000, 138.59800), (-34.95007, 138.60022), (-34.96500, 138.60500),
        (-34.98010, 138.61010))
    static let shape1Points = "9ba4aa038cec9b0df30d78cf0fac02dd0fbc03a917bc07cb17fc07"

    /// The inbound train: stops 204, 202, 100 at indexes 0, 2, 5.
    static let shape2 = line(
        (-34.97990, 138.60990), (-34.96500, 138.60480), (-34.94990, 138.59990), (-34.94000, 138.59780), (-34.93000, 138.59630),
        (-34.92110, 138.59590))
    static let shape2Points = "8b80ab03fc819c0da417fb07cc17d307bc0fa303d00fab02f40d4f"

    /// Bus B1: stops 301 to 305 at indexes 0, 2, 4, 6, 8.
    static let shape3 = line(
        (-34.92410, 138.59840), (-34.92700, 138.60050), (-34.93000, 138.60100), (-34.93800, 138.60150), (-34.94499, 138.60310),
        (-34.95300, 138.60500), (-34.96000, 138.60600), (-34.97000, 138.60800), (-34.97900, 138.60900))
    static let shape3Points = "f3a8aa0380f09b0dc304a403d70464bf0c64f50ac002c10cfc02f70ac801cf0f9003870ec801"

    /// The detour of trip 3101: shape 3 with another point at index 5.
    static let shape4: [Coordinate] = {
        var points = shape3
        points[5] = Coordinate(latitude: -34.95300, longitude: 138.60900)
        return points
    }()
    static let shape4Points = "f3a8aa0380f09b0dc304a403d70464bf0c64f50ac002c10c9c09f70ad704cf0f9003870ec801"

    /// Bus B1X: stops 301, 304, 305 at indexes 1, 3, 5. It starts before its
    /// first stop and runs on past its last.
    static let shape5 = line(
        (-34.92350, 138.59780), (-34.92410, 138.59840), (-34.94000, 138.60700), (-34.96000, 138.60600), (-34.97000, 138.60800),
        (-34.97900, 138.60900), (-34.98000, 138.60850))
    static let shape5Points = "fba7aa0388ef9b0d7778eb18b80d9f1fc701cf0f9003870ec801c70163"
}

extension SQLiteTimetable {
    /// How many lines were read from the bundle and decoded so far.
    var lineLoadCount: Int { geometryCache?.loadCount ?? 0 }

    /// How many lines the cache holds.
    var heldLineCount: Int { geometryCache?.count ?? 0 }

    /// Starts over with an empty cache of the given size.
    func useGeometryCache(capacity: Int) {
        geometryCache = GeometryCache(capacity: capacity)
    }
}
