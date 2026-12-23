import Foundation
import TorrensCore

/// Decoded route lines kept between map requests. `SQLiteTimetable` keeps one
/// in `geometryCache`.
///
/// A map asks for the line of every ride of a journey, and again each time it
/// opens, so the lines asked for last are kept: at most `capacity` of them,
/// the one unused for longest making room for a new one. A line that could
/// not be read is remembered too, so a damaged row is not decoded again on
/// every request.
///
/// Not safe to share: it lives inside the `SQLiteTimetable` actor.
final class GeometryCache {
    /// A typical line of the Adelaide feed has about 160 points and the
    /// longest about 2,100, at 16 bytes a point: 32 lines are about 80 kB,
    /// and never much more than 1 MB.
    static let defaultCapacity = 32

    let capacity: Int
    /// How many times a line was loaded because the cache did not have it.
    private(set) var loadCount = 0
    private var lines: [Int: RouteLine?] = [:]
    /// The ids in `lines`, the one used longest ago first.
    private var order: [Int] = []

    init(capacity: Int = GeometryCache.defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    /// How many lines are held.
    var count: Int { lines.count }

    /// Whether the line of `shape` row `id` is held.
    func holds(_ id: Int) -> Bool {
        lines[id] != nil
    }

    /// The line of `shape` row `id`, from the cache or else from `load`, which
    /// returns nil for a line that cannot be read.
    func line(_ id: Int, load: () -> RouteLine?) -> RouteLine? {
        if let held = lines[id] {
            if let position = order.firstIndex(of: id) { order.append(order.remove(at: position)) }
            return held
        }
        loadCount += 1
        let line = load()
        if lines.count >= capacity {
            lines[order.removeFirst()] = nil
        }
        lines.updateValue(line, forKey: id)
        order.append(id)
        return line
    }
}
