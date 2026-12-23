import Foundation
import Testing
import TorrensCore

private func time(_ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
    AdelaideCalendar.date(on: ServiceDate(yyyymmdd: 20270105), secondsIntoServiceDay: hour * 3600 + minute * 60 + second)
}

/// Live times for the two ends of a ride, where a trip calls at a stop twice
/// and where the vehicle has passed the boarding stop.
@Suite struct LiveRideMatchTests {
    // Trip 7 calls: 10 (10:00), 30 (10:10), 20 (10:25), 30 again (10:40).
    // The timetable gives the earliest alighting: board 10 @10:00, alight 30 @10:10 (alightSequence 1).
    @Test func alightingAtTheFirstOfTwoCallsGetsThatCallsTime() {
        let ride = Departure(
            tripID: 7, serviceDate: ServiceDate(yyyymmdd: 20270105), route: PreviewTimetable.trainRoute, headsign: "Loop",
            departure: time(10, 0), arrival: time(10, 10), boardStop: StopRef(id: 10, name: "A"), alightStop: StopRef(id: 30, name: "X"),
            boardSequence: 0, alightSequence: 1)
        // Vehicle exactly on time, not yet started: the feed lists every stop.
        let live = LivePredictions(
            asOf: time(9, 59),
            trips: [
                7: [
                    LiveStopTime(sequence: 1, stopID: 10, departure: time(10, 0)),
                    LiveStopTime(sequence: 2, stopID: 30, arrival: time(10, 10)),
                    LiveStopTime(sequence: 3, stopID: 20, arrival: time(10, 25)),
                    LiveStopTime(sequence: 4, stopID: 30, arrival: time(10, 40)),
                ]
            ])
        let times = live.times(for: ride)
        #expect(times.arrival == time(10, 10))
    }

    // Trip 8 calls: 10 (10:00), 20 (10:10), 10 again (10:20), 30 (10:30).
    // Earliest boarding at 10 is the first call, 10:00.
    @Test func boardingAtTheFirstOfTwoCallsGetsThatCallsTime() {
        let ride = Departure(
            tripID: 8, serviceDate: ServiceDate(yyyymmdd: 20270105), route: PreviewTimetable.trainRoute, headsign: "Loop",
            departure: time(10, 0), arrival: time(10, 30), boardStop: StopRef(id: 10, name: "A"), alightStop: StopRef(id: 30, name: "X"),
            boardSequence: 0, alightSequence: 3)
        let live = LivePredictions(
            asOf: time(9, 59),
            trips: [
                8: [
                    LiveStopTime(sequence: 1, stopID: 10, departure: time(10, 0)),
                    LiveStopTime(sequence: 2, stopID: 20, arrival: time(10, 10)),
                    LiveStopTime(sequence: 3, stopID: 10, departure: time(10, 20)),
                    LiveStopTime(sequence: 4, stopID: 30, arrival: time(10, 30)),
                ]
            ])
        let times = live.times(for: ride)
        #expect(times.departure == time(10, 0))
    }

    // Trip 9 calls 10 (10:15), 20 (10:25), 30 (10:35). Three minutes early,
    // it left 10 at 10:12 and the feed lists what is still to come.
    @Test func aRideWhoseVehiclePassedTheBoardingStopHasLeft() {
        let ride = Departure(
            tripID: 9, serviceDate: ServiceDate(yyyymmdd: 20270105), route: PreviewTimetable.trainRoute, headsign: "Line",
            departure: time(10, 15), arrival: time(10, 35), boardStop: StopRef(id: 10, name: "A"), alightStop: StopRef(id: 30, name: "X"),
            boardSequence: 0, alightSequence: 2)
        let whole = [
            LiveStopTime(sequence: 1, stopID: 10, arrival: time(10, 12)),
            LiveStopTime(sequence: 2, stopID: 20, arrival: time(10, 22)),
            LiveStopTime(sequence: 3, stopID: 30, arrival: time(10, 32)),
        ]
        let before = LivePredictions(asOf: time(10, 10), trips: [9: whole])
        #expect(!before.hasLeft(ride))
        #expect(before.times(for: ride).departure == time(10, 12))

        let after = LivePredictions(asOf: time(10, 13), trips: [9: Array(whole.dropFirst())])
        #expect(after.hasLeft(ride))
        #expect(after.times(for: ride).departure == nil)
        #expect(after.times(for: ride).arrival == time(10, 32))

        // Nothing about the trip, or nothing about either stop: not known.
        #expect(!LivePredictions(asOf: time(10, 13), trips: [:]).hasLeft(ride))
        #expect(!LivePredictions(asOf: time(10, 13), trips: [9: [whole[1]]]).hasLeft(ride))
        // Another day's run of the same trip id says nothing either.
        let otherDay = whole.dropFirst().map { LiveStopTime(sequence: $0.sequence, stopID: $0.stopID, arrival: $0.arrival?.addingTimeInterval(86_400)) }
        #expect(!LivePredictions(asOf: time(10, 13), trips: [9: otherDay]).hasLeft(ride))
    }

    // On a loop where the ride boards at the second call of a stop, an entry
    // for that stop after the alighting one is not the boarding.
    @Test func aLoopsLaterCallIsNotMistakenForTheBoardingStop() {
        // Trip 10 calls 10 (10:00), 30 (10:10), 10 again (10:20): the ride is 10 to 30.
        let ride = Departure(
            tripID: 10, serviceDate: ServiceDate(yyyymmdd: 20270105), route: PreviewTimetable.trainRoute, headsign: "Loop",
            departure: time(10, 0), arrival: time(10, 10), boardStop: StopRef(id: 10, name: "A"), alightStop: StopRef(id: 30, name: "X"),
            boardSequence: 0, alightSequence: 1)
        let live = LivePredictions(
            asOf: time(10, 2),
            trips: [
                10: [
                    LiveStopTime(sequence: 2, stopID: 30, arrival: time(10, 10)),
                    LiveStopTime(sequence: 3, stopID: 10, arrival: time(10, 20)),
                ]
            ])
        #expect(live.hasLeft(ride))
        #expect(live.times(for: ride).departure == nil)
        #expect(live.times(for: ride).arrival == time(10, 10))
    }
}
