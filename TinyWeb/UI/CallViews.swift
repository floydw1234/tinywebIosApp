import SwiftUI
import WebRTC

/// Active call presentation state (one call at a time).
public enum CallPhase: Equatable {
    case idle
    case outgoing(callId: String, partnerHex: String, media: CallMedia)
    case incoming(callId: String, partnerHex: String, media: CallMedia)
    case connecting(callId: String, partnerHex: String, media: CallMedia)
    case inCall(callId: String, partnerHex: String, media: CallMedia)

    public var partnerHex: String? {
        switch self {
        case .idle: return nil
        case .outgoing(_, let p, _), .incoming(_, let p, _),
             .connecting(_, let p, _), .inCall(_, let p, _): return p
        }
    }

    public var media: CallMedia? {
        switch self {
        case .idle: return nil
        case .outgoing(_, _, let m), .incoming(_, _, let m),
             .connecting(_, _, let m), .inCall(_, _, let m): return m
        }
    }

    public var isActive: Bool { self != .idle }
}

/// One WebRTC video track in SwiftUI (metal view; preview too).
struct RTCVideoViewWrapper: UIViewRepresentable {
    let track: RTCVideoTrack?

    func makeUIView(context: Context) -> RTCMTLVideoView {
        let view = RTCMTLVideoView()
        view.videoContentMode = .scaleAspectFill
        track?.add(view)
        return view
    }

    func updateUIView(_ view: RTCMTLVideoView, context: Context) {
        track?.add(view)
    }
}

