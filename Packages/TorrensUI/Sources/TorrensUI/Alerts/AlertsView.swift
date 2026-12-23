import SwiftUI
import TorrensCore

/// The service alerts for some routes, stops and trips: those that apply now,
/// then those still to come.
struct AlertsView: View {
    @State private var model: AlertsModel
    @Environment(\.scenePhase) private var scenePhase

    /// `RootView` creates the screen with exactly these arguments.
    init(scope: AlertScope, live: (any LiveQuerying)?, now: @escaping @Sendable () -> Date) {
        _model = State(initialValue: AlertsModel(scope: scope, live: live, now: now))
    }

    var body: some View {
        List {
            switch model.phase {
            case .loading:
                Section {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                }
            case .notSetUp:
                Section {
                    ContentUnavailableView {
                        Label("Live alerts aren't set up", systemImage: Symbol.live.rawValue)
                    } description: {
                        Text("This copy of Torrens isn't connected to live data, so it has no service alerts to show. The timetable works as usual.")
                    }
                    .listRowBackground(Color.clear)
                }
            case .failed:
                Section {
                    ContentUnavailableView {
                        Label("Couldn't load alerts", systemImage: Symbol.warning.rawValue)
                    } description: {
                        Text(AlertsModel.failureMessage)
                    } actions: {
                        Button("Try again") {
                            Task { await model.retry() }
                        }
                        .accessibilityIdentifier("alerts.retry")
                    }
                    .listRowBackground(Color.clear)
                }
            case .loaded:
                if model.count == 0 {
                    Section {
                        ContentUnavailableView {
                            Label("No alerts for this trip", systemImage: Symbol.done.rawValue)
                        } description: {
                            Text("Nothing is reported for the routes this trip uses.")
                        }
                        .listRowBackground(Color.clear)
                        .accessibilityIdentifier("alerts.empty")
                    }
                } else {
                    alerts
                }
            }
        }
        .navigationTitle("Alerts")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await model.load() }
        .task { await model.load() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await model.load() }
            }
        }
    }

    @ViewBuilder private var alerts: some View {
        if !model.active.isEmpty {
            Section {
                ForEach(Array(model.active.enumerated()), id: \.element.id) { index, item in
                    AlertRow(item: item, index: index)
                }
            }
        }
        if !model.upcoming.isEmpty {
            Section("Upcoming") {
                ForEach(Array(model.upcoming.enumerated()), id: \.element.id) { index, item in
                    AlertRow(item: item, index: model.active.count + index)
                }
            }
        }
    }
}

/// One alert: what it is, what it is about, when it applies, and its text,
/// cut to a few lines until the reader asks for the rest.
private struct AlertRow: View {
    let item: AlertItem
    /// The row's position in the whole list.
    let index: Int

    /// The lines of text shown before "Show more".
    private static let collapsedLines = 4

    @State private var isExpanded = false
    @State private var fullHeight = 0.0
    @State private var collapsedHeight = 0.0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.headline)
                if let kind = item.kind {
                    Text(kind)
                        .font(.subheadline.weight(.semibold))
                }
                Group {
                    if let subject = item.subject {
                        Text(subject)
                    }
                    Text(item.period)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                if let text = item.body {
                    bodyText(text)
                        .padding(.top, 2)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("alerts.row.\(index)")

            if item.body != nil, isExpanded || fullHeight > collapsedHeight + 1 {
                Button(isExpanded ? "Show less" : "Show more") {
                    isExpanded.toggle()
                }
                .font(.subheadline)
                .buttonStyle(.borderless)
                .accessibilityIdentifier("alerts.more.\(index)")
            }
            if let link = item.link {
                Link(destination: link) {
                    // Not a Label: in a list row a Label takes the list's wide
                    // icon column.
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text("More information")
                        Image(.link)
                            .accessibilityHidden(true)
                    }
                    .font(.subheadline)
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("alerts.link.\(index)")
            }
        }
        .padding(.vertical, 4)
    }

    /// The description. Until the reader asks for all of it, it is shown
    /// without its blank lines and cut to a few lines. A hidden full-length
    /// copy sits behind it: comparing the two heights says whether there is
    /// more to show, at any text size.
    private func bodyText(_ text: String) -> some View {
        let compact = AlertText.compact(text)
        return Text(isExpanded ? text : compact)
            .lineLimit(isExpanded ? nil : Self.collapsedLines)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: Double.self) {
                $0.size.height
            } action: { height in
                if !isExpanded { collapsedHeight = height }
            }
            .background(alignment: .topLeading) {
                Text(compact)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .hidden()
                    .accessibilityHidden(true)
                    .onGeometryChange(for: Double.self) {
                        $0.size.height
                    } action: { height in
                        fullHeight = height
                    }
            }
    }
}
