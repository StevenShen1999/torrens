import SwiftUI

/// An sRGB colour with components from 0 to 1.
struct RGB: Hashable, Sendable {
    var red: Double
    var green: Double
    var blue: Double

    static let black = RGB(red: 0, green: 0, blue: 0)
    static let white = RGB(red: 1, green: 1, blue: 1)

    init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    /// From six hex digits without "#", as the timetable stores them.
    init?(hex: String?) {
        guard let hex, hex.count == 6, hex.allSatisfy(\.isHexDigit), let value = UInt32(hex, radix: 16) else { return nil }
        self.init(red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }

    /// WCAG relative luminance.
    var luminance: Double {
        func linear(_ component: Double) -> Double {
            component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// WCAG contrast ratio, from 1 (identical) to 21 (black on white).
    func contrast(with other: RGB) -> Double {
        let lighter = max(luminance, other.luminance)
        let darker = min(luminance, other.luminance)
        return (lighter + 0.05) / (darker + 0.05)
    }
}

extension Color {
    init(_ rgb: RGB) {
        self.init(.sRGB, red: rgb.red, green: rgb.green, blue: rgb.blue)
    }
}

/// The colours of a route badge.
struct BadgePalette: Hashable, Sendable {
    var background: RGB
    var text: RGB
}

enum RouteColors {
    /// Badge text is short and bold, so the WCAG ratio for large text and
    /// graphics applies.
    static let minimumContrast = 3.0

    /// The route's own colours when they are usable. `nil` when the route has
    /// no valid colour, so the badge falls back to system colours. A missing
    /// or unreadable text colour is replaced by black or white.
    static func palette(colorHex: String?, textColorHex: String?) -> BadgePalette? {
        guard let background = RGB(hex: colorHex) else { return nil }
        if let text = RGB(hex: textColorHex), text.contrast(with: background) >= minimumContrast {
            return BadgePalette(background: background, text: text)
        }
        let useWhite = RGB.white.contrast(with: background) >= RGB.black.contrast(with: background)
        return BadgePalette(background: background, text: useWhite ? .white : .black)
    }

    /// The route's colour for drawing a line on a list row, or `nil` when it
    /// would not show against the row (dark blue in dark mode, yellow in
    /// light mode), so the caller falls back to the label colour.
    static func line(colorHex: String?, onDarkBackground: Bool) -> RGB? {
        guard let color = RGB(hex: colorHex) else { return nil }
        // The grouped-list row colours: white, and #1C1C1E in dark mode.
        let background = onDarkBackground ? RGB(red: 0.11, green: 0.11, blue: 0.118) : RGB.white
        return color.contrast(with: background) >= minimumContrast ? color : nil
    }
}

/// The colours of a ride's line on the map: the line itself and the edge
/// drawn around it.
struct MapLinePalette: Hashable, Sendable {
    var line: RGB
    var casing: RGB
}

extension RouteColors {
    /// Roughly what Apple's standard map tiles look like away from roads,
    /// parks and water.
    static let lightMapTile = RGB(red: 0.96, green: 0.95, blue: 0.93)
    static let darkMapTile = RGB(red: 0.13, green: 0.14, blue: 0.16)

    private static let darkCasing = RGB(red: 0.1, green: 0.1, blue: 0.12)

    /// How to draw a ride on map tiles. The line keeps the route's own colour,
    /// so it matches the badge. The edge around it normally blends with the
    /// tiles and only separates the line from roads; when the colour itself
    /// would be lost on the tiles (dark blue at night, yellow by day) the edge
    /// takes the opposite tone, so the line still reads. A route without a
    /// valid colour is drawn in blue.
    static func mapLine(colorHex: String?, onDarkMap: Bool) -> MapLinePalette {
        let fallback = onDarkMap ? RGB(red: 0.35, green: 0.68, blue: 1) : RGB(red: 0, green: 0.38, blue: 0.85)
        let line = RGB(hex: colorHex) ?? fallback
        let shows = line.contrast(with: onDarkMap ? darkMapTile : lightMapTile) >= minimumContrast
        let blending = onDarkMap ? darkCasing : RGB.white
        let opposite = onDarkMap ? RGB.white : darkCasing
        return MapLinePalette(line: line, casing: shows ? blending : opposite)
    }

    /// How to draw the way a vehicle has still to come before the user
    /// boards: grey, so it reads as not part of the journey, with the edge
    /// that separates it from roads.
    static func mapApproach(onDarkMap: Bool) -> MapLinePalette {
        onDarkMap
            ? MapLinePalette(line: RGB(red: 0.62, green: 0.62, blue: 0.65), casing: darkCasing)
            : MapLinePalette(line: RGB(red: 0.5, green: 0.5, blue: 0.53), casing: .white)
    }

    /// The colour of a walk's dotted line on map tiles.
    static func mapWalk(onDarkMap: Bool) -> RGB {
        onDarkMap ? RGB(red: 0.88, green: 0.88, blue: 0.9) : RGB(red: 0.25, green: 0.25, blue: 0.28)
    }
}
