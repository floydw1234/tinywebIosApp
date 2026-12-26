import SwiftUI
import XCTest
@testable import TinyWeb

/// The three boxes for an invite's words, driven through the real text
/// fields in a window.
@MainActor
final class InviteWordBoxesTests: XCTestCase {
    private var boxes = InviteWordBoxes()
    private var coordinator: InviteWordsField.Coordinator!
    private var window: UIWindow!

    override func setUp() async throws {
        boxes = InviteWordBoxes()
        coordinator = .init(
            boxes: Binding(get: { self.boxes }, set: { self.boxes = $0 }), focusRequest: 0)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        for field in coordinator.fields { window.rootViewController?.view.addSubview(field) }
        coordinator.fields[0].becomeFirstResponder()
    }

    override func tearDown() async throws {
        window.isHidden = true
        window = nil
        coordinator = nil
    }

    private var cursor: Int? { coordinator.fields.firstIndex { $0.isFirstResponder } }

    /// What the keyboard does: asks first, then changes the text.
    private func type(_ text: String) {
        for character in text { put(String(character)) }
    }

    private func put(_ text: String) {
        guard let cursor else { return XCTFail("No box has the cursor") }
        let field = coordinator.fields[cursor]
        let end = NSRange(location: (field.text ?? "").utf16.count, length: 0)
        if coordinator.textField(field, shouldChangeCharactersIn: end, replacementString: text) {
            field.text = (field.text ?? "") + text
            field.sendActions(for: .editingChanged)
        }
    }

    func testSpaceAndCommaMoveOnAndTheLastClosesTheKeyboard() {
        type("apple ")
        XCTAssertEqual(cursor, 1)
        type("river,")
        XCTAssertEqual(cursor, 2)
        XCTAssertFalse(boxes.isComplete)
        type("stone ")
        XCTAssertNil(cursor)
        XCTAssertEqual(boxes.words, ["apple", "river", "stone"])
        XCTAssertTrue(boxes.isComplete)
    }

    func testNextMovesOnAndTheLastClosesTheKeyboard() {
        for box in 0..<3 {
            XCTAssertEqual(cursor, box)
            type("word")
            XCTAssertFalse(coordinator.textFieldShouldReturn(coordinator.fields[box]))
        }
        XCTAssertNil(cursor)
    }

    func testSpaceInAnEmptyBoxStays() {
        type(" ")
        XCTAssertEqual(cursor, 0)
        XCTAssertEqual(boxes.words, ["", "", ""])
    }

    func testPastingAllThreeSpreadsThemFromAnyBox() {
        for box in 0..<3 {
            boxes = InviteWordBoxes(words: ["old", "", ""])
            coordinator.show(boxes)
            coordinator.fields[box].becomeFirstResponder()
            put(" Apple, RIVER\nstone ")
            XCTAssertEqual(boxes.words, ["apple", "river", "stone"])
            XCTAssertEqual(coordinator.fields.map(\.text), ["apple", "river", "stone"])
            XCTAssertNil(cursor)
        }
    }

    func testPastingTwoFillsTwoAndGoesToTheEmptyOne() {
        put("apple river")
        XCTAssertEqual(boxes.words, ["apple", "river", ""])
        XCTAssertEqual(cursor, 2)
    }

    func testPastingOneWordWithASpaceFillsItsBox() {
        put("apple ")
        XCTAssertEqual(boxes.words, ["apple", "", ""])
        XCTAssertEqual(cursor, 1)
    }

    func testSpaceInsideAWordDoesNotCutIt() {
        var typed = InviteWordBoxes(words: ["apple", "river", ""])
        let middle = typed.words[0].index(typed.words[0].startIndex, offsetBy: 2)
        XCTAssertEqual(typed.insert(" ", in: middle..<middle, of: 0), .box(1))
        XCTAssertEqual(typed.words, ["apple", "river", ""])
    }

    func testTextThatArrivesUnaskedIsSpreadToo() {
        coordinator.fields[0].insertText("apple ")
        XCTAssertEqual(coordinator.fields[0].text, "apple")
        XCTAssertEqual(cursor, 1)
        coordinator.fields[1].insertText("river stone")
        XCTAssertEqual(boxes.words, ["apple", "river", "stone"])
        XCTAssertNil(cursor)
    }

    func testDeleteGoesBackOnlyFromAnEmptyBox() {
        type("apple r")
        XCTAssertEqual(cursor, 1)
        coordinator.fields[1].deleteBackward()
        XCTAssertEqual(cursor, 1)
        XCTAssertEqual(coordinator.fields[1].text, "")
        coordinator.fields[1].deleteBackward()
        XCTAssertEqual(cursor, 0)
        XCTAssertEqual(coordinator.fields[0].text, "apple")
        for _ in 0..<6 { coordinator.fields[0].deleteBackward() }
        XCTAssertEqual(cursor, 0)
    }
}
