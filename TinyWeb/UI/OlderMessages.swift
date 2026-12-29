import SwiftUI
import UIKit

/// On top of a chat that goes on further back.
struct OlderMessagesRow: View {
    let load: OlderMessagesLoad
    let tryAgain: () -> Void

    var body: some View {
        Group {
            if load == .failed {
                Button("Couldn't load older messages. Try again", action: tryAgain)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
            } else {
                ProgressView().accessibilityLabel("Loading older messages")
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44)
    }
}

/// Where a chat is scrolled to, as far as reading further back goes.
private struct ChatEnds: Equatable {
    var nearTop: Bool
    var atBottom: Bool
}

private struct ReadsOlderMessages: ViewModifier {
    /// Where the next page begins; empty at the chat's beginning.
    let older: String
    let load: () async -> Void
    @State private var nearTop = false
    /// A chat opens at its newest message. Until it has been there, being
    /// near the top only means that it is not laid out yet.
    @State private var hasOpened = false

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: ChatEnds.self) { geometry in
                ChatEnds(
                    // Early enough that the page is there before the top is.
                    nearTop: geometry.contentOffset.y < geometry.containerSize.height * 1.5,
                    atBottom: geometry.contentOffset.y + geometry.containerSize.height
                        >= geometry.contentSize.height - 60)
            } action: { _, ends in
                if ends.atBottom { hasOpened = true }
                nearTop = ends.nearTop
                loadIfNear()
            }
            .onChange(of: older) { _, _ in loadIfNear() }
    }

    private func loadIfNear() {
        guard nearTop, hasOpened, !older.isEmpty else { return }
        Task { await load() }
    }
}

extension View {
    /// Reads the page before the ones in this scroll view when its top
    /// comes near, and again as long as it still is.
    func readsOlderMessages(from older: String, load: @escaping () async -> Void) -> some View {
        modifier(ReadsOlderMessages(older: older, load: load))
    }
}

/// Behind the messages of a chat: keeps what is on screen where it is when
/// older ones are put on top. The scroll view counts from the top, so by
/// itself it would show the new page instead. What stays the same is how
/// far it is to the end, whatever size the text has.
struct ChatPlaceKeeper: UIViewRepresentable {
    let rowsOnTop: Int

    func makeUIView(context: Context) -> ChatPlaceKeeperView {
        let view = ChatPlaceKeeperView()
        view.isUserInteractionEnabled = false
        view.rowsOnTop = rowsOnTop
        return view
    }

    func updateUIView(_ view: ChatPlaceKeeperView, context: Context) {
        view.rowsOnTop = rowsOnTop
    }
}

final class ChatPlaceKeeperView: UIView {
    private weak var scrollView: UIScrollView?
    private var sizeWatch: NSKeyValueObservation?
    /// The news that rows came on top, and the scroll view's new size,
    /// come one after the other in either order: whichever is first
    /// leaves how far it was to the end.
    private var rowsAreComing: CGFloat?
    private var hasJustGrown: CGFloat?

    var rowsOnTop = 0 {
        didSet {
            guard rowsOnTop > oldValue, let scrollView else { return }
            if let distance = hasJustGrown {
                hasJustGrown = nil
                keep(distance, in: scrollView)
            } else {
                rowsAreComing = scrollView.contentSize.height - scrollView.contentOffset.y
            }
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        var above = superview
        while let view = above, !(view is UIScrollView) { above = view.superview }
        guard let found = above as? UIScrollView, found !== scrollView else { return }
        scrollView = found
        sizeWatch = found.observe(\.contentSize, options: [.old, .new]) { [weak self] scrollView, change in
            guard let old = change.oldValue, let new = change.newValue,
                  // The first layout is not older messages coming in.
                  old.height > 0, new.height > old.height else { return }
            MainActor.assumeIsolated { self?.grew(from: old.height, in: scrollView) }
        }
    }

    private func grew(from oldHeight: CGFloat, in scrollView: UIScrollView) {
        if let distance = rowsAreComing {
            rowsAreComing = nil
            keep(distance, in: scrollView)
        } else {
            hasJustGrown = oldHeight - scrollView.contentOffset.y
            DispatchQueue.main.async { [weak self] in self?.hasJustGrown = nil }
        }
    }

    private func keep(_ distance: CGFloat, in scrollView: UIScrollView) {
        let place = scrollView.contentSize.height - distance
        // Moved as it is, without an animation: a flick goes on.
        if abs(scrollView.contentOffset.y - place) > 0.5 { scrollView.contentOffset.y = place }
    }
}