/// Full-screen call surface over the House: outgoing ringing,
/// incoming ringing, connecting, and in-call. Ending returns to
/// wherever the person was (the House underneath never moves).
struct CallOverlayView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        switch model.callPhase {
        case .idle:
            EmptyView()
        case .outgoing(let callId, let partnerHex, let media):
            ringingCard(
                title: model.userName(forPubkeyHex: partnerHex),
                subtitle: media == .video ? "Video calling…" : "Calling…",
                systemImage: media == .video ? "video.fill" : "phone.fill"
            ) {
                Button(role: .destructive) { model.endCall() } label: {
                    Label("Cancel", systemImage: "phone.down.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .accessibilityIdentifier("call.cancel.\(callId)")
            }
        case .incoming(_, let partnerHex, let media):
            ringingCard(
                title: model.userName(forPubkeyHex: partnerHex),
                subtitle: media == .video ? "Video call" : "Voice call",
                systemImage: media == .video ? "video.fill" : "phone.fill"
            ) {
                HStack(spacing: 12) {
                    Button(role: .destructive) { model.declineCall() } label: {
                        Label("Decline", systemImage: "phone.down.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                    Button { Task { await model.answerCall() } } label: {
                        Label("Answer", systemImage: "phone.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                }
            }
        case .connecting(_, let partnerHex, _):
            ringingCard(
                title: model.userName(forPubkeyHex: partnerHex),
                subtitle: "Connecting…", systemImage: "phone.fill"
            ) {
                Button(role: .destructive) { model.endCall() } label: {
                    Label("End call", systemImage: "phone.down.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
            }
        case .inCall(_, let partnerHex, let media):
            InCallView(model: model, partnerHex: partnerHex, media: media)
        }
    }

    private func ringingCard(
        title: String, subtitle: String, systemImage: String,
        @ViewBuilder actions: () -> some View
    ) -> some View {
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea()
            VStack(spacing: 14) {
                Image(systemName: systemImage).font(.largeTitle)
                Text(title).font(.title3).bold()
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                actions()
            }
            .padding(20)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24))
            .padding()
        }
    }
}

/// One in-call control, described as data so the bar's shape
/// (five controls, short single-line titles, one destructive
/// End) is testable without rendering the view.
struct CallControlItem: Identifiable, Equatable {
    enum Kind: String, Equatable {
        case mute, speaker, camera, flip, end
    }

    let kind: Kind
    /// Short single-line label: never state-dependent, so every
    /// control keeps the same width in every toggle state.
    let title: String
    let systemImage: String
    let isDestructive: Bool

    var id: String { kind.rawValue }
}

/// The in-call control bar's contents and metrics. Every
/// control is the same square, sized from the container width
/// so five controls plus spacing and padding always fit.
enum CallControls {
    static let controlWidth: CGFloat = 60
    static let controlHeight: CGFloat = 60
    static let maxButtonSize: CGFloat = 60
    static let minButtonSize: CGFloat = 44
    static let interButtonSpacing: CGFloat = 8
    static let panelHorizontalPadding: CGFloat = 12
    static let screenHorizontalInset: CGFloat = 16

    /// Button size that fits `count` controls in `containerWidth`:
    /// size*count + spacing*(count-1) + panel padding + screen
    /// insets <= containerWidth, clamped to [44, 60].
    static func buttonSize(forContainerWidth containerWidth: CGFloat, count: Int) -> CGFloat {
        guard count > 0 else { return maxButtonSize }
        let reserved = screenHorizontalInset * 2
            + panelHorizontalPadding * 2
            + interButtonSpacing * CGFloat(count - 1)
        let raw = (containerWidth - reserved) / CGFloat(count)
        return min(maxButtonSize, max(minButtonSize, raw.rounded(.down)))
    }

    static func items(
        isMuted: Bool, isSpeakerOn: Bool, isCameraOn: Bool, media: CallMedia
    ) -> [CallControlItem] {
        var items: [CallControlItem] = [
            CallControlItem(
                kind: .mute, title: "Mute",
                systemImage: isMuted ? "mic.slash.fill" : "mic.fill",
                isDestructive: false
            ),
            CallControlItem(
                kind: .speaker, title: "Speaker",
                systemImage: isSpeakerOn ? "speaker.wave.3.fill" : "speaker.fill",
                isDestructive: false
            ),
        ]
        if media == .video {
            items.append(CallControlItem(
                kind: .camera, title: "Camera",
                systemImage: isCameraOn ? "video.fill" : "video.slash.fill",
                isDestructive: false
            ))
            items.append(CallControlItem(
                kind: .flip, title: "Flip",
                systemImage: "camera.rotate.fill",
                isDestructive: false
            ))
        }
        items.append(CallControlItem(
            kind: .end, title: "End",
            systemImage: "phone.down.fill",
            isDestructive: true
        ))
        return items
    }
}

/// In-call: remote video full-bleed with local preview in the
/// corner for video calls; name/avatar area for voice calls.
struct InCallView: View {
    @ObservedObject var model: AppModel
    let partnerHex: String
    let media: CallMedia

    var body: some View {
        ZStack {
            if media == .video, let remote = model.remoteVideoTrack {
                RTCVideoViewWrapper(track: remote).ignoresSafeArea()
            } else {
                AppBackground()
                VStack(spacing: 10) {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 72)).foregroundStyle(.secondary)
                    Text(model.userName(forPubkeyHex: partnerHex))
                        .font(.title3).bold()
                    Text(model.isReconnecting ? "Reconnecting…" : "In call")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Text(model.callQuality.label)
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("call.quality")
                }
            }
            if media == .video {
                VStack {
                    if model.isReconnecting {
                        Text("Reconnecting…")
                            .font(.subheadline).bold()
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .glassEffect(.regular, in: Capsule())
                            .padding(.top, 12)
                    }
                    Text(model.callQuality.label)
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("call.quality")
                    Spacer()
                }
            }
            if media == .video, let local = model.localVideoTrack {
                VStack {
                    HStack {
                        Spacer()
                        RTCVideoViewWrapper(track: local)
                            .frame(width: 96, height: 128)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                            .clipped()
                            .padding(.top, 12)
                            .padding(.trailing, 16)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            VStack {
                Spacer()
                controls
            }
        }
    }

    private var controls: some View {
        let items = CallControls.items(
            isMuted: model.isMuted,
            isSpeakerOn: model.isSpeakerOn,
            isCameraOn: model.isCameraOn,
            media: media
        )
        return GeometryReader { geo in
            let size = CallControls.buttonSize(
                forContainerWidth: geo.size.width, count: items.count
            )
            HStack(spacing: CallControls.interButtonSpacing) {
                ForEach(items) { item in
                    controlButton(item: item, size: size)
                }
            }
            .padding(.horizontal, CallControls.panelHorizontalPadding)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24))
            .frame(width: geo.size.width, alignment: .center)
        }
        .frame(height: CallControls.maxButtonSize + 36)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private func controlButton(item: CallControlItem, size: CGFloat) -> some View {
        if item.isDestructive {
            Button(role: .destructive) { perform(item.kind) } label: {
                controlLabel(item: item, size: size)
            }
            .buttonStyle(.glassProminent)
            .tint(.red)
            .frame(width: size, height: size)
            .accessibilityIdentifier("call.control.\(item.id)")
            .accessibilityLabel(item.title)
        } else {
            Button { perform(item.kind) } label: {
                controlLabel(item: item, size: size)
            }
            .buttonStyle(.glass)
            .frame(width: size, height: size)
            .accessibilityIdentifier("call.control.\(item.id)")
            .accessibilityLabel(item.title)
        }
    }

    /// Icon above a short single-line label in a square sized to
    /// fit the container: the label never wraps or clips.
    private func controlLabel(item: CallControlItem, size: CGFloat) -> some View {
        VStack(spacing: 2) {
            Image(systemName: item.systemImage)
                .font(.system(size: 18, weight: .semibold))
            Text(item.title)
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(width: size, height: size)
    }

    private func perform(_ kind: CallControlItem.Kind) {
        switch kind {
        case .mute: model.toggleMute()
        case .speaker: model.toggleSpeaker()
        case .camera: model.toggleCamera()
        case .flip: model.flipCamera()
        case .end: model.endCall()
        }
    }
}

/// "Missed call" banner at the top of a person's room, with
/// Dismiss and Call back. Shown until dismissed or you talk.
struct MissedCallBanner: View {
    @ObservedObject var model: AppModel
    let partnerHex: String

    var body: some View {
        if model.hasMissedCall(from: partnerHex) {
            HStack(spacing: 10) {
                Image(systemName: "phone.missed.fill").foregroundStyle(.red)
                Text("Missed call").font(.subheadline).bold()
                Spacer()
                Button("Call back") {
                    Task { await model.startCall(partnerHex: partnerHex, media: .voice) }
                }
                .buttonStyle(.glass)
                Button("Dismiss") { model.dismissMissedCall(from: partnerHex) }
                    .buttonStyle(.glass)
            }
            .padding(12)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal)
            .padding(.top, 8)
        }
    }
}
