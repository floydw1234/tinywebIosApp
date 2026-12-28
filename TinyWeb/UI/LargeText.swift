import SwiftUI

// MARK: - Rows that stay inside the screen at every text size

/// The sums behind the rows below, kept apart from the views so
/// they can be tested.
enum LargeText {
    /// Which items share a line when a line is at most `available`
    /// wide. An item wider than that gets a line of its own.
    static func lines(widths: [CGFloat], spacing: CGFloat, available: CGFloat) -> [Range<Int>] {
        var lines: [Range<Int>] = []
        var start = 0
        var used: CGFloat = 0
        for (index, width) in widths.enumerated() {
            // Half a point of slack: sizes come back rounded.
            if index > start, used + spacing + width > available + 0.5 {
                lines.append(start..<index)
                start = index
                used = width
            } else {
                used += (index > start ? spacing : 0) + width
            }
        }
        if start < widths.count { lines.append(start..<widths.count) }
        return lines
    }

    /// Whether words stay beside their buttons: they fit on one line
    /// there, or still get a fair share of the row to wrap in.
    static func staysBeside(words: CGFloat, controls: CGFloat, spacing: CGFloat,
                            available: CGFloat, share: CGFloat) -> Bool {
        available - spacing - controls + 0.5 >= min(words, available * share)
    }

    /// The share of a row that words need before they wrap inside a
    /// word. Large letters need more of it.
    static func wordsShare(at size: DynamicTypeSize) -> CGFloat {
        size.isAccessibilitySize ? 0.6 : 1.0 / 3.0
    }

    /// Columns for a shelf that has three at the usual text size.
    static func shelfColumns(at size: DynamicTypeSize) -> Int {
        if size >= .accessibility3 { return 1 }
        return size >= .xxLarge ? 2 : 3
    }

    /// Words over a video grow too, but share the screen with the
    /// controls, and there is less of it when the phone lies on its side.
    static func playerWords(at size: DynamicTypeSize, isShort: Bool) -> DynamicTypeSize {
        min(size, isShort ? .xxxLarge : .accessibility3)
    }

    /// How far the player's buttons grow.
    static let playerControls = DynamicTypeSize.accessibility1
    /// How far a symbol or letter grows inside a shape of fixed size.
    static let insideFixedShape = DynamicTypeSize.xxLarge
}

/// A row that goes on to a next line when its items don't fit.
struct WrappingRow: Layout {
    /// `.center` centres each line; anything else starts at the left.
    var alignment: HorizontalAlignment = .leading
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let available = proposal.width ?? .infinity
        return arrange(measure(subviews, available: available), available: available).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = measure(subviews, available: bounds.width)
        let origins = arrange(sizes, available: bounds.width).origins
        for (index, subview) in subviews.enumerated() {
            subview.place(
                at: CGPoint(x: bounds.minX + origins[index].x, y: bounds.minY + origins[index].y),
                anchor: .topLeading, proposal: ProposedViewSize(sizes[index]))
        }
    }

    private func measure(_ subviews: Subviews, available: CGFloat) -> [CGSize] {
        subviews.map { subview in
            let ideal = subview.sizeThatFits(.unspecified)
            guard ideal.width > available else { return ideal }
            return subview.sizeThatFits(ProposedViewSize(width: available, height: nil))
        }
    }

    /// Where each item goes, from the row's own top left corner.
    func arrange(_ sizes: [CGSize], available: CGFloat) -> (size: CGSize, origins: [CGPoint]) {
        let lines = LargeText.lines(widths: sizes.map(\.width), spacing: spacing, available: available)
        let lineWidths = lines.map { line in
            sizes[line].reduce(0) { $0 + $1.width } + spacing * CGFloat(line.count - 1)
        }
        let width = lineWidths.max() ?? 0
        var origins: [CGPoint] = []
        var y: CGFloat = 0
        for (index, line) in lines.enumerated() {
            let height = sizes[line].map(\.height).max() ?? 0
            var x = alignment == .center ? (width - lineWidths[index]) / 2 : 0
            for size in sizes[line] {
                origins.append(CGPoint(x: x, y: y + (height - size.height) / 2))
                x += size.width + spacing
            }
            y += height + (index + 1 < lines.count ? lineSpacing : 0)
        }
        return (CGSize(width: width, height: y), origins)
    }
}

