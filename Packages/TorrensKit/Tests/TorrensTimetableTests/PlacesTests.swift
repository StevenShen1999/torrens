import Foundation
import Testing
import TorrensCore

@testable import TorrensTimetable

@Suite struct SearchTests {
    let timetable: SQLiteTimetable

    init() throws {
        timetable = try Mini.timetable()
    }

    private func search(_ text: String, limit: Int = 20) async throws -> [Int] {
        try await timetable.searchPlaces(matching: text, limit: limit).map(\.id)
    }

    @Test func findsByNameWhateverTheCase() async throws {
        #expect(try await timetable.searchPlaces(matching: "MIDWAY", limit: 1) == [Mini.midway])
        #expect(try await timetable.searchPlaces(matching: "city sta", limit: 20) == [Mini.city])
        #expect(try await timetable.searchPlaces(matching: "farville", limit: 20) == [Mini.farville])
    }

    @Test func sortsEqualMatchesByName() async throws {
        // "Hilltop Station" and "Zone A Hilltop Interchange".
        #expect(try await search("hilltop") == [501, 305])
        #expect(try await search("stop") == [301, 302, 303, 304])
    }

    @Test func matchAtTheStartOfAWordRanksFirst() async throws {
        // "Interchange" starts with it; "Main" and "King" only contain it.
        #expect(try await search("in") == [305, 401, 301, 302])
        // A word can start after punctuation: "(General Store)".
        #expect(try await search("gen") == [401])
    }

    @Test func nameThatStartsWithTheQueryRanksAboveALaterWord() async throws {
        // "Stop 1 King St" starts with it; "City Station" only has a word that does.
        #expect(try await search("st") == [301, 302, 303, 304, 100, 401, 501, 500])
    }

    @Test func findsByOwnStopCode() async throws {
        #expect(try await search("10301") == [301])
        #expect(try await search("80401") == [401])
        #expect(try await search("10100") == [100])
    }

    @Test func childStopCodeFindsItsStation() async throws {
        #expect(try await timetable.searchPlaces(matching: "10201", limit: 20) == [Mini.midway])
        #expect(try await search("10204") == [501])
        // Both platforms match, and the station is still listed once.
        #expect(try await search("102") == [501, 500])
    }

    @Test func stopCodeMatchesByPrefixOnly() async throws {
        #expect(try await search("103") == [301, 302, 303, 304, 305])
        #expect(try await search("10") == [100, 501, 500, 301, 302, 303, 304, 305])
        // "0301" is inside code 10301, not at its start.
        #expect(try await search("0301") == [])
    }

    @Test func leavesOutPlacesWithoutAnyService() async throws {
        // Stop 306, "Stop 9 Nowhere Rd - West side", code 10306.
        #expect(try await search("nowhere") == [])
        #expect(try await search("stop 9") == [])
        #expect(try await search("10306") == [])
        #expect(try await search("west side") == [])
        for text in ["s", "1", "side", "103", "o"] {
            #expect(try await !search(text).contains(306))
        }
    }

    @Test func neverReturnsChildStops() async throws {
        for text in ["station", "midway", "hilltop", "1", "102"] {
            let found = try await search(text)
            #expect(Set(found).isDisjoint(with: [201, 202, 203, 204]))
            #expect(Set(found).count == found.count)
        }
    }

    @Test func respectsTheLimit() async throws {
        #expect(try await search("stop", limit: 2) == [301, 302])
        #expect(try await search("stop", limit: 0) == [])
    }

    @Test func trimsTheTextAndIgnoresEmptyText() async throws {
        #expect(try await search("  midway sta \n") == [500])
        #expect(try await search("") == [])
        #expect(try await search("   ") == [])
    }

    @Test func treatsPatternCharactersAsPlainText() async throws {
        for text in ["%", "_", "c_ty", "*", "?", "[", "]", "c?ty", "[c]ity", "[^x]", "\\", "'", "\""] {
            #expect(try await search(text) == [], "searching for \(text)")
        }
        // Punctuation separates words and is otherwise ignored, in the name
        // and in the query.
        #expect(try await search("(general store)") == [401])
        #expect(try await search("farville - main") == [401])
        #expect(try await search("farville main") == [401])
        #expect(try await search("general*") == [401])
    }

    // MARK: Street types

    @Test func aStreetTypeMatchesWrittenOutOrShort() async throws {
        // "Stop 1 King St - North side" and "Stop 2 King St - North side".
        #expect(try await search("king st") == [301, 302])
        #expect(try await search("king street") == [301, 302])
        #expect(try await search("King Street - north") == [301, 302])
        // "Farville - Main St (General Store)".
        #expect(try await search("main street") == [401])
    }

    @Test func aStreetTypeBeingTypedKeepsItsMatches() async throws {
        for text in ["king s", "king st", "king str", "king stree", "king street"] {
            #expect(try await search(text) == [301, 302], "searching for \(text)")
        }
    }

