import SwiftUI
import UIKit

/// The three words as typed, one to a box, and where the cursor goes
/// next.
struct InviteWordBoxes: Equatable {
    static let count = 3

    enum Cursor: Equatable { case stay, box(Int), done }

    var words = Array(repeating: "", count: count)

    var isComplete: Bool { words.allSatisfy { !$0.isEmpty } }

    /// `inserted` replaces `range` in a box. Nil means it was plain
    /// typing or deleting, which the text field does itself.
    mutating func insert(_ inserted: String, in range: Range<String.Index>, of box: Int) -> Cursor? {
        guard inserted.contains(where: { !$0.isLetter }) else { return nil }
        let pasted = RemoteInviteWords.split(inserted)
        // A space or comma ends the word; it never cuts one in two.
        guard !pasted.isEmpty else {
            return words[box].isEmpty ? .stay : after(box)
        }
        // A whole invite replaces whatever was there.
        if pasted.count >= Self.count {
            words = Array(pasted.prefix(Self.count))
            return .done
        }
        let parts = RemoteInviteWords.split(words[box].replacingCharacters(in: range, with: inserted))
        if parts.count >= Self.count {
            words = Array(parts.prefix(Self.count))
            return .done
        }
        let start = min(box, Self.count - parts.count)
        for (offset, part) in parts.enumerated() { words[start + offset] = part }
        if let empty = words.firstIndex(of: "") { return .box(empty) }
        return .done
    }

    func after(_ box: Int) -> Cursor {
        box + 1 < Self.count ? .box(box + 1) : .done
    }
}

/// Three boxes in a row, or one above the other when the text is very
/// large. UIKit's fields, because SwiftUI's don't say when delete is
/// pressed in an empty one.
struct InviteWordsField: UIViewRepresentable {
    @Binding var boxes: InviteWordBoxes
    /// Goes up by one each time the first box should take the cursor.
    var focusRequest: Int
    @Environment(\.dynamicTypeSize) private var typeSize

    func makeCoordinator() -> Coordinator { Coordinator(boxes: $boxes, focusRequest: focusRequest) }

    func makeUIView(context: Context) -> UIStackView {
        let stack = UIStackView(arrangedSubviews: context.coordinator.fields)
        stack.spacing = 8
        stack.distribution = .fillEqually
        return stack
    }

    func updateUIView(_ stack: UIStackView, context: Context) {
        stack.axis = typeSize.isAccessibilitySize ? .vertical : .horizontal
        let coordinator = context.coordinator
        coordinator.boxes = $boxes
        coordinator.show(boxes)
        if coordinator.focusRequest != focusRequest {
            coordinator.focusRequest = focusRequest
            coordinator.fields[0].becomeFirstResponder()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIStackView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        let fitting = uiView.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        return CGSize(width: width, height: fitting.height)
    }

    @MainActor
    final class Coordinator: NSObject, UITextFieldDelegate {
        var boxes: Binding<InviteWordBoxes>
        var focusRequest: Int
        let fields: [InviteWordTextField]

        init(boxes: Binding<InviteWordBoxes>, focusRequest: Int) {
            self.boxes = boxes
            self.focusRequest = focusRequest
            fields = (0..<InviteWordBoxes.count).map { InviteWordTextField(box: $0) }
            super.init()
            for field in fields {
                field.delegate = self
                field.addTarget(self, action: #selector(typed), for: .editingChanged)
                field.onDeleteWhenEmpty = { [weak self] in self?.goBack(from: field.tag) }
            }
        }

        func show(_ boxes: InviteWordBoxes) {
            for (field, word) in zip(fields, boxes.words) where field.text != word {
                field.text = word
            }
        }

        func move(_ cursor: InviteWordBoxes.Cursor, from box: Int) {
            switch cursor {
            case .stay: break
            case .box(let next): fields[next].becomeFirstResponder()
            case .done: fields[box].resignFirstResponder()
            }
        }

        private func goBack(from box: Int) {
            guard box > 0 else { return }
            fields[box - 1].becomeFirstResponder()
        }

        @objc private func typed(_ field: UITextField) {
            let text = field.text ?? ""
            var next = boxes.wrappedValue
            // Text can arrive without the question below being asked.
            next.words[field.tag] = ""
            let whole = next.words[field.tag].startIndex..<next.words[field.tag].endIndex
            if let cursor = next.insert(text, in: whole, of: field.tag) {
                boxes.wrappedValue = next
                show(next)
                move(cursor, from: field.tag)
            } else {
                boxes.wrappedValue.words[field.tag] = text
            }
        }

        func textField(_ field: UITextField, shouldChangeCharactersIn range: NSRange,
                       replacementString string: String) -> Bool {
            var next = InviteWordBoxes(words: fields.map { $0.text ?? "" })
            guard let swiftRange = Range(range, in: next.words[field.tag]),
                  let cursor = next.insert(string, in: swiftRange, of: field.tag) else { return true }
            show(next)
            boxes.wrappedValue = next
            move(cursor, from: field.tag)
            return false
        }

        func textFieldShouldReturn(_ field: UITextField) -> Bool {
            move(boxes.wrappedValue.after(field.tag), from: field.tag)
            return false
        }
    }
}

final class InviteWordTextField: UITextField {
    var onDeleteWhenEmpty: (() -> Void)?

    init(box: Int) {
        super.init(frame: .zero)
        tag = box
        placeholder = "Word \(box + 1)"
        accessibilityLabel = "Word \(box + 1) of \(InviteWordBoxes.count)"
        accessibilityIdentifier = "invite-word-\(box + 1)"
        font = .preferredFont(forTextStyle: .body)
        adjustsFontForContentSizeCategory = true
        adjustsFontSizeToFitWidth = true
        minimumFontSize = 11
        autocapitalizationType = .none
        autocorrectionType = .no
        spellCheckingType = .no
        inlinePredictionType = .no
        smartInsertDeleteType = .no
        keyboardType = .asciiCapable
        returnKeyType = box + 1 < InviteWordBoxes.count ? .next : .done
        backgroundColor = .tertiarySystemFill
        layer.cornerRadius = 10
        layer.cornerCurve = .continuous
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Made in code only") }

    override func deleteBackward() {
        let wasEmpty = (text ?? "").isEmpty
        super.deleteBackward()
        if wasEmpty { onDeleteWhenEmpty?() }
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: max(44, super.intrinsicContentSize.height + 20))
    }
    override func textRect(forBounds bounds: CGRect) -> CGRect { bounds.insetBy(dx: 8, dy: 0) }
    override func editingRect(forBounds bounds: CGRect) -> CGRect { bounds.insetBy(dx: 8, dy: 0) }
}
