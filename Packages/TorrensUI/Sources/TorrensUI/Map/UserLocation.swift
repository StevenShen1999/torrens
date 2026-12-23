import CoreLocation
import Observation

/// Whether the app may show where the user is.
enum LocationAccess: Equatable, Sendable {
    /// The user has not been asked yet.
    case notAsked
    case allowed
    /// Refused by the user, or not theirs to grant (restricted).
    case denied

    init(_ status: CLAuthorizationStatus) {
        switch status {
        case .notDetermined: self = .notAsked
        case .authorizedWhenInUse, .authorizedAlways: self = .allowed
        case .denied, .restricted: self = .denied
        @unknown default: self = .denied
        }
    }
}

/// The part of CoreLocation the map needs: reading the access the user gave
/// and asking for it. Behind a protocol so the map's logic runs in tests
/// without CoreLocation.
@MainActor
protocol LocationAuthority: AnyObject {
    var access: LocationAccess { get }
    /// Called whenever the access changes, including the answer to
    /// `requestWhenInUse()`.
    var onChange: (@MainActor (LocationAccess) -> Void)? { get set }
    /// Shows the system's prompt. Does nothing once the user has answered.
    func requestWhenInUse()
}

/// CoreLocation itself. The position is only ever read by MapKit to draw the
/// user's dot; this type asks for access and never sees a coordinate.
@MainActor
final class SystemLocationAuthority: NSObject, LocationAuthority {
    var onChange: (@MainActor (LocationAccess) -> Void)?

    // Made on first use: the view creates this type more often than it shows
    // a map.
    private lazy var manager: CLLocationManager = {
        let manager = CLLocationManager()
        manager.delegate = self
        return manager
    }()

    var access: LocationAccess { LocationAccess(manager.authorizationStatus) }

    func requestWhenInUse() {
        manager.requestWhenInUseAuthorization()
    }
}

extension SystemLocationAuthority: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let access = LocationAccess(manager.authorizationStatus)
        Task { @MainActor in self.onChange?(access) }
    }
}

/// Whether the map shows the user's position. Asks for access once, when the
/// map opens, and only if the user has never been asked: a refusal means no
/// dot, without an error and without asking again.
@MainActor
@Observable
final class UserLocation {
    private(set) var access: LocationAccess = .notAsked

    private let authority: any LocationAuthority
    private var hasStarted = false

    init(authority: any LocationAuthority) {
        self.authority = authority
    }

    /// `true` when the map may draw the user's dot and offer to centre on it.
    var isShown: Bool { access == .allowed }

    /// Call when the map opens. Safe to call again.
    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        authority.onChange = { [weak self] access in self?.access = access }
        access = authority.access
        if access == .notAsked {
            authority.requestWhenInUse()
        }
    }
}