    @Test func aStreetTypeWrittenOutMatchesThatWordOnly() async throws {
        // "st" is the start of "Stop" and "Station"; "street" is not.
        #expect(try await search("street") == [401, 301, 302, 303, 304])
        // 100 is in North Tce, which no name says.
        #expect(try await search("terrace") == [100])
        #expect(try await search("north tce") == [100])
    }

    @Test func wordsAreReadTheSameWay() {
        #expect(PlaceText.words(in: "Stop 42 Wright Rd - North side") == ["stop", "42", "wright", "rd", "north", "side"])
        #expect(PlaceText.words(in: "O'Connell St / Café (Zone B)") == ["oconnell", "st", "cafe", "zone", "b"])
        #expect(PlaceText.words(in: " - ") == [])
        #expect(String(decoding: PlaceText.searchable("240 Wright Road, Para Vista"), as: UTF8.self) == " 240 wright rd para vista ")
    }

    // MARK: Suburbs and addresses

    @Test func aSuburbFindsItsStopsAfterTheNamesThatSayIt() async throws {
        // "Midway Station" by name, then the two stops in Queen St, Midway.
        #expect(try await search("midway") == [500, 303, 304])
        // "Hilltop Station" and "Zone A Hilltop Interchange" say it themselves.
        #expect(try await search("hilltop") == [501, 305])
        // "City Station" by name, then the stops in King St, City.
        #expect(try await search("city") == [100, 301, 302])
    }

    @Test func wordsMayComeFromTheNameAndTheAddress() async throws {
        #expect(try await search("queen street midway") == [303, 304])
        #expect(try await search("midway queen") == [303, 304])
        #expect(try await search("stop 3 midway") == [303])
        #expect(try await search("king hilltop") == [])
    }

    @Test func aNumberAwayFromItsWordsIsAWholeNumber() async throws {
        // 304 is at 90 Queen St: "9" alone is not its number.
        #expect(try await search("queen 9") == [])
        #expect(try await search("queen 90") == [304])
    }

    @Test func veryLongTextMatchesNothing() async throws {
        #expect(try await search(String(repeating: "station ", count: 5000)) == [])
    }
}

@Suite struct NameOrderTests {
    private func sorted(_ names: [String]) -> [String] {
        names.sorted { NameOrder.compare($0, $1) < 0 }
    }

    @Test func comparesRunsOfDigitsAsNumbers() {
        #expect(sorted(["Stop 10 King St", "Stop 2 King St", "Stop 1 King St"]) == ["Stop 1 King St", "Stop 2 King St", "Stop 10 King St"])
        #expect(sorted(["100", "99C", "B10", "B2", "B1X", "B1"]) == ["99C", "100", "B1", "B1X", "B2", "B10"])
        #expect(NameOrder.compare("Stop 007", "Stop 7") == 0)
        #expect(NameOrder.compare("Stop 100", "Stop 99") > 0)
    }

    @Test func ignoresCase() {
        #expect(sorted(["zone B", "Zone A", "ZONE C"]) == ["Zone A", "zone B", "ZONE C"])
        #expect(NameOrder.compare("city station", "City Station") == 0)
    }

    @Test func putsAPrefixFirst() {
        #expect(NameOrder.compare("", "") == 0)
        #expect(NameOrder.compare("", "A") < 0)
        #expect(NameOrder.compare("Hilltop", "Hilltop Station") < 0)
        #expect(NameOrder.compare("Hilltop Station", "Hilltop") > 0)
    }

    @Test func isAntisymmetric() {
        let names = ["", "1", "01", "10", "2", "a", "A1", "a01b", "a1B", "Stop 1", "stop 10 x", "Stop 2", "Zone A"]
        for lhs in names {
            for rhs in names {
                #expect(NameOrder.compare(lhs, rhs) == -NameOrder.compare(rhs, lhs), "\(lhs) and \(rhs)")
            }
        }
    }
}

@Suite struct PlacesTests {
    let timetable: SQLiteTimetable

    init() throws {
        timetable = try Mini.timetable()
    }

    @Test func placeForAStationALoneStopAChildAndAnUnknownID() async throws {
        #expect(try await timetable.place(id: 500) == Mini.midway)
        #expect(try await timetable.place(id: 100) == Mini.city)
        #expect(try await timetable.place(id: 401) == Mini.farville)
        #expect(try await timetable.place(id: 201) == nil)
        #expect(try await timetable.place(id: 9999) == nil)
    }

    @Test func placeWithoutServiceStillExists() async throws {
        let place = try await timetable.place(id: 306)
        #expect(place?.name == "Stop 9 Nowhere Rd - West side")
        #expect(place?.modes == [])
    }

    @Test func destinationsFromCityStation() async throws {
        #expect(try await timetable.destinations(from: Mini.city) == [Mini.farville, Mini.hilltop, Mini.midway])
    }

