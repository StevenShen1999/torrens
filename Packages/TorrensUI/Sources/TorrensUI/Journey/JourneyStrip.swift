import SwiftUI
import TorrensCore

/// A journey's rides as route badges in order, with a walking figure or a
/// change mark between them. Wraps onto more lines when it runs out of width.
struct JourneyStrip: View {
    let steps: [JourneyStep]

    var body: some View {
        FlowLayout(spacing: 6, lineSpacing: 6) {
            ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                switch step {
                case .ride(let route):
                    RouteBadge(route: route)
                case .walk:
                    Image(.walk)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                case .change:
                    Image(.change)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(steps.map(\.spoken).joined(separator: ", then "))
    }
}

/// Lays views out left to right and starts a new line when the next one does
/// not fit. Views on a line are centred on each other.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    private struct Line {
        var items: [(index: Int, size: CGSize, x: CGFloat)] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func lines(for subviews: Subviews, width: CGFloat) -> [Line] {
        var lines: [Line] = [Line()]
        for (index, subview) in subviews.enumerated() {
            // A view wider than the whole line is squeezed into it.
            var size = subview.sizeThatFits(.unspecified)
            if size.width > width { size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
            var line = lines[lines.count - 1]
            if !line.items.isEmpty && line.width + spacing + size.width > width {
                lines.append(Line())
                line = Line()
            }
            let x = line.items.isEmpty ? 0 : line.width + spacing
            line.items.append((index, size, x))
            line.width = x + size.width
            line.height = max(line.height, size.height)
            lines[lines.count - 1] = line
        }
        return lines.filter { !$0.items.isEmpty }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let lines = lines(for: subviews, width: proposal.width ?? .infinity)
        let height = lines.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(lines.count - 1, 0))
        return CGSize(width: lines.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for line in lines(for: subviews, width: bounds.width) {
            for item in line.items {
                subviews[item.index].place(
                    at: CGPoint(x: bounds.minX + item.x, y: y + (line.height - item.size.height) / 2),
                    proposal: ProposedViewSize(item.size))
            }
            y += line.height + lineSpacing
        }
    }
}
