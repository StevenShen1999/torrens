import Foundation
import Testing
import TorrensCore
import UIKit

@testable import TorrensUI

/// What the map draws from the timetable: lines, stops and the region.
@MainActor
@Suite struct MapModelTests {
    // 10:02 on Tuesday 5 January 2027. PreviewTimetable runs every 15 minutes.
    private let clock = TestClock(adelaide(2027, 1, 5, 10, 2))

    private func model(_ journey: Journey, _ timetable: any TimetableQuerying = PreviewTimetable()) -> JourneyMapModel {
        JourneyMapModel(journey: journey, timetable: timetable, live: nil, now: clock.read, location: FakeLocationAuthority())
    }

    @Test func aDirectRideIsOneLineBetweenItsTwoStops() async throws {
        let journey = try await previewJourney(from: PreviewTimetable.city, to: PreviewTimetable.hilltop, after: clock.now)
        let model = model(journey)
        #expect(!model.isLoaded)
        #expect(model.lines.isEmpty)

        await model.load()

        #expect(model.isLoaded)
        #expect(
            model.lines == [
                MapLine(id: 0, kind: .ride(PreviewTimetable.trainRoute), points: [position(PreviewTimetable.city), position(PreviewTimetable.hilltop)])
            ])
        #expect(
            model.stops == [
                MapStop(
                    id: PreviewTimetable.city.id, name: "City Station", coordinate: position(PreviewTimetable.city), role: .start, summary: "Board train HILL"),
                MapStop(
                    id: PreviewTimetable.hilltop.id, name: "Hilltop Station", coordinate: position(PreviewTimetable.hilltop), role: .end,
                    summary: "Get off train HILL"),
            ])
        #expect(model.stops[0].spokenLabel == "City Station. Board train HILL")
        #expect(model.notes.isEmpty)
    }

    @Test func aRideAWalkAndARideAreThreeLinesAndFourStops() async throws {
        // King St to City Station: the bus to the interchange, 150 m on foot
        // to Hilltop Station, then the train.
        let journey = try await previewJourney(from: PreviewTimetable.kingStreet, to: PreviewTimetable.city, after: clock.now)
        #expect(journey.legs.count == 3)
        let model = model(journey)

        await model.load()

        // Each ride's line is asked for with its own stop sequences: the
        // preview answers with the positions of exactly those two stops.
        #expect(
            model.lines == [
                MapLine(
                    id: 0, kind: .ride(PreviewTimetable.busRoute), points: [position(PreviewTimetable.kingStreet), position(PreviewTimetable.interchange)]),
                MapLine(id: 1, kind: .walk, points: [position(PreviewTimetable.interchange), position(PreviewTimetable.hilltop)]),
                MapLine(id: 2, kind: .ride(PreviewTimetable.trainRoute), points: [position(PreviewTimetable.hilltop), position(PreviewTimetable.city)]),
            ])
        #expect(model.stops.map(\.id) == [301, 305, 501, 100])
        #expect(model.stops.map(\.role) == [.start, .change, .change, .end])
        #expect(model.stops.map(\.summary) == ["Board bus B1", "Get off bus B1, walk from here", "Walk to here, board train HILL", "Get off train HILL"])
        #expect(model.stops.map(\.coordinate) == [301, 305, 501, 100].map { PreviewTimetable.positions[$0]! })
    }

    @Test func aJourneyThatStartsWithAWalk() async throws {
        let journey = try await previewJourney(from: PreviewTimetable.interchange, to: PreviewTimetable.city, after: clock.now)
        guard case .walk = journey.legs[0] else {
            Issue.record("Expected the journey to start with a walk")
            return
        }
        let model = model(journey)

        await model.load()

        #expect(model.lines.map(\.kind) == [.walk, .ride(PreviewTimetable.trainRoute)])
        #expect(model.lines[0].points == [position(PreviewTimetable.interchange), position(PreviewTimetable.hilltop)])
        #expect(model.stops.map(\.id) == [305, 501, 100])
        #expect(model.stops.map(\.role) == [.start, .change, .end])
        #expect(model.stops[0].summary == "Walk from here")
        #expect(model.stops[1].summary == "Walk to here, board train HILL")
    }

    @Test func twoRidesThatMeetAtOneStopShareItsMarker() async {
        let first = departure(at: adelaide(2027, 1, 5, 10, 15), from: PreviewTimetable.hilltop, to: PreviewTimetable.midway)
        let second = departure(at: adelaide(2027, 1, 5, 10, 45), from: PreviewTimetable.midway, to: PreviewTimetable.city)
        let model = model(Journey(legs: [.ride(first), .ride(second)]))

        await model.load()

        #expect(model.stops.map(\.id) == [501, 500, 100])
        #expect(model.stops[1].summary == "Get off train HILL, board train HILL")
        #expect(model.stops[1].role == .change)
    }

    @Test func anEmptyPathDrawsNothingForTheRideAndKeepsTheRest() async throws {
        let journey = try await previewJourney(from: PreviewTimetable.kingStreet, to: PreviewTimetable.city, after: clock.now)
        let model = model(journey, FakeTimetable(pathPoints: []))

        await model.load()

        #expect(model.isLoaded)
        #expect(model.lines == [MapLine(id: 1, kind: .walk, points: [position(PreviewTimetable.interchange), position(PreviewTimetable.hilltop)])])
        #expect(model.stops.map(\.id) == [301, 305, 501, 100])
        #expect(model.region != nil)
        #expect(model.notes.isEmpty)
    }

    @Test func aPathOfOnePointIsNotALine() async throws {
        let journey = try await previewJourney(from: PreviewTimetable.city, to: PreviewTimetable.hilltop, after: clock.now)
        let model = model(journey, FakeTimetable(pathPoints: [position(PreviewTimetable.city)]))

        await model.load()

        #expect(model.lines.isEmpty)
        #expect(model.stops.count == 2)
    }

    @Test func aLinePlacesAStopTheTimetableHasNoPositionFor() async {
        let unknown = Place(id: 9001, name: "New Stop")
        let alsoUnknown = Place(id: 9002, name: "Newer Stop")
        let line = [
            Coordinate(latitude: -34.90, longitude: 138.60), Coordinate(latitude: -34.91, longitude: 138.61), Coordinate(latitude: -34.92, longitude: 138.62),
        ]
        let ride = departure(at: adelaide(2027, 1, 5, 10, 15), from: unknown, to: alsoUnknown)
        let model = model(Journey(direct: ride), FakeTimetable(pathPoints: line))

        await model.load()

        #expect(model.lines.map(\.points) == [line])
        #expect(model.stops.map(\.coordinate) == [line[0], line[2]])
    }

    @Test func aTimetableThatFailsLeavesAnEmptyMapWithANote() async throws {
        let journey = try await previewJourney(from: PreviewTimetable.kingStreet, to: PreviewTimetable.city, after: clock.now)
        let model = model(journey, PreviewTimetable(failure: .corruptBundle("broken")))

        await model.load()

        #expect(model.isLoaded)
        #expect(model.lines.isEmpty)
        #expect(model.stops.isEmpty)
        #expect(model.region == nil)
        #expect(model.notes == [.routeUnavailable])
    }

    @Test func theRegionHoldsTheWholeJourneyWithRoomAround() async throws {
        let journey = try await previewJourney(from: PreviewTimetable.kingStreet, to: PreviewTimetable.city, after: clock.now)
        let model = model(journey)

        await model.load()

        // South to Hilltop Interchange (-35.0010, 138.6412), north and west
        // to City Station (-34.9211, 138.5958).
        let region = try #require(model.region)
        #expect(abs(region.center.latitude - (-34.96105)) < 1e-9)
        #expect(abs(region.center.longitude - 138.6185) < 1e-9)
        #expect(abs(region.latitudeSpan - 0.0799 * MapRegion.padding) < 1e-9)
        #expect(abs(region.longitudeSpan - 0.0454 * MapRegion.padding) < 1e-9)
        for stop in model.stops {
            #expect(abs(stop.coordinate.latitude - region.center.latitude) < region.latitudeSpan / 2)
            #expect(abs(stop.coordinate.longitude - region.center.longitude) < region.longitudeSpan / 2)
        }
    }

    @Test func theRegionOfOnePointOrNoneIsNeverTiny() {
        #expect(MapRegion.fitting([]) == nil)
        let point = Coordinate(latitude: -34.9, longitude: 138.6)
        #expect(MapRegion.fitting([point]) == MapRegion(center: point, latitudeSpan: MapRegion.minimumSpan, longitudeSpan: MapRegion.minimumSpan))
        // A line that runs due north still gets some width.
        let north = MapRegion.fitting([point, Coordinate(latitude: -34.8, longitude: 138.6)])
        #expect(north?.longitudeSpan == MapRegion.minimumSpan)
        #expect(abs((north?.latitudeSpan ?? 0) - 0.1 * MapRegion.padding) < 1e-9)
    }

    @Test func loadingTwiceReadsTheTimetableOnce() async throws {
        let journey = try await previewJourney(from: PreviewTimetable.city, to: PreviewTimetable.hilltop, after: clock.now)
        let model = model(journey)
        await model.load()
        let lines = model.lines

        await model.load()

        #expect(model.lines == lines)
        #expect(model.stops.count == 2)
    }
}

