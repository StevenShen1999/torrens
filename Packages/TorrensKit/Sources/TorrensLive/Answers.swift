import Foundation
import TorrensCore

// What the backend answers, decoded into the models of `TorrensCore`.
//
// Decoding is strict about an answer's shape (`as_of` and the list itself)
// and lenient about everything inside: an entry that cannot be used is left
// out, an optional value that cannot be read is `nil`, unknown keys are
// ignored.

/// The body of `GET /v1/predictions`.
struct PredictionsAnswer: Decodable, Sendable {
    var asOf: Date
    var trips: [Int: [LiveStopTime]]

    private enum Key: String, CodingKey {
        case asOf = "as_of"
        case trips
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        asOf = try container.requiredDate(.asOf)
        let byTrip = try container.nestedContainer(keyedBy: AnyKey.self, forKey: .trips)
        trips = [:]
        for key in byTrip.allKeys {
            guard let tripID = Int(key.stringValue), let stops = try? byTrip.decode(Usable<StopTime>.self, forKey: key) else { continue }
            trips[tripID] = stops.elements.map(\.model)
        }
    }

    private struct StopTime: Decodable {
        var model: LiveStopTime

        private enum Key: String, CodingKey {
            case seq, stop, arrival, departure
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Key.self)
            model = LiveStopTime(
                sequence: try container.decode(WholeNumber.self, forKey: .seq).value,
                stopID: try container.decode(WholeNumber.self, forKey: .stop).value,
                arrival: container.date(.arrival),
                departure: container.date(.departure))
        }
    }
}

/// The body of `GET /v1/vehicles`.
struct VehiclesAnswer: Decodable, Sendable {
    var asOf: Date
    var vehicles: [LiveVehicle]

    private enum Key: String, CodingKey {
        case asOf = "as_of"
        case vehicles
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        asOf = try container.requiredDate(.asOf)
        vehicles = try container.decode(Usable<Vehicle>.self, forKey: .vehicles).elements.map(\.model)
    }

    private struct Vehicle: Decodable {
        var model: LiveVehicle

        private enum Key: String, CodingKey {
            case trip, route, lat, lon, bearing, speed, seq, stop, status, at, label
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Key.self)
            let latitude = try container.decode(Double.self, forKey: .lat)
            let longitude = try container.decode(Double.self, forKey: .lon)
            guard (-90...90).contains(latitude), (-180...180).contains(longitude) else {
                throw DecodingError.dataCorruptedError(forKey: .lat, in: container, debugDescription: "Not a place on Earth.")
            }
            model = LiveVehicle(
                tripID: container.wholeNumber(.trip),
                routeID: container.optional(.route),
                coordinate: Coordinate(latitude: latitude, longitude: longitude),
                bearing: container.optional(.bearing),
                speed: container.optional(.speed),
                sequence: container.wholeNumber(.seq),
                stopID: container.wholeNumber(.stop),
                status: container.optional(.status, String.self).flatMap(LiveVehicle.Status.init(rawValue:)),
                at: container.date(.at),
                label: container.optional(.label))
        }
    }
}

/// The body of `GET /v1/alerts`.
struct AlertsAnswer: Decodable, Sendable {
    var asOf: Date
    var alerts: [LiveAlert]

    private enum Key: String, CodingKey {
        case asOf = "as_of"
        case alerts
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        asOf = try container.requiredDate(.asOf)
        alerts = try container.decode(Usable<Alert>.self, forKey: .alerts).elements.map(\.model)
    }

    private struct Alert: Decodable {
        var model: LiveAlert

        private enum Key: String, CodingKey {
            case id, header, description, url, cause, effect, periods, routes, stops, trips, network
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Key.self)
            model = LiveAlert(
                id: try container.decode(String.self, forKey: .id),
                header: container.optional(.header),
                description: container.optional(.description),
                url: container.optional(.url, String.self).flatMap(Self.webAddress),
                cause: container.optional(.cause),
                effect: container.optional(.effect),
                periods: container.list(Period.self, .periods).map(\.model),
                routeIDs: container.list(String.self, .routes),
                stopIDs: container.list(WholeNumber.self, .stops).map(\.value),
                tripIDs: container.list(WholeNumber.self, .trips).map(\.value),
                isNetworkWide: container.optional(.network) ?? false)
        }

        /// The address when it is one a browser can open, otherwise `nil`.
        private static func webAddress(_ text: String) -> URL? {
            guard let url = URL(string: text, encodingInvalidCharacters: false), let scheme = url.scheme?.lowercased(),
                scheme == "https" || scheme == "http", url.host()?.isEmpty == false
            else { return nil }
            return url
        }
    }

    private struct Period: Decodable {
        var model: LiveAlert.Period

        private enum Key: String, CodingKey {
            case start, end
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Key.self)
            model = LiveAlert.Period(start: container.date(.start), end: container.date(.end))
        }
    }
}

/// The body of a `409`: the timetable version the backend is on.
struct OutdatedAnswer: Decodable, Sendable {
    var feed: Int
}

// MARK: - Lenient decoding

/// The elements of a JSON array that decode. The others are left out.
private struct Usable<Element: Decodable>: Decodable {
    var elements: [Element] = []

    init(from decoder: any Decoder) throws {
        var container = try decoder.unkeyedContainer()
        while !container.isAtEnd {
            let index = container.currentIndex
            if let element = try? container.decode(Element.self) {
                elements.append(element)
            } else if (try? container.decodeNil()) != true {
                // A failed decode leaves the container where it was: step over.
                _ = try? container.decode(Anything.self)
            }
            guard container.currentIndex > index else { break }
        }
    }
}

/// Decodes from any JSON value but `null`, reading nothing.
private struct Anything: Decodable {
    init(from decoder: any Decoder) throws {}
}

/// A whole number, written as a JSON number or as digits in a string.
private struct WholeNumber: Decodable {
    var value: Int

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let number = try? container.decode(Int.self) {
            value = number
        } else if let number = Int(try container.decode(String.self)) {
            value = number
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a whole number.")
        }
    }
}

/// A key of an object whose keys are data, such as trip ids.
private struct AnyKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }

    init?(stringValue: String) {
        self.stringValue = stringValue
    }

    init?(intValue: Int) {
        return nil
    }
}

extension KeyedDecodingContainer {
    /// The value for `key`; `nil` when it is missing, `null` or of another type.
    fileprivate func optional<Value: Decodable>(_ key: Key, _ type: Value.Type = Value.self) -> Value? {
        try? decodeIfPresent(type, forKey: key)
    }

    fileprivate func wholeNumber(_ key: Key) -> Int? {
        optional(key, WholeNumber.self)?.value
    }

    /// Unix seconds as a date.
    fileprivate func date(_ key: Key) -> Date? {
        optional(key, Double.self).map(Date.init(timeIntervalSince1970:))
    }

    fileprivate func requiredDate(_ key: Key) throws -> Date {
        Date(timeIntervalSince1970: try decode(Double.self, forKey: key))
    }

    /// The usable elements of the array for `key`; empty when there is none.
    fileprivate func list<Element: Decodable>(_ type: Element.Type, _ key: Key) -> [Element] {
        optional(key, Usable<Element>.self)?.elements ?? []
    }
}
