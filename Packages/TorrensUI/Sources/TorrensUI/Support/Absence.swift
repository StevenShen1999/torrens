import SwiftUI

/// Notices when the app comes back after a long time in the background.
///
/// Every screen with live data already asks again whenever the app becomes
/// active. This is for what should happen only after a real absence, such as
/// moving the screen: switching to another app for a moment must not do it.
struct Absence {
    /// How long in the background counts as long.
    static let long: TimeInterval = 5 * 60

    private var leftAt: Date?

    /// Feed it every scene phase. Returns `true` once, when the app becomes
    /// active after `long` or more in the background.
    mutating func endsLong(with phase: ScenePhase, at date: Date) -> Bool {
        switch phase {
        case .background:
            // The app can be told twice; the first time is when it left.
            if leftAt == nil { leftAt = date }
            return false
        case .active:
            guard let leftAt else { return false }
            self.leftAt = nil
            return date.timeIntervalSince(leftAt) >= Self.long
        default:
            // Inactive, on the way out or back in: the app has not left.
            return false
        }
    }
}
