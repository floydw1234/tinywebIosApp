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
            if let warning = model.warningMessage ?? model.configWarning {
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

/// One chat bubble (mine right, theirs left).
struct MessageBubble: View {
    let text: String?
    let errorText: String?
    let isMine: Bool
    let timeLabel: String

    var body: some View {
        HStack {
            if isMine { Spacer(minLength: 48) }
            VStack(alignment: isMine ? .trailing : .leading, spacing: 4) {
                if let text {
                    Text(text)
                } else {
                    Text(errorText.map { "Could not decrypt: \($0)" } ?? "Could not decrypt this message.")
                        .italic()
                        .foregroundStyle(.secondary)
                }
                Text(timeLabel).font(.caption2).foregroundStyle(.secondary)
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

/// Pinned glass compose bar (used via safeAreaInset).
struct ComposeBar: View {
    @Binding var draft: String
    var onSend: () -> Void

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                TextField("Message", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .glassEffect(.regular, in: Capsule())
                Button(action: onSend) {
                    Image(systemName: "arrow.up.circle.fill").font(.title2)
                }
                .buttonStyle(.glassProminent)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }
}
