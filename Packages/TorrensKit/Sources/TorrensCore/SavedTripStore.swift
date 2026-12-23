import Foundation

/// The user's saved trips, kept in order in one JSON file.
public actor SavedTripStore {
    private struct FileFormat: Codable {
        var version = 1
        var trips: [SavedTrip]
    }

    private let fileURL: URL
    private var cache: [SavedTrip]?

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// All saved trips in display order.
    public func all() -> [SavedTrip] {
        if let cache { return cache }
        let loaded = load()
        cache = loaded
        return loaded
    }

    public func add(_ trip: SavedTrip) throws {
        var trips = all()
        trips.append(trip)
        try save(trips)
    }

    /// Replaces the trip with the same id. Does nothing if it is not saved.
    public func update(_ trip: SavedTrip) throws {
        var trips = all()
        guard let index = trips.firstIndex(where: { $0.id == trip.id }) else { return }
        trips[index] = trip
        try save(trips)
    }

    public func remove(id: UUID) throws {
        var trips = all()
        trips.removeAll { $0.id == id }
        try save(trips)
    }

    /// Same semantics as SwiftUI's `move(fromOffsets:toOffset:)`.
    public func move(fromOffsets source: IndexSet, toOffset destination: Int) throws {
        var trips = all()
        let moving = source.map { trips[$0] }
        let insertAt = destination - source.count(in: 0..<destination)
        for index in source.reversed() { trips.remove(at: index) }
        trips.insert(contentsOf: moving, at: insertAt)
        try save(trips)
    }

    /// Puts the saved trips in the order of `ids`. A trip that is not named
    /// keeps its place after the ones that are.
    public func setOrder(_ ids: [UUID]) throws {
        let trips = all()
        var position: [UUID: Int] = [:]
        for (index, id) in ids.enumerated() where position[id] == nil { position[id] = index }
        let ordered = trips.enumerated().sorted { left, right in
            let leftKey = position[left.element.id] ?? ids.count + left.offset
            let rightKey = position[right.element.id] ?? ids.count + right.offset
            return leftKey < rightKey
        }
        try save(ordered.map(\.element))
    }

    /// Moves a trip into the collection called `name`, or out of its
    /// collection when `name` is `nil` or blank. Does nothing if the trip is
    /// not saved.
    public func setCollection(_ name: String?, forTrip id: UUID) throws {
        var trips = all()
        guard let index = trips.firstIndex(where: { $0.id == id }) else { return }
        trips[index].collection = SavedTrip.collectionName(name)
        try save(trips)
    }

    /// Gives every trip in the collection `name` the collection `newName`:
    /// a new name renames the collection, another collection's name merges
    /// the two, and `nil` takes the trips out of any collection. No trip is
    /// removed.
    public func renameCollection(_ name: String, to newName: String?) throws {
        var trips = all()
        let renamed = SavedTrip.collectionName(newName)
        for index in trips.indices where trips[index].collection == name {
            trips[index].collection = renamed
        }
        try save(trips)
    }

    private func load() -> [SavedTrip] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let file = try? decoder.decode(FileFormat.self, from: data) { return file.trips }
        // Unreadable file: keep it aside for recovery instead of overwriting it.
        let aside = fileURL.appendingPathExtension("corrupt")
        try? FileManager.default.removeItem(at: aside)
        try? FileManager.default.moveItem(at: fileURL, to: aside)
        return []
    }

    private func save(_ trips: [SavedTrip]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(FileFormat(trips: trips))
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
        cache = trips
    }
}
