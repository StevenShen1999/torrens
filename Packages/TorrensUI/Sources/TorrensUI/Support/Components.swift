import SwiftUI
import TorrensCore

extension Image {
    init(_ symbol: Symbol) {
        self.init(systemName: symbol.rawValue)
    }
}

/// The route's short name in the route's own colours.
struct RouteBadge: View {
    let route: RouteInfo

    var body: some View {
        let palette = RouteColors.palette(colorHex: route.colorHex, textColorHex: route.textColorHex)
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Text(route.badgeText)
            .font(.subheadline.weight(.bold))
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .foregroundStyle(palette.map { Color($0.text) } ?? Color.primary)
            .background(palette.map { Color($0.background) } ?? Color(.tertiarySystemFill), in: shape)
            // Keeps a white or near-background badge visible in either appearance.
            .overlay(shape.strokeBorder(Color.primary.opacity(0.15)))
            .accessibilityLabel("\(route.mode.label) \(route.badgeText)")
    }
}

/// Side by side at ordinary text sizes; stacked at accessibility sizes, where
/// a row has no width to spare for a second column.
struct AdaptiveStack<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ViewBuilder let content: Content

    var body: some View {
        let layout =
            dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        layout { content }
    }
}

/// A mode icon in a column of fixed width, so the text beside it lines up.
/// At accessibility sizes it sits above the text instead and takes its own
/// width.
struct ModeIcon: View {
    let mode: Mode
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var width = 30.0

    var body: some View {
        Image(mode.symbol)
            .font(.title3)
            .frame(width: dynamicTypeSize.isAccessibilitySize ? nil : width)
            .accessibilityLabel(mode.label)
    }
}

/// A place in a list: icon, name, and its address or stop number.
struct PlaceRow: View {
    let place: Place

    var body: some View {
        AdaptiveStack {
            ModeIcon(mode: place.modes.primaryMode ?? .bus)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(place.name)
                    .foregroundStyle(.primary)
                if let subtitle = TripText.placeSubtitle(place) {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// "Booking may be required" on coaches, "School service" on school buses.
struct ServiceNote: View {
    let mode: Mode

    var body: some View {
        if let note = mode.serviceNote {
            // Not a Label: inside a list row a Label gets the list's wide icon
            // column and pulls the row separator in with it.
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(.note)
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(note)
            }
            .font(.footnote.weight(.medium))
        }
    }
}
