import Foundation
import Testing
import TorrensCore

@testable import TorrensUI

@MainActor
@Suite struct ServiceDetailModelTests {
    private func call(_ sequence: Int, stop: Int, at time: Date, dwell: TimeInterval = 0) -> StopCall {
        StopCall(sequence: sequence, stop: StopRef(id: stop, name: "Stop \(stop)"), arrival: time, departure: time.addingTimeInterval(dwell))
    }

    @Test func loadsTheStopsAndMarksTheRide() async {
        // PreviewTimetable's services call at every place in order:
        // City, Midway, Hilltop, King St, Interchange.
        let start = adelaide(2027, 1, 5, 10, 15)
        let ride = departure(at: start, from: PreviewTimetable.midway, to: PreviewTimetable.hilltop)
        let model = ServiceDetailModel(departure: ride, timetable: PreviewTimetable())
        #expect(model.phase == .loading)

        await model.load()

        #expect(model.phase == .loaded)
        #expect(model.rows.map(\.call.sequence) == [0, 1, 2, 3, 4])
        #expect(model.rows.map(\.call.stop.id) == [100, 500, 501, 301, 305])
        #expect(model.rows.map(\.role) == [.before, .board, .alight, .after, .after])
        // 20 minutes over four hops.
        #expect(model.rows.map(\.time) == (0..<5).map { start.addingTimeInterval(Double($0) * 300) })
    }

    @Test func wholeLineWhenRidingEndToEnd() async {
        let ride = departure(at: adelaide(2027, 1, 5, 10, 15), from: PreviewTimetable.city, to: PreviewTimetable.interchange)
        let model = ServiceDetailModel(departure: ride, timetable: PreviewTimetable())

        await model.load()

        #expect(model.rows.map(\.role) == [.board, .onboard, .onboard, .onboard, .alight])
    }

    @Test func errorState() async {
        let ride = departure(at: adelaide(2027, 1, 5, 10, 15))
        let model = ServiceDetailModel(departure: ride, timetable: PreviewTimetable(failure: .corruptBundle("bad page")))

        await model.load()

        #expect(model.phase == .failed(message: "The timetable file is damaged. Download it again."))
        #expect(model.rows.isEmpty)
    }

    @Test func anUnknownTripHasNoStops() async {
        let ride = departure(at: adelaide(2027, 1, 5, 10, 15))
        let model = ServiceDetailModel(departure: ride, timetable: FakeTimetable(callList: []))

        await model.load()

        #expect(model.phase == .loaded)
        #expect(model.rows.isEmpty)
    }

    @Test func showsArrivalWhereYouGetOffAndDepartureElsewhere() {
        let start = adelaide(2027, 1, 5, 10, 0)
        let calls = [
            call(0, stop: 1, at: start, dwell: 60),
            call(1, stop: 2, at: start.addingTimeInterval(600), dwell: 120),
            call(2, stop: 3, at: start.addingTimeInterval(1200), dwell: 120),
            call(3, stop: 4, at: start.addingTimeInterval(1800), dwell: 60),
        ]
        var ride = departure(at: calls[1].departure)
        ride.boardStop = calls[1].stop
        ride.alightStop = calls[2].stop
        ride.arrival = calls[2].arrival

        let rows = ServiceDetailModel.rows(for: calls, departure: ride)

        #expect(rows.map(\.role) == [.before, .board, .alight, .after])
        #expect(rows.map(\.time) == [calls[0].departure, calls[1].departure, calls[2].arrival, calls[3].arrival])
    }

    @Test func aLoopThatCallsTwiceUsesTheCallMatchingTheDeparture() {
        // The service leaves stop 1, loops back through it, then ends at stop 3.
        let start = adelaide(2027, 1, 5, 10, 0)
        let calls = [
            call(0, stop: 1, at: start),
            call(1, stop: 2, at: start.addingTimeInterval(300)),
            call(2, stop: 1, at: start.addingTimeInterval(600)),
            call(3, stop: 2, at: start.addingTimeInterval(900)),
            call(4, stop: 3, at: start.addingTimeInterval(1200)),
        ]
        var ride = departure(at: calls[2].departure)
        ride.boardStop = calls[2].stop
        ride.alightStop = calls[3].stop
        ride.arrival = calls[3].arrival

        let rows = ServiceDetailModel.rows(for: calls, departure: ride)

        #expect(rows.map(\.role) == [.before, .before, .board, .alight, .after])
    }

    @Test func nothingIsDimmedWhenTheStopsCannotBeMatched() {
        let start = adelaide(2027, 1, 5, 10, 0)
        let calls = [call(0, stop: 1, at: start), call(1, stop: 2, at: start.addingTimeInterval(300))]
        let ride = departure(at: start)  // boards at stop 100, which is not on this list

        #expect(ServiceDetailModel.rows(for: calls, departure: ride).map(\.role) == [.onboard, .onboard])
    }
}
