import Foundation
import TorrensCore

/// Every line of a bundle, held in memory for search. A bundle has a few
/// hundred.
struct LineIndex: Sendable {
    struct Entry: Sendable {
        var route: RouteInfo
        /// The line's number or code as search compares it: "506h", "gawc".
        var code: String
        /// The line's name, as `PlaceText.searchable` reads it.
        var name: [UInt8]

        init(route: RouteInfo) {
            self.route = route
            code = LineIndex.code(route.shortName)
            name = PlaceText.searchable(route.longName)
        }
    }

    /// In the order results are listed: by number or code, then id.
    let entries: [Entry]

    /// How well a line matches, best first.
    enum Rank: Int, CaseIterable {
        /// Its number or code is the query: "506", "gawc".
        case code
        /// Its number or code starts with the query: "506" for 506H.
        case codeStart
        /// Its name starts with the query: "gawler" for "Gawler Central to City".
        case nameStart
        /// A later word of its name starts with the query.
        case nameWord
        /// Every query word starts a word of its name, in any order.
        case scattered
    }

    /// Text as a line's number or code is compared: its letters and digits,
    /// lower case. "J 1" and "j1" are the same.
    static func code(_ text: String) -> String {
        PlaceText.words(in: text).joined()
    }

    /// The best matches for `text`, at most `limit`: by rank, then by number
    /// or code. Among lines matched by name, trains and trams come before
    /// the rest: "gawler" means the Gawler line before the buses that start
    /// in Gawler.
    func search(_ text: String, limit: Int) -> [RouteInfo] {
        let code = Self.code(text)
        guard !code.isEmpty, let query = PlaceQuery(text) else { return [] }
        var found: [[RouteInfo]] = Array(repeating: [], count: Rank.allCases.count * 2)
        for entry in entries {
            guard let rank = Self.rank(of: entry, code: code, query: query) else { continue }
            let byName = rank.rawValue >= Rank.nameStart.rawValue
            let isRail = entry.route.mode == .train || entry.route.mode == .tram
            found[rank.rawValue * 2 + (byName && !isRail ? 1 : 0)].append(entry.route)
        }
        return Array(found.joined().prefix(limit))
    }

    static func rank(of entry: Entry, code: String, query: PlaceQuery) -> Rank? {
        if !entry.code.isEmpty {
            if entry.code == code { return .code }
            if entry.code.hasPrefix(code) { return .codeStart }
        }
        var best: Rank?
        for phrase in query.phrases {
            if entry.name.starts(with: phrase.atWordStart) { return .nameStart }
            if PlaceIndex.contains(entry.name, phrase.atWordStart) { best = .nameWord }
        }
        if let best { return best }
        let hasEveryWord = query.words.allSatisfy { readings in
            readings.contains { PlaceIndex.contains(entry.name, $0.scattered) }
        }
        return hasEveryWord ? .scattered : nil
    }
}

/// Puts the stops of a line's patterns into one list.
enum LineOrder {
    /// One list with every stop of `patterns`, each once. The first pattern
    /// sets the order; a stop only a later pattern has goes where that
    /// pattern has it: after the stop before it, or ahead of the stop after
    /// it when the pattern starts with stops the list lacks. A branch
    /// therefore sits beside the stretch it leaves from.
    static func merged<Stop: Hashable>(_ patterns: [[Stop]]) -> [Stop] {
        var order: [Stop] = []
        var listed = Set<Stop>()
        for pattern in patterns {
            // Where the last stop of this pattern that the list has is.
            var anchor: Int?
            var pending: [Stop] = []
            for stop in pattern {
                if listed.contains(stop) {
                    guard let index = order.firstIndex(of: stop) else { continue }
                    if !pending.isEmpty {
                        let at = anchor.map { $0 + 1 } ?? index
                        order.insert(contentsOf: pending, at: at)
                        anchor = (at <= index ? index + pending.count : index)
                        pending = []
                    } else {
                        anchor = index
                    }
                } else if !pending.contains(stop) {
                    pending.append(stop)
                    listed.insert(stop)
                }
            }
            if !pending.isEmpty {
                order.insert(contentsOf: pending, at: anchor.map { $0 + 1 } ?? order.count)
            }
        }
        return order
    }
}
