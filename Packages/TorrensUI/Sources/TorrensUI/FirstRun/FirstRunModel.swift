import Foundation
import Observation
import TorrensCore

/// The first-run download: fetch the timetable, then open it.
@MainActor
@Observable
final class FirstRunModel {
    enum Phase: Equatable {
        case ready
        case downloading(progress: Double)
        case failed(message: String)
        case finished
    }

    private(set) var phase: Phase = .ready

    private let updater: any BundleUpdating
    private let open: @MainActor (URL) throws -> Void

    /// - Parameter open: Opens the installed bundle; the app passes
    ///   `AppServices.openTimetable(at:)`.
    init(updater: any BundleUpdating, open: @escaping @MainActor (URL) throws -> Void) {
        self.updater = updater
        self.open = open
    }

    var isDownloading: Bool {
        if case .downloading = phase { true } else { false }
    }

    /// Downloads and opens the timetable. Call again to retry after a failure.
    func download() async {
        guard !isDownloading, phase != .finished else { return }
        phase = .downloading(progress: 0)
        do {
            let url = try await updater.install { [weak self] value in
                Task { @MainActor in self?.report(progress: value) }
            }
            try open(url)
            phase = .finished
        } catch {
            phase = .failed(message: error.localizedDescription)
        }
    }

    /// Progress arrives from the downloader's own thread, possibly late, so
    /// it only ever moves forward and never revives a finished download.
    private func report(progress value: Double) {
        guard case .downloading(let current) = phase else { return }
        phase = .downloading(progress: min(max(current, value), 1))
    }
}
