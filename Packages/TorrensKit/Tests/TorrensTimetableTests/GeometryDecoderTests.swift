import Foundation
import Testing
import TorrensCore

@testable import TorrensTimetable

/// The blob decoders on their own, without a bundle.
@Suite struct GeometryDecoderTests {
    // MARK: Varints

    @Test func oneByteNumbers() {
        #expect(Varint.numbers(in: bytes("00017f")) == [0, 1, 127])
    }

    @Test func numbersOfSeveralBytes() {
        #expect(Varint.numbers(in: bytes("8001")) == [128])
        #expect(Varint.numbers(in: bytes("ac02")) == [300])
        #expect(Varint.numbers(in: bytes("ffff03")) == [65535])
        // The first number of the mini bundle's shape 1: zigzag of -3492110.
        #expect(Varint.numbers(in: bytes("9ba4aa03")) == [6_984_219])
        #expect(Varint.numbers(in: bytes("05ac027f8001")) == [5, 300, 127, 128])
    }

    @Test func largestNumber() {
        #expect(Varint.numbers(in: bytes("ffffffffffffffffff01")) == [UInt64.max])
        #expect(Varint.numbers(in: bytes("80808080808080808001")) == [1 << 63])
    }

    @Test func numberThatDoesNotFitIsRefused() {
        // A tenth byte with more than the one bit that is left.
        #expect(Varint.numbers(in: bytes("ffffffffffffffffff02")) == nil)
        #expect(Varint.numbers(in: bytes("ffffffffffffffffff7f")) == nil)
        // An eleventh byte.
        #expect(Varint.numbers(in: bytes("8080808080808080808001")) == nil)
        #expect(Varint.numbers(in: Data(repeating: 0x80, count: 500) + [0x00]) == nil)
    }

    @Test func truncatedBlobIsRefused() {
        #expect(Varint.numbers(in: bytes("80")) == nil)
        #expect(Varint.numbers(in: bytes("0180")) == nil)
        #expect(Varint.numbers(in: bytes("9ba4aa")) == nil)
    }

    @Test func emptyBlobHasNoNumbers() {
        #expect(Varint.numbers(in: Data()) == [])
    }

    @Test func blobThatIsASliceOfAnother() {
        // Data keeps the indexes of what it was cut from.
        let whole = bytes("ffffac027f")
        #expect(Varint.numbers(in: whole.dropFirst(2)) == [300, 127])
    }

    @Test func zigzag() {
        #expect([0, 1, 2, 3, 4, 5].map(Varint.zigzag) == [0, -1, 1, -2, 2, -3])
        #expect(Varint.zigzag(6_984_219) == -3_492_110)
        #expect(Varint.zigzag(27_719_180) == 13_859_590)
        #expect(Varint.zigzag(UInt64.max) == Int64.min)
        #expect(Varint.zigzag(UInt64.max - 1) == Int64.max)
    }

    // MARK: Points

    @Test func pointsOfTheFixtureLines() {
        #expect(RouteLine.points(in: bytes(MiniLines.shape1Points)) == MiniLines.shape1)
        #expect(RouteLine.points(in: bytes(MiniLines.shape2Points)) == MiniLines.shape2)
        #expect(RouteLine.points(in: bytes(MiniLines.shape3Points)) == MiniLines.shape3)
        #expect(RouteLine.points(in: bytes(MiniLines.shape4Points)) == MiniLines.shape4)
        #expect(RouteLine.points(in: bytes(MiniLines.shape5Points)) == MiniLines.shape5)
    }

