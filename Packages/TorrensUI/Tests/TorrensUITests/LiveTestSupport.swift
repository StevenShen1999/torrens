import Foundation
import TorrensCore

@testable import TorrensUI

/// Live data a test changes while a model is using it, with a record of what
/// was asked. `FakeLive` is a value: a model keeps the copy it was given.
actor ChangingLive: LiveQuerying {
    private var predictionsByTrip: [Int: [LiveStopTime]]
    private var alertList: [LiveAlert]
    private var failure: LiveError?
    private var isHolding = false
    private var held: [CheckedContinuation<Void, Never>] = []

    private(set) var predictionRequests: [[Int]] = []
    private(set) var feedVersions: [Int] = []
    private(set) var alertRequests: [AlertScope] = []

    init(predictionsByTrip: [Int: [LiveStopTime]] = [:], alertList: [LiveAlert] = [], failure: LiveError? = nil) {
        self.predictionsByTrip = predictionsByTrip
        self.alertList = alertList
        self.failure = failure
    }

    func set(predictionsByTrip: [Int: [LiveStopTime]]) { self.predictionsByTrip = predictionsByTrip }
    func set(alertList: [LiveAlert]) { self.alertList = alertList }
    func set(failure: LiveError?) { self.failure = failure }

    /// From now on a request for predictions does not answer until `release()`.
    func hold() { isHolding = true }

    /// Lets every held request answer, and later ones answer at once.
    func release() {
        isHolding = false
        for waiter in held { waiter.resume() }
        held = []
    }

    func predictions(feedVersion: Int, tripIDs: [Int]) async throws -> LivePredictions {
        predictionRequests.append(tripIDs)
        feedVersions.append(feedVersion)
        // What the backend knew when it was asked, however long the answer takes.
        let failure = failure
        let trips = predictionsByTrip.filter { tripIDs.contains($0.key) }
        if isHolding {
            await withCheckedContinuation { held.append($0) }
        }
        if let failure { throw failure }
        return LivePredictions(asOf: .distantPast, trips: trips)
    }

    func vehicles(feedVersion: Int, tripIDs: [Int], routeIDs: [String]) async throws -> LiveVehicles {
        LiveVehicles(asOf: .distantPast, vehicles: [])
    }

    func alerts(routeIDs: [String], stopIDs: [Int], tripIDs: [Int]) async throws -> LiveAlerts {
        alertRequests.append(AlertScope(routeIDs: routeIDs, stopIDs: stopIDs, tripIDs: tripIDs))
        if let failure { throw failure }
        return LiveAlerts(asOf: .distantPast, alerts: alertList)
    }
}

enum LiveFixtures {
    /// A train from City Station to Hilltop Station with a trip id of the
    /// test's choosing, so two days' runs can share one.
    static func ride(_ tripID: Int, leaves: Date, minutes: Int = 20) -> Departure {
        var ride = departure(at: leaves, rideMinutes: minutes)
        ride.tripID = tripID
        return ride
    }

    /// What the feed says for a ride running `seconds` late (negative:
    /// early): a time at the stop it boards at and at the stop it reaches.
    static func stopTimes(for ride: Departure, late seconds: TimeInterval) -> [LiveStopTime] {
        [
            LiveStopTime(sequence: 1, stopID: ride.boardStop.id, arrival: ride.departure.addingTimeInterval(seconds)),
            LiveStopTime(sequence: 9, stopID: ride.alightStop.id, arrival: ride.arrival.addingTimeInterval(seconds)),
        ]
    }

    /// The feed for a ride under way: only the stop it has still to reach.
    static func arrivalOnly(for ride: Departure, late seconds: TimeInterval) -> [LiveStopTime] {
        [LiveStopTime(sequence: 9, stopID: ride.alightStop.id, arrival: ride.arrival.addingTimeInterval(seconds))]
    }

    /// Live times for every ride given, by trip id.
    static func predictions(_ rides: [Departure], late seconds: TimeInterval) -> [Int: [LiveStopTime]] {
        Dictionary(rides.map { ($0.tripID, stopTimes(for: $0, late: seconds)) }) { first, _ in first }
    }

    /// The live times a ride running `seconds` late gets, as the model
    /// exposes them.
    static func times(for ride: Departure, late seconds: TimeInterval) -> LiveRideTimes {
        LiveRideTimes(
            departure: LiveTime(time: ride.departure.addingTimeInterval(seconds), scheduled: ride.departure),
            arrival: LiveTime(time: ride.arrival.addingTimeInterval(seconds), scheduled: ride.arrival))
    }

    /// An alert for some routes that applies in the given period; always,
    /// without one.
    static func alert(_ id: String, routes: [String] = ["HILL"], from start: Date? = nil, until end: Date? = nil) -> LiveAlert {
        let periods = start == nil && end == nil ? [] : [LiveAlert.Period(start: start, end: end)]
        return LiveAlert(id: id, header: "Alert \(id)", periods: periods, routeIDs: routes)
    }
}
