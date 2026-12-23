import Foundation
import TorrensCore

@testable import TorrensUI

/// Journeys for the board and journey-screen tests, on the preview places.
enum JourneyFixtures {
    static func stop(_ place: Place) -> StopRef {
        StopRef(id: place.id, name: place.name, detail: place.detail, code: place.code)
    }

    /// One train from City Station to Hilltop Station.
    static func direct(at time: Date) -> Journey {
        Journey(direct: departure(at: time))
    }

    /// King St to City Station as the preview timetable plans it: the bus to
    /// the Hilltop Interchange, a 150 m walk to Hilltop Station, then the
    /// train. With the bus at 10:15: walk 10:35 to 10:37:30, train 10:45 to
    /// 11:05.
    static func busWalkTrain(busAt time: Date) -> Journey {
        let bus = departure(at: time, route: PreviewTimetable.busRoute, from: PreviewTimetable.kingStreet, to: PreviewTimetable.interchange)
        let walk = Walk(
            from: stop(PreviewTimetable.interchange), to: stop(PreviewTimetable.hilltop), metres: 150, start: bus.arrival,
            end: bus.arrival.addingTimeInterval(150))
        let train = departure(at: time.addingTimeInterval(30 * 60), from: PreviewTimetable.hilltop, to: PreviewTimetable.city)
        return Journey(legs: [.ride(bus), .walk(walk), .ride(train)])
    }

    /// Two trains with a change at Midway Station: City to Midway, then
    /// `wait` seconds later Midway to Hilltop. Each ride takes 10 minutes.
    static func trainChangeTrain(at time: Date, wait: TimeInterval = 5 * 60) -> Journey {
        let first = departure(at: time, from: PreviewTimetable.city, to: PreviewTimetable.midway, rideMinutes: 10)
        let express = RouteInfo(id: "HILLX", shortName: "HX", longName: "Hilltop express", mode: .train)
        let second = departure(
            at: first.arrival.addingTimeInterval(wait), route: express, from: PreviewTimetable.midway, to: PreviewTimetable.hilltop, rideMinutes: 10)
        return Journey(legs: [.ride(first), .ride(second)])
    }

    /// The Hilltop Interchange to City Station: a 150 m walk to Hilltop
    /// Station that ends as the train leaves at `time`.
    static func walkThenTrain(trainAt time: Date) -> Journey {
        let walk = Walk(
            from: stop(PreviewTimetable.interchange), to: stop(PreviewTimetable.hilltop), metres: 150, start: time.addingTimeInterval(-150), end: time)
        return Journey(legs: [.walk(walk), .ride(departure(at: time, from: PreviewTimetable.hilltop, to: PreviewTimetable.city))])
    }
}