/// Words with their buttons at the end of the row, or under the words
/// when that would leave them too little room. The first view is the
/// words, every other view a control. It fills the width by itself, so
/// it takes no `Spacer`.
struct WordsRow<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    private let alignment: VerticalAlignment
    private let spacing: CGFloat
    private let content: Content

    init(alignment: VerticalAlignment = .center, spacing: CGFloat = 8,
         @ViewBuilder content: () -> Content) {
        self.alignment = alignment
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        WordsRowLayout(isTopAligned: alignment == .top, spacing: spacing,
                       share: LargeText.wordsShare(at: typeSize)) { content }
    }
}

private struct WordsRowLayout: Layout {
    var isTopAligned: Bool
    var spacing: CGFloat
    var share: CGFloat

    private struct Plan {
        var words: CGSize
        var controls: [CGSize]
        var controlsWidth: CGFloat
        var isBeside: Bool
    }

    private var below: WrappingRow { WrappingRow(spacing: spacing) }

    private func makePlan(_ subviews: Subviews, available: CGFloat) -> Plan? {
        guard let words = subviews.first else { return nil }
        var controls = subviews.dropFirst().map { $0.sizeThatFits(.unspecified) }
        guard !controls.isEmpty else {
            return Plan(words: size(of: words, within: available), controls: [], controlsWidth: 0, isBeside: true)
        }
        let width = controls.reduce(0) { $0 + $1.width } + spacing * CGFloat(controls.count - 1)
        if LargeText.staysBeside(words: words.sizeThatFits(.unspecified).width, controls: width,
                                 spacing: spacing, available: available, share: share) {
            return Plan(words: size(of: words, within: available - spacing - width),
                        controls: controls, controlsWidth: width, isBeside: true)
        }
        for (index, subview) in subviews.dropFirst().enumerated() where controls[index].width > available {
            controls[index] = size(of: subview, within: available)
        }
        return Plan(words: size(of: words, within: available), controls: controls, controlsWidth: width, isBeside: false)
    }

    private func size(of subview: LayoutSubview, within width: CGFloat) -> CGSize {
        subview.sizeThatFits(ProposedViewSize(width: width.isFinite ? max(width, 0) : nil, height: nil))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let available = proposal.width ?? .infinity
        guard let plan = makePlan(subviews, available: available) else { return .zero }
        if plan.isBeside {
            let height = max(plan.words.height, plan.controls.map(\.height).max() ?? 0)
            let gap = plan.controls.isEmpty ? 0 : spacing
            return CGSize(width: available.isFinite ? available : plan.words.width + gap + plan.controlsWidth,
                          height: height)
        }
        return CGSize(width: available,
                      height: plan.words.height + 8 + below.arrange(plan.controls, available: available).size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let words = subviews.first, let plan = makePlan(subviews, available: bounds.width) else { return }
        func top(_ size: CGSize) -> CGFloat {
            plan.isBeside && !isTopAligned ? bounds.minY + (bounds.height - size.height) / 2 : bounds.minY
        }
        words.place(at: CGPoint(x: bounds.minX, y: top(plan.words)), anchor: .topLeading,
                    proposal: ProposedViewSize(plan.words))
        let origins: [CGPoint]
        if plan.isBeside {
            var x = bounds.maxX - plan.controlsWidth
            origins = plan.controls.map { size in
                defer { x += size.width + spacing }
                return CGPoint(x: x, y: top(size))
            }
        } else {
            let y = bounds.minY + plan.words.height + 8
            origins = below.arrange(plan.controls, available: bounds.width).origins.map {
                CGPoint(x: bounds.minX + $0.x, y: y + $0.y)
            }
        }
        for (index, subview) in subviews.dropFirst().enumerated() {
            subview.place(at: origins[index], anchor: .topLeading, proposal: ProposedViewSize(plan.controls[index]))
        }
    }
}

/// A label with its value at the other end of the row, or under it at
/// large text.
struct DetailRow: View {
    let label: String
    let value: String
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.subheadline).foregroundStyle(.secondary)
                Text(value).font(.subheadline)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(alignment: .top) {
                Text(label).font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Text(value).font(.subheadline).multilineTextAlignment(.trailing)
            }
        }
    }
}
