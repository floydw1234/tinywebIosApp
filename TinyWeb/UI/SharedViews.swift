import SwiftUI

/// Subtle built-in gradient background (no image assets).
struct AppBackground: View {
    var body: some View {
        LinearGradient(
            colors: [Color.indigo.opacity(0.25), Color.teal.opacity(0.15), Color.clear],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
        .ignoresSafeArea()
    }
}

/// Error/warning banner shown by every screen.
struct ErrorBanner: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 8) {
            if let error = model.errorMessage {
                banner(text: error, systemImage: "exclamationmark.triangle.fill",
                       tint: .red, dismiss: { model.dismissError() })
            }
            if let away = model.boxAway, away != model.errorMessage {
                banner(text: away, systemImage: "exclamationmark.triangle.fill",
                       tint: .red, dismiss: { model.dismissBoxAway() })
            }
            // The one about the box says it all while it stands there.
            if let warning = model.warningMessage ?? (model.boxAway == nil ? model.configWarning : nil) {
                banner(text: warning, systemImage: "exclamationmark.circle.fill",
                       tint: .orange, dismiss: { model.dismissWarning() })
            }
        }
        .padding(.horizontal)
    }

    private func banner(text: String, systemImage: String, tint: Color,
                        dismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: systemImage).foregroundStyle(tint)
            Text(text).font(.footnote)
            Spacer()
            Button(action: dismiss) {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }
}

/// Glass card surface for status / summary blocks.
struct GlassCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24))
    }
}

/// One chat bubble (mine right, theirs left), with an optional
/// quoted reply preview above it and reaction badges below it.
struct MessageBubble: View {
    let text: String?
    let errorText: String?
    let isMine: Bool
    let timeLabel: String
    var quotedText: String? = nil
    var badges: [ReactionBadge] = []
    var showsTime: Bool = true
    var onTapQuoted: (() -> Void)? = nil
    var onBadgeTap: ((String) -> Void)? = nil

    var body: some View {
        HStack {
            if isMine { Spacer(minLength: 48) }
            VStack(alignment: isMine ? .trailing : .leading, spacing: 4) {
                if let quotedText {
                    Button {
                        onTapQuoted?()
                    } label: {
                        Text(quotedText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                }
                if let text {
                    Text(text)
                } else {
                    Text(errorText.map { "Could not decrypt: \($0)" } ?? "Could not decrypt this message.")
                        .italic()
                        .foregroundStyle(.secondary)
                }
                if showsTime {
                    Text(timeLabel).font(.caption2).foregroundStyle(.secondary)
                }
                if !badges.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(badges, id: \.emoji) { badge in
                            Button {
                                onBadgeTap?(badge.emoji)
                            } label: {
                                Text(badge.count > 1 ? "\(badge.emoji) \(badge.count)" : badge.emoji)
                                    .font(.caption)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(
                                        badge.includesMine ? Color.blue.opacity(0.3) : Color.secondary.opacity(0.2),
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(badge.emoji) reaction, \(badge.count)")
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .glassEffect(
                .regular.tint(isMine ? Color.blue.opacity(0.35) : Color.clear),
                in: RoundedRectangle(cornerRadius: 18)
            )
            if !isMine { Spacer(minLength: 48) }
        }
    }
}

/// "Delivered" or "Not Delivered" under a message of one's own.
struct SendStatusLabel: View {
    let status: SendStatus
    var onTryAgain: () -> Void
    @State private var asking = false

    var body: some View {
        switch status {
        case .sending:
            EmptyView()
        case .delivered:
            Text("Delivered").font(.caption2).foregroundStyle(.secondary)
        case .notDelivered(let reason):
            Button { asking = true } label: {
                Label("Not Delivered", systemImage: "exclamationmark.circle.fill")
                    .font(.caption).foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .alert("Not Delivered", isPresented: $asking) {
                Button("Try Again", action: onTryAgain)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(reason)
            }
        }
    }
}

/// Pinned glass compose bar (used via safeAreaInset). In reply
/// mode it shows the quoted preview with a cancel option.
struct ComposeBar: View {
    @Binding var draft: String
    var replyPreview: String? = nil
    var onCancelReply: (() -> Void)? = nil
    /// Takes the words and empties the draft.
    var onSend: () -> Void

    private var isEmpty: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(spacing: 6) {
            if let replyPreview {
                HStack(spacing: 8) {
                    Image(systemName: "arrowshape.turn.up.left")
                    Text(replyPreview).font(.caption).lineLimit(2)
                    Spacer()
                    Button {
                        onCancelReply?()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Cancel reply")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12))
            }
            GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                TextField("Message", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .glassEffect(.regular, in: Capsule())
                Button {
                    // A second tap can come before the button is grey.
                    if !isEmpty { onSend() }
                } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.title2)
                }
                .buttonStyle(.glassProminent)
                .disabled(isEmpty)
                .accessibilityLabel("Send")
            }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }
}