    @Test func destinationsFromABusStop() async throws {
        #expect(try await timetable.destinations(from: Mini.stop(301)).map(\.id) == [302, 303, 304, 305])
        // B1X cannot be boarded at stop 304, but B1 can.
        #expect(try await timetable.destinations(from: Mini.stop(304)).map(\.id) == [305])
        #expect(try await timetable.destinations(from: Mini.stop(305)) == [])
    }

    @Test func destinationsFromAStationUseBothPlatforms() async throws {
        #expect(try await timetable.destinations(from: Mini.midway) == [Mini.city, Mini.hilltop])
        #expect(try await timetable.destinations(from: Mini.hilltop) == [Mini.city, Mini.midway])
    }

    @Test func destinationsFromAnUnknownPlace() async throws {
        #expect(try await timetable.destinations(from: Mini.stop(9999)) == [])
    }

    @Test func routesBetweenPlaces() async throws {
        #expect(try await timetable.routes(from: Mini.stop(301), to: Mini.stop(305)) == [Mini.b1, Mini.b1x])
        #expect(try await timetable.routes(from: Mini.city, to: Mini.hilltop) == [Mini.hill])
        #expect(try await timetable.routes(from: Mini.hilltop, to: Mini.city) == [Mini.hill])
        #expect(try await timetable.routes(from: Mini.midway, to: Mini.hilltop) == [Mini.hill])
        #expect(try await timetable.routes(from: Mini.city, to: Mini.farville) == [Mini.c9])
    }

    @Test func routesRespectBoardingRules() async throws {
        #expect(try await timetable.routes(from: Mini.stop(304), to: Mini.stop(305)) == [Mini.b1])
        #expect(try await timetable.routes(from: Mini.stop(301), to: Mini.stop(304)) == [Mini.b1, Mini.b1x])
    }

    @Test func routesAgainstTheDirectionOfTravel() async throws {
        #expect(try await timetable.routes(from: Mini.stop(305), to: Mini.stop(301)) == [])
        #expect(try await timetable.routes(from: Mini.farville, to: Mini.city) == [])
        #expect(try await timetable.routes(from: Mini.stop(9999), to: Mini.city) == [])
    }
}

@Suite struct CallsTests {
    let timetable: SQLiteTimetable

    init() throws {
        timetable = try Mini.timetable()
    }

    @Test func trainCallsWithDwellAndBoardingRules() async throws {
        let calls = try await timetable.calls(tripID: 1001, serviceDate: day(20270104))

        #expect(calls.map(\.sequence) == [0, 1, 2])
        #expect(calls.map(\.stop.id) == [100, 201, 203])
        #expect(calls.map(\.arrival) == [adelaide(20270104, 7, 0), adelaide(20270104, 7, 10), adelaide(20270104, 7, 20)])
        #expect(calls.map(\.departure) == [adelaide(20270104, 7, 0), adelaide(20270104, 7, 11), adelaide(20270104, 7, 20)])
        // The first stop is pick-up only and the last is set-down only.
        #expect(calls.map(\.canBoard) == [true, true, false])
        #expect(calls.map(\.canAlight) == [false, true, true])
        #expect(calls[1].stop == StopRef(id: 201, name: "Midway Station", detail: "1 Up St, Midway", code: 10201))
    }

    @Test func expressBusOnlySetsDownAtStop304() async throws {
        let calls = try await timetable.calls(tripID: 4001, serviceDate: day(20270104))

        #expect(calls.map(\.stop.id) == [301, 304, 305])
        #expect(calls.map(\.departure) == [adelaide(20270104, 7, 20), adelaide(20270104, 7, 27), adelaide(20270104, 7, 30)])
        #expect(calls.map(\.canBoard) == [true, false, true])
        #expect(calls.map(\.canAlight) == [true, true, true])
    }

    @Test func callsFollowTheServiceDate() async throws {
        // Friday's 24:10 train runs on Saturday morning.
        let calls = try await timetable.calls(tripID: 1201, serviceDate: day(20270108))
        #expect(calls.map(\.departure) == [adelaide(20270109, 0, 10), adelaide(20270109, 0, 21), adelaide(20270109, 0, 30)])

        let nextWeek = try await timetable.calls(tripID: 1001, serviceDate: day(20270111))
        #expect(nextWeek.first?.departure == adelaide(20270111, 7, 0))
    }

    @Test func coachCallsHaveNoAddressAtFarville() async throws {
        let calls = try await timetable.calls(tripID: 5001, serviceDate: day(20270108))
        #expect(
            calls.map(\.stop) == [
                StopRef(id: 100, name: "City Station", detail: "1 North Tce, City", code: 10100),
                StopRef(id: 401, name: "Farville - Main St (General Store)", detail: nil, code: 80401),
            ])
        #expect(calls.last?.arrival == adelaide(20270108, 18, 30))
    }

    @Test func unknownTripHasNoCalls() async throws {
        #expect(try await timetable.calls(tripID: 424242, serviceDate: day(20270104)) == [])
    }
}
