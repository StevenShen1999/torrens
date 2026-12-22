import SwiftUI
import TorrensCore

/// Shown until a timetable is installed: one explanation and one button.
struct FirstRunView: View {
    @State private var model: FirstRunModel

    init(services: AppServices) {
        _model = State(initialValue: FirstRunModel(updater: services.updater) { url in try services.openTimetable(at: url) })
    }

    var body: some View {
        // The explanation scrolls only when the text is too large to fit;
        // the button stays in reach at the bottom either way.
        ViewThatFits(in: .vertical) {
            intro
                .frame(maxHeight: .infinity)
            ScrollView { intro }
        }
        .frame(maxWidth: .infinity)
        .safeAreaInset(edge: .bottom) { actions }
        .background(Color(.systemBackground))
    }

    private var intro: some View {
        VStack(spacing: 16) {
            Image(.train)
                .font(.system(size: 56))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text("Torrens")
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
            Text(
                "Adelaide timetables that work offline. Download the timetable once, about 3 MB, and your saved trips open with or without a connection."
            )
            .font(.body)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: 520)
    }

    private var actions: some View {
        VStack(spacing: 16) {
            status
            Button {
                Task { await model.download() }
            } label: {
                Text(buttonTitle)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.isDownloading || model.phase == .finished)
            .accessibilityIdentifier("firstRun.download")
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity)
        .background(Color(.systemBackground))
    }

    private var buttonTitle: String {
        if case .failed = model.phase { "Try again" } else { "Download timetable" }
    }

    @ViewBuilder private var status: some View {
        switch model.phase {
        case .ready:
            EmptyView()
        case .downloading(let progress):
            ProgressView(value: progress) {
                Text("Downloading timetable…")
            }
            .font(.subheadline)
        case .finished:
            ProgressView(value: 1) {
                Text("Opening timetable…")
            }
            .font(.subheadline)
        case .failed(let message):
            Label {
                Text(message)
            } icon: {
                Image(.warning)
                    .foregroundStyle(.orange)
            }
            .font(.subheadline)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("firstRun.error")
        }
    }
}
