import Foundation
import Observation
import TorrensCore

/// What the About/Data screen says about the installed timetable and the app.
@MainActor
@Observable
final class AboutModel {
    static let attribution =
        "Timetable data: Adelaide Metro – Department for Infrastructure and Transport, South Australia. "
        + "Licensed under Creative Commons Attribution."
    static let disclaimer = "Torrens is not affiliated with Adelaide Metro."

    private(set) var info: TimetableInfo?
    /// Why the timetable's details could not be read, if they could not.
    private(set) var errorMessage: String?
    /// `true` when the timetable's last day is already past in Adelaide.
    private(set) var isOutOfDate = false
    /// E.g. "0.1.0 (1)".
    let appVersion: String

    private let session: TimetableSession
    private let now: @Sendable () -> Date

    init(session: TimetableSession, now: @escaping @Sendable () -> Date, appVersion: String = AboutModel.bundleVersion()) {
        self.session = session
        self.now = now
        self.appVersion = appVersion
    }

    /// Reads the current timetable's details. Call again after an update.
    func load() async {
        do {
            let current = try await session.timetable.info()
            info = current
            errorMessage = nil
            isOutOfDate = current.validTo < AdelaideCalendar.serviceDate(for: now())
        } catch {
            info = nil
            errorMessage = error.localizedDescription
            isOutOfDate = false
        }
    }

    /// The app's version and build from its Info.plist.
    nonisolated static func bundleVersion(_ bundle: Bundle = .main) -> String {
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        switch (version, build) {
        case (let version?, let build?): return "\(version) (\(build))"
        case (let version?, nil): return version
        case (nil, let build?): return build
        case (nil, nil): return "Unknown"
        }
    }
}
