import Foundation
import TorrensCore

/// The words of a name or a query as search compares them: lower case,
/// without accents or punctuation, and with a street type always in its
/// short form, so "Wright Road" and "Wright Rd" are the same words.
enum PlaceText {
    /// A street type written out, and the short form the feed mostly uses.
    /// Both forms occur in the feed ("Rd" in a stop's name, "Road" in its
    /// address), so names and queries are both brought to the short one.
    static let shortForms: [String: String] = [
        "road": "rd", "street": "st", "avenue": "ave", "drive": "dr", "terrace": "tce", "highway": "hwy",
        "boulevard": "blvd", "crescent": "cres", "parade": "pde", "grove": "gr", "court": "ct", "place": "pl",
        "parkway": "pkwy", "square": "sq", "lane": "ln", "close": "cl", "circuit": "cct", "esplanade": "esp",
        "mount": "mt", "saint": "st", "corner": "cnr",
    ]

    /// The words of `text`: runs of letters and digits, lower case, accents
    /// removed. An apostrophe joins ("O'Connell" is "oconnell"); any other
    /// punctuation separates.
    static func words(in text: String) -> [String] {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
        var words: [String] = []
        var word = ""
        for character in folded {
            if character.isLetter || character.isNumber {
                word.append(character)
            } else if character == "'" || character == "\u{2019}" {
                continue
            } else if !word.isEmpty {
                words.append(word)
                word = ""
            }
        }
        if !word.isEmpty { words.append(word) }
        return words
    }

    /// A name as search reads it: its words, street types in short form,
    /// each with a space before and after, as UTF-8. A word start is then
    /// " w" and a whole word " w ".
    static func searchable(_ text: String) -> [UInt8] {
        var bytes: [UInt8] = [0x20]
        for word in words(in: text) {
            bytes.append(contentsOf: (shortForms[word] ?? word).utf8)
            bytes.append(0x20)
        }
        return bytes
    }
}

/// What a query asks for, ready to compare with `PlaceText.searchable` text.
struct PlaceQuery: Sendable {
    /// A query word and how it must match.
    struct Word: Hashable, Sendable {
        var text: String
        /// A street type that was written out: it matches that whole word
        /// only, so "square" does not find "Squire St".
        var isWhole: Bool

        /// What the word looks like on its own, away from the query's other
        /// words: the start of a word, or all of one. A number is all of
        /// one, or "stop 9" would find every stop at number 90 of a street.
        var scattered: [UInt8] {
            let whole = isWhole || text.allSatisfy(\.isNumber)
            return Array((" " + text + (whole ? " " : "")).utf8)
        }
    }

    /// The query as one run of text, in every reading of its last word.
    /// A name that contains one of them has the words side by side.
    let phrases: [Phrase]
    /// The readings of each query word, for names that have the words in
    /// another order or spread over the name and the address.
    let words: [[Word]]
    /// The digits of a query made of digits alone: it may be a stop number.
    let code: String?

    struct Phrase: Sendable {
        /// Matches where a word starts.
        var atWordStart: [UInt8]
        /// Matches inside a word too. `nil` when the phrase starts with a
        /// whole word.
        var anywhere: [UInt8]?
    }

