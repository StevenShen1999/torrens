import TorrensCore

/// Every SF Symbol the app uses, in one place so a test can confirm that each
/// name exists (a wrong name draws nothing).
enum Symbol: String, CaseIterable {
    // Front views, to sit beside the bus. Apple's "tram" symbol is the usual
    // glyph for a train; "lightrail" is the one with a tram's pantograph.
    case train = "tram.fill"
    case tram = "lightrail.fill"
    case bus = "bus.fill"
    case ferry = "ferry.fill"
    case add = "plus"
    case about = "info.circle"
    case reverse = "arrow.up.arrow.down"
    case warning = "exclamationmark.triangle.fill"
    case update = "arrow.down.circle.fill"
    case search = "magnifyingglass"
    case clear = "xmark.circle.fill"
    case selected = "checkmark"
    case note = "info.circle.fill"
    case noServices = "moon.zzz"
    case noTrips = "bookmark"
    case done = "checkmark.circle.fill"
    case unavailable = "questionmark.circle"
    // Journeys.
    case walk = "figure.walk"
    case change = "arrow.triangle.swap"
    case wait = "clock"
    case stops = "list.bullet"
    // Map.
    case map = "map"
    case locate = "location"
    case vehicle = "location.north.circle.fill"
    case stopPin = "circle.circle.fill"
    // Live data.
    case live = "dot.radiowaves.left.and.right"
    case alert = "exclamationmark.bubble.fill"
    case link = "arrow.up.right.square"
    case retry = "arrow.clockwise"
    // Collections of trips.
    case collection = "folder"
    case newCollection = "folder.badge.plus"
    case leaveCollection = "folder.badge.minus"
    case rename = "pencil"
    case more = "ellipsis.circle"
    /// A row that opens a list of its own.
    case disclose = "chevron.right"
    /// A row that can be ticked and is not. Ticked, it shows `done`.
    case notChosen = "circle"
}

extension Mode {
    var symbol: Symbol {
        switch self {
        case .tram: .tram
        case .train: .train
        case .bus, .coach, .schoolBus: .bus
        case .ferry: .ferry
        }
    }

    var label: String {
        switch self {
        case .tram: "Tram"
        case .train: "Train"
        case .bus: "Bus"
        case .ferry: "Ferry"
        case .coach: "Coach"
        case .schoolBus: "School bus"
        }
    }

    /// Shown on services that are not ordinary turn-up-and-go public transport.
    var serviceNote: String? {
        switch self {
        case .coach: "Booking may be required"
        case .schoolBus: "School service"
        case .tram, .train, .bus, .ferry: nil
        }
    }
}

extension ModeSet {
    /// The modes in the set, most prominent first.
    var modes: [Mode] {
        [Mode.train, .tram, .ferry, .bus, .coach, .schoolBus].filter { contains($0.set) }
    }

    var primaryMode: Mode? { modes.first }
}
