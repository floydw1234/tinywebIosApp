import SwiftUI
import XCTest
@testable import TinyWeb

/// Rows must stay inside the screen at every text size: the sums
/// behind them, and real rows measured at each size.
final class LargeTextTests: XCTestCase {

    // MARK: Which items share a line

    func testItemsShareALineWhileTheyFit() {
        XCTAssertEqual(LargeText.lines(widths: [40, 40, 40], spacing: 10, available: 140), [0..<3])
        XCTAssertEqual(LargeText.lines(widths: [40, 40, 40], spacing: 10, available: 139), [0..<2, 2..<3])
        XCTAssertEqual(LargeText.lines(widths: [40, 40, 40], spacing: 10, available: .infinity), [0..<3])
        XCTAssertEqual(LargeText.lines(widths: [], spacing: 10, available: 100), [])
    }

    func testAnItemWiderThanTheRowGetsItsOwnLine() {
        XCTAssertEqual(LargeText.lines(widths: [30, 200, 30], spacing: 10, available: 100), [0..<1, 1..<2, 2..<3])
        XCTAssertEqual(LargeText.lines(widths: [200], spacing: 10, available: 0), [0..<1])
    }

    func testARowMeasuredByItsOwnWidthKeepsItsLines() {
        let widths: [CGFloat] = [33.3, 33.3, 33.4]
        let width = widths.reduce(0, +) + 2 * 7.7
        XCTAssertEqual(LargeText.lines(widths: widths, spacing: 7.7, available: width.rounded(.down) + 0.33), [0..<3])
    }

    // MARK: Where the items go

    func testLinesAreStackedAndCentred() {
        let sizes = [CGSize(width: 60, height: 20), CGSize(width: 30, height: 40), CGSize(width: 50, height: 20)]
        let row = WrappingRow(alignment: .center, spacing: 10, lineSpacing: 5).arrange(sizes, available: 100)
        XCTAssertEqual(row.size, CGSize(width: 100, height: 65))
        XCTAssertEqual(row.origins, [CGPoint(x: 0, y: 10), CGPoint(x: 70, y: 0), CGPoint(x: 25, y: 45)])
        let leading = WrappingRow(spacing: 10, lineSpacing: 5).arrange(sizes, available: 100)
        XCTAssertEqual(leading.origins[2], CGPoint(x: 0, y: 45))
    }

    // MARK: Words and their buttons

    func testWordsStayBesideTheirButtonsWithRoomEnough() {
        // On one line.
        XCTAssertTrue(LargeText.staysBeside(words: 80, controls: 200, spacing: 10, available: 300, share: 0.6))
        // Wrapped, with a fair share of the row.
        XCTAssertTrue(LargeText.staysBeside(words: 400, controls: 100, spacing: 10, available: 300, share: 0.6))
        // Squeezed: the buttons go under them.
        XCTAssertFalse(LargeText.staysBeside(words: 400, controls: 200, spacing: 10, available: 300, share: 0.6))
        XCTAssertFalse(LargeText.staysBeside(words: 10, controls: 400, spacing: 10, available: 300, share: 0.6))
    }

    // MARK: Sizes

    func testShelfColumns() {
        XCTAssertEqual(LargeText.shelfColumns(at: .large), 3)
        XCTAssertEqual(LargeText.shelfColumns(at: .xxxLarge), 2)
        XCTAssertEqual(LargeText.shelfColumns(at: .accessibility1), 2)
        XCTAssertEqual(LargeText.shelfColumns(at: .accessibility5), 1)
    }

    func testPlayerWordsGrowUpToALimit() {
        XCTAssertEqual(LargeText.playerWords(at: .large, isShort: false), .large)
        XCTAssertEqual(LargeText.playerWords(at: .accessibility1, isShort: false), .accessibility1)
        XCTAssertEqual(LargeText.playerWords(at: .accessibility5, isShort: false), .accessibility3)
        XCTAssertEqual(LargeText.playerWords(at: .accessibility5, isShort: true), .xxxLarge)
    }

    // MARK: Real rows

    @MainActor
    func testRowsNeverGetWiderThanTheScreen() {
        for size in DynamicTypeSize.allCases {
            for width: CGFloat in [292, 347, 362] {
                let words = WordsRow {
                    Text("Standing by — Dog Eats Burrito finished").font(.subheadline).bold()
                    Button("Take the remote") {}.buttonStyle(.glass)
                    Button { } label: { Image(systemName: "ellipsis.circle").font(.title3) }
                }
                let buttons = WrappingRow(spacing: 18) {
                    ForEach(["gobackward.10", "play.fill", "goforward.30", "captions.bubble",
                             "speaker.wave.2", "rectangle.stack", "ellipsis.circle"], id: \.self) { name in
                        Button { } label: { Image(systemName: name).font(.title2) }
                    }
                }
                for row in [AnyView(words), AnyView(buttons)] {
                    let host = UIHostingController(rootView: row.dynamicTypeSize(size))
                    let measured = host.sizeThatFits(in: CGSize(width: width, height: 10_000))
                    XCTAssertLessThanOrEqual(measured.width, width + 1, "\(size) in \(width)")
                    XCTAssertGreaterThan(measured.height, 10)
                }
            }
        }
    }
}