    /// `nil` when `text` has no letters or digits to look for.
    init?(_ text: String) {
        let raw = PlaceText.words(in: text)
        guard !raw.isEmpty else { return nil }
        var words: [[Word]] = []
        for (index, word) in raw.enumerated() {
            if let short = PlaceText.shortForms[word] {
                words.append([Word(text: short, isWhole: true)])
                continue
            }
            var readings = [Word(text: word, isWhole: false)]
            // The last word may still be being typed: "wright roa" is on its
            // way to "wright road".
            if index == raw.count - 1, word.count >= 2 {
                for (long, short) in PlaceText.shortForms.sorted(by: { $0.key < $1.key }) where long.hasPrefix(word) {
                    let reading = Word(text: short, isWhole: true)
                    if !readings.contains(reading) { readings.append(reading) }
                }
            }
            words.append(readings)
        }
        self.words = words

        let leading = words.dropLast().map { $0[0] }
        phrases = words[words.count - 1].map { last in
            let all = leading + [last]
            var body = all.map(\.text).joined(separator: " ")
            if last.isWhole { body += " " }
            let startsWhole = all[0].isWhole
            return Phrase(atWordStart: Array((" " + body).utf8), anywhere: startsWhole ? nil : Array(body.utf8))
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        code = trimmed.allSatisfy { $0.isASCII && $0.isNumber } ? trimmed : nil
    }
}

/// Every place of a bundle that has a service, held in memory for search.
/// A bundle has under ten thousand, and a search reads them all: far less
/// work than it sounds, and it lets "road" find "Rd" and a suburb find its
/// stops, which SQLite's pattern matching cannot.
struct PlaceIndex: Sendable {
    struct Entry: Sendable {
        var place: Place
        /// The stop's own number and, for a station, its platforms' numbers.
        var codes: [String]
        var name: [UInt8]
        /// The address, which ends with the suburb. Empty when there is none.
        var address: [UInt8]
        /// Name then address, for queries that draw on both.
        var all: [UInt8]

        init(place: Place, codes: [String]) {
            self.place = place
            self.codes = codes
            name = PlaceText.searchable(place.name)
            address = place.detail.map(PlaceText.searchable) ?? []
            all = name + address
        }
    }

    /// In the order results are listed: by name, then id.
    let entries: [Entry]

    /// How well a place matches, best first.
    enum Rank: Int, CaseIterable {
        /// Its stop number, or its name starts with the query.
        case start
        /// A later word of its name starts with the query.
        case wordStart
        /// The query is inside a word of its name.
        case inside
        /// Its address has the query: a suburb, or a street the stop is on
        /// but not named after.
        case address
        /// Every query word starts a word of its name or address, in any
        /// order: "wright road para vista", "king william north".
        case scattered
    }

    /// The best matches for `query`, at most `limit`: by rank, then in name
    /// order.
    func search(_ query: PlaceQuery, limit: Int) -> [Place] {
        var found: [[Place]] = Array(repeating: [], count: Rank.allCases.count)
        for entry in entries {
            if let rank = Self.rank(of: entry, for: query) {
                found[rank.rawValue].append(entry.place)
            }
        }
        return Array(found.joined().prefix(limit))
    }

    static func rank(of entry: Entry, for query: PlaceQuery) -> Rank? {
        if let code = query.code, entry.codes.contains(where: { $0.hasPrefix(code) }) { return .start }
        var best: Rank?
        for phrase in query.phrases {
            if entry.name.starts(with: phrase.atWordStart) { return .start }
            if best != .wordStart, contains(entry.name, phrase.atWordStart) {
                best = .wordStart
            } else if best == nil, let anywhere = phrase.anywhere, contains(entry.name, anywhere) {
                best = .inside
            }
        }
        if let best { return best }
        if query.phrases.contains(where: { contains(entry.address, $0.atWordStart) }) { return .address }
        let hasEveryWord = query.words.allSatisfy { readings in
            readings.contains { contains(entry.all, $0.scattered) }
        }
        return hasEveryWord ? .scattered : nil
    }

    /// Whether `text` has `pattern` in it. Both are short, so the plain
    /// search is the fast one.
    static func contains(_ text: [UInt8], _ pattern: [UInt8]) -> Bool {
        guard !pattern.isEmpty, text.count >= pattern.count else { return false }
        let first = pattern[0]
        let last = text.count - pattern.count
        var start = 0
        while start <= last {
            if text[start] == first {
                var offset = 1
                while offset < pattern.count, text[start + offset] == pattern[offset] { offset += 1 }
                if offset == pattern.count { return true }
            }
            start += 1
        }
        return false
    }
}