@Suite struct MapStyleTests {
    @Test func compassPoints() {
        #expect(MapText.compassPoint(bearing: 0) == "north")
        #expect(MapText.compassPoint(bearing: 22) == "north")
        #expect(MapText.compassPoint(bearing: 23) == "north-east")
        #expect(MapText.compassPoint(bearing: 90) == "east")
        #expect(MapText.compassPoint(bearing: 160) == "south")
        #expect(MapText.compassPoint(bearing: 225) == "south-west")
        #expect(MapText.compassPoint(bearing: 350) == "north")
        #expect(MapText.compassPoint(bearing: 360) == "north")
        #expect(MapText.compassPoint(bearing: -90) == "west")
        #expect(MapText.compassPoint(bearing: 810) == "east")
    }

    @Test func aVehicleSaysWhatItIsAndWhereItIsHeading() {
        let position = Coordinate(latitude: -34.9, longitude: 138.6)
        let bus = MapVehicle(id: "1", coordinate: position, bearing: 135, route: PreviewTimetable.busRoute, headsign: "Hilltop Interchange")
        #expect(bus.spokenLabel == "Bus B1 to Hilltop Interchange")
        #expect(bus.spokenDirection == "Heading south-east")
        let train = MapVehicle(id: "2", coordinate: position, bearing: nil, route: PreviewTimetable.trainRoute, headsign: "City Station")
        #expect(train.spokenDirection == nil)
    }

