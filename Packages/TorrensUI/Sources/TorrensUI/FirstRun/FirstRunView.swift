import SwiftUI
import TorrensCore

/// Shown until a timetable is installed. The download starts by itself, so
/// there is nothing to tap unless it fails.
struct FirstRunView: View {
    @State private var model: FirstRunModel

    init(services: AppServices) {
        _model = State(initialValue: FirstRunModel(updater: services.updater) { url in try services.openTimetable(at: url) })
    }

    var body: some View {
        // The explanation scrolls only when the text is too large to fit;
        // the progress stays in sight at the bottom either way.
        ViewThatFits(in: .vertical) {
            intro
                .frame(maxHeight: .infinity)
            ScrollView { intro }
        }
        .frame(maxWidth: .infinity)
        .safeAreaInset(edge: .bottom) { actions }
        .background(Color(.systemBackground))
        .task { await model.download() }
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
            Text("Adelaide timetables that work offline. Getting the timetable, about 3 MB, takes a moment the first time.")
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
            // Only a download that failed needs a tap.
            if case .failed = model.phase {
                Button {
                    Task { await model.download() }
                } label: {
                    Text("Try again")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .accessibilityIdentifier("firstRun.download")
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity)
        .background(Color(.systemBackground))
    }

    @ViewBuilder private var status: some View {
        switch model.phase {
        case .ready:
            // The moment before the download starts.
            ProgressView(value: 0) {
                Text("Getting the timetable…")
            }
            .font(.subheadline)
        case .downloading(let progress):
            ProgressView(value: progress) {
                Text("Getting the timetable…")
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
