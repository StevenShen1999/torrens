import SwiftUI
import TorrensCore

/// About/Data: what timetable is installed, updating it, and attribution.
struct AboutView: View {
    @State private var model: AboutModel
    private let session: TimetableSession

    init(session: TimetableSession, now: @escaping @Sendable () -> Date) {
        self.session = session
        _model = State(initialValue: AboutModel(session: session, now: now))
    }

    var body: some View {
        Form {
            timetableSection
            updateSection
            Section("App") {
                LabeledContent("Version", value: model.appVersion)
            }
            Section("Data") {
                Text(AboutModel.attribution)
                Text(AboutModel.disclaimer)
            }
        }
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
        // Reads the details again once an update has been installed.
        .task(id: session.revision) { await model.load() }
    }

    @ViewBuilder private var timetableSection: some View {
        Section("Timetable") {
            if let info = model.info {
                LabeledContent("Version", value: String(info.feedVersion))
                LabeledContent("Valid from", value: TimeText.day(info.validFrom))
                LabeledContent("Valid to", value: TimeText.day(info.validTo))
                if model.isOutOfDate {
                    StatusLabel(symbol: .warning, tint: .orange, text: "This timetable is out of date. Update to see current services.")
                }
            } else if let message = model.errorMessage {
                StatusLabel(symbol: .warning, tint: .orange, text: message)
            }
        }
    }

    @ViewBuilder private var updateSection: some View {
        Section {
            Button("Check for update") {
                Task { await session.check() }
            }
            .disabled(isBusy)
            .accessibilityIdentifier("about.checkUpdate")

            switch session.update {
            case .idle:
                EmptyView()
            case .checking:
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Checking…")
                        .foregroundStyle(.secondary)
                }
            case .upToDate:
                StatusLabel(symbol: .done, tint: .green, text: "You have the latest timetable.")
            case .available(let feedVersion, let bytes):
                StatusLabel(symbol: .update, tint: .accentColor, text: "Version \(feedVersion) is available (\(TimeText.size(bytes: bytes))).")
                Button("Download and install") {
                    Task { await session.install() }
                }
                .accessibilityIdentifier("about.install")
            case .installing(let progress):
                ProgressView(value: progress) {
                    Text("Updating timetable…")
                }
            case .installed:
                StatusLabel(symbol: .done, tint: .green, text: "Timetable updated.")
            case .checkFailed(let message):
                StatusLabel(symbol: .warning, tint: .orange, text: message)
            case .installFailed(let message):
                StatusLabel(symbol: .warning, tint: .orange, text: message)
                Button("Try again") {
                    Task { await session.install() }
                }
                .accessibilityIdentifier("about.install")
            }
        } header: {
            Text("Update")
        } footer: {
            Text("A new timetable is published about twice a week. Updating replaces the one on this device.")
        }
    }

    private var isBusy: Bool {
        switch session.update {
        case .checking, .installing: true
        default: false
        }
    }
}

/// An icon and a line of text reporting how something went.
private struct StatusLabel: View {
    let symbol: Symbol
    let tint: Color
    let text: String

    var body: some View {
        Label {
            Text(text)
        } icon: {
            Image(symbol)
                .foregroundStyle(tint)
        }
        .accessibilityIdentifier("about.status")
    }
}