    @Test func aRouteColourThatShowsOnTheTilesGetsAnEdgeThatBlendsIn() {
        // Mid green shows on light and dark tiles.
        #expect(RouteColors.mapLine(colorHex: "509E2F", onDarkMap: false) == MapLinePalette(line: RGB(hex: "509E2F")!, casing: .white))
        let night = RouteColors.mapLine(colorHex: "509E2F", onDarkMap: true)
        #expect(night.line == RGB(hex: "509E2F"))
        #expect(night.casing.luminance < 0.05)
    }

    @Test func aRouteColourLostOnTheTilesGetsAnEdgeOfTheOppositeTone() {
        // Dark blue: fine by day, lost at night without a light edge.
        #expect(RouteColors.mapLine(colorHex: "243E8C", onDarkMap: false).casing == .white)
        let night = RouteColors.mapLine(colorHex: "243E8C", onDarkMap: true)
        #expect(night == MapLinePalette(line: RGB(hex: "243E8C")!, casing: .white))
        // Yellow: the other way round.
        let day = RouteColors.mapLine(colorHex: "FFD700", onDarkMap: false)
        #expect(day.line == RGB(hex: "FFD700"))
        #expect(day.casing.contrast(with: RouteColors.lightMapTile) >= RouteColors.minimumContrast)
        #expect(RouteColors.mapLine(colorHex: "FFD700", onDarkMap: true).casing.luminance < 0.05)
    }

    @Test(arguments: ["509E2F", "243E8C", "FFD700", "FFFFFF", "000000", "E30613", nil], [false, true])
    func everyLineReadsOnItsTiles(colorHex: String?, onDarkMap: Bool) {
        let palette = RouteColors.mapLine(colorHex: colorHex, onDarkMap: onDarkMap)
        let tile = onDarkMap ? RouteColors.darkMapTile : RouteColors.lightMapTile
        // Either the line or the edge around it stands out from the tiles.
        #expect(max(palette.line.contrast(with: tile), palette.casing.contrast(with: tile)) >= RouteColors.minimumContrast)
    }

    @Test func aRouteWithoutAColourIsDrawnInBlue() {
        let day = RouteColors.mapLine(colorHex: nil, onDarkMap: false)
        #expect(day.line.blue > day.line.red)
        #expect(day.line.contrast(with: RouteColors.lightMapTile) >= RouteColors.minimumContrast)
        #expect(RouteColors.mapLine(colorHex: "nope", onDarkMap: true).line.contrast(with: RouteColors.darkMapTile) >= RouteColors.minimumContrast)
    }

    @Test func walksReadOnTheirTiles() {
        #expect(RouteColors.mapWalk(onDarkMap: false).contrast(with: RouteColors.lightMapTile) >= 4.5)
        #expect(RouteColors.mapWalk(onDarkMap: true).contrast(with: RouteColors.darkMapTile) >= 4.5)
    }

    @Test(arguments: MapSymbol.allCases) func everyMapSymbolExists(_ symbol: MapSymbol) {
        #expect(UIImage(systemName: symbol.rawValue) != nil, "No SF Symbol named \(symbol.rawValue)")
    }

    @Test func everyNoteHasText() {
        for note in MapNote.allCases {
            #expect(!note.text.isEmpty)
        }
    }
}