    @Test func stepsInEveryDirection() {
        // (1, 2), then steps of (-3, 4), (5, -6) and (-7, -8) hundred-thousandths.
        #expect(
            RouteLine.points(in: bytes("0204" + "0508" + "0a0b" + "0d0f")) == line((0.00001, 0.00002), (-0.00002, 0.00006), (0.00003, 0), (-0.00004, -0.00008)))
    }

    @Test func aSinglePointIsALine() {
        #expect(RouteLine.points(in: bytes("9ba4aa038cec9b0d")) == line((-34.9211, 138.5959)))
    }

    @Test func emptyPointsBlobHasNoPoints() {
        #expect(RouteLine.points(in: Data()) == [])
    }

    @Test func pointsCutShortAreRefused() {
        let whole = bytes(MiniLines.shape1Points)
        // In the middle of a number.
        #expect(RouteLine.points(in: whole.dropLast()) == nil)
        // After a latitude.
        #expect(RouteLine.points(in: whole.dropLast(2)) == nil)
        // After a whole point: a shorter line.
        #expect(RouteLine.points(in: whole.dropLast(4)) == Array(MiniLines.shape1.dropLast()))
    }

    @Test func trailingBytesAfterThePointsAreRefused() {
        let whole = bytes(MiniLines.shape1Points)
        // One more number: a latitude without a longitude.
        #expect(RouteLine.points(in: whole + [0x02]) == nil)
        // A byte that starts a number and never ends it.
        #expect(RouteLine.points(in: whole + [0x80]) == nil)
    }

    @Test func pointsNowhereOnEarthAreRefused() {
        // Latitude 90 is the pole; one step further is not a place.
        #expect(RouteLine.points(in: bytes("80d1ca0800")) == line((90, 0)))
        #expect(RouteLine.points(in: bytes("82d1ca0800")) == nil)
        #expect(RouteLine.points(in: bytes("0080a29511")) == line((0, 180)))
        #expect(RouteLine.points(in: bytes("0082a29511")) == nil)
        // A step that overflows 64 bits.
        #expect(RouteLine.points(in: bytes("0200" + "feffffffffffffffff01" + "00")) == nil)
        #expect(RouteLine.points(in: bytes("0100" + "ffffffffffffffffff01" + "00")) == nil)
    }

    // MARK: Stops

    @Test func stopsOfTheFixtureLines() {
        #expect(RouteLine.stops(in: bytes("000302")) == [0, 3, 5])
        #expect(RouteLine.stops(in: bytes("000203")) == [0, 2, 5])
        #expect(RouteLine.stops(in: bytes("0002020202")) == [0, 2, 4, 6, 8])
        #expect(RouteLine.stops(in: bytes("010202")) == [1, 3, 5])
    }

    @Test func stopsWithLargeAndZeroIncreases() {
        #expect(RouteLine.stops(in: bytes("ac0200008001")) == [300, 300, 300, 428])
    }

    @Test func stopsBlobEdges() {
        #expect(RouteLine.stops(in: Data()) == [])
        #expect(RouteLine.stops(in: bytes("000380")) == nil)
        // Indexes too large to count with.
        #expect(RouteLine.stops(in: bytes("ffffffffffffffffff01")) == nil)
        #expect(RouteLine.stops(in: bytes("ffffffffffffffff7f" + "01")) == nil)
    }

    // MARK: Lines

    @Test func lineFromBothBlobs() throws {
        let decoded = try #require(RouteLine(points: bytes(MiniLines.shape5Points), stops: bytes("010202")))
        #expect(decoded == RouteLine(points: MiniLines.shape5, stops: [1, 3, 5]))
        #expect(RouteLine(points: bytes("80"), stops: bytes("010202")) == nil)
        #expect(RouteLine(points: bytes(MiniLines.shape5Points), stops: bytes("0180")) == nil)
    }

    @Test func partOfALine() {
        let route = RouteLine(points: MiniLines.shape5, stops: [1, 3, 5])
        #expect(route.path(from: 0, to: 1) == Array(MiniLines.shape5[1...3]))
        #expect(route.path(from: 1, to: 2) == Array(MiniLines.shape5[3...5]))
        #expect(route.path(from: 0, to: 2) == Array(MiniLines.shape5[1...5]))
        #expect(route.path(from: 1, to: 1) == nil)
        #expect(route.path(from: 2, to: 1) == nil)
        #expect(route.path(from: -1, to: 1) == nil)
        #expect(route.path(from: 1, to: 3) == nil)
    }

    @Test func stopsThatShareAnIndexGiveASinglePoint() {
        let route = RouteLine(points: MiniLines.shape1, stops: [0, 3, 3, 5])
        #expect(route.path(from: 1, to: 2) == [MiniLines.shape1[3]])
        #expect(route.path(from: 0, to: 2) == Array(MiniLines.shape1[0...3]))
        #expect(route.path(from: 2, to: 3) == Array(MiniLines.shape1[3...5]))
    }

    @Test func extraStopsAreIgnoredAndMissingOnesAreNotCovered() {
        // More entries than the pattern has stops: the ones asked for still work.
        let long = RouteLine(points: MiniLines.shape1, stops: [0, 3, 5, 5, 5])
        #expect(long.path(from: 0, to: 2) == MiniLines.shape1)
        // Fewer entries, or an index past the last point.
        let short = RouteLine(points: MiniLines.shape1, stops: [0, 3])
        #expect(short.path(from: 0, to: 1) == Array(MiniLines.shape1[0...3]))
        #expect(short.path(from: 1, to: 2) == nil)
        let beyond = RouteLine(points: MiniLines.shape1, stops: [0, 3, 6])
        #expect(beyond.path(from: 0, to: 1) == Array(MiniLines.shape1[0...3]))
        #expect(beyond.path(from: 1, to: 2) == nil)
        #expect(RouteLine(points: [], stops: [0, 0]).path(from: 0, to: 1) == nil)
    }
}
