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

    final class Coordinator {
        /// The track currently rendering into the view, so an
        /// update can detach the old track instead of stacking
        /// renderers (stale frames + a renderer leak).
        var attachedTrack: RTCVideoTrack?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> RTCMTLVideoView {
        let view = RTCMTLVideoView()
        view.videoContentMode = .scaleAspectFill
        track?.add(view)
        context.coordinator.attachedTrack = track
        return view
    }

    func updateUIView(_ view: RTCMTLVideoView, context: Context) {
        let coordinator = context.coordinator
        guard coordinator.attachedTrack !== track else { return }
        coordinator.attachedTrack?.remove(view)
        coordinator.attachedTrack = track
        track?.add(view)
    }

    static func dismantleUIView(_ view: RTCMTLVideoView, coordinator: Coordinator) {
        coordinator.attachedTrack?.remove(view)
        coordinator.attachedTrack = nil
    }
}

/// Full-screen call surface over the House: outgoing ringing,
/// incoming ringing, connecting, and in-call. The surface is
/// opaque and full-bleed — the House never shows through it —
/// and every phase uses the same shell: name and status at
/// the top, one fixed-size control row at the bottom. Ending
/// returns to wherever the person was (the House underneath
/// never moves).
struct CallOverlayView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        switch model.calls.callPhase {
        case .idle:
            EmptyView()
        case .outgoing(let callId, let partnerHex, let media):
            ringingShell(
                title: model.userName(forPubkeyHex: partnerHex),
                subtitle: media == .video ? "Video calling…" : "Calling…",
                systemImage: media == .video ? "video.fill" : "phone.fill"
            ) {
                roundActionButton(
                    title: "Cancel", systemImage: "phone.down.fill",
                    fill: .red, action: { model.calls.endCall() }
                )
                .accessibilityIdentifier("call.cancel.\(callId)")
            }
        case .incoming(_, let partnerHex, let media):
            ringingShell(
                title: model.userName(forPubkeyHex: partnerHex),
                subtitle: media == .video ? "Video call" : "Voice call",
                systemImage: media == .video ? "video.fill" : "phone.fill"
            ) {
                HStack(spacing: 48) {
                    roundActionButton(
                        title: "Decline", systemImage: "phone.down.fill",
                        fill: .red, action: { model.calls.declineCall() }
                    )
                    roundActionButton(
                        title: "Answer", systemImage: "phone.fill",
                        fill: .green,
                        action: { Task { await model.calls.answerCall() } }
                    )
                }
            }
        case .connecting(let callId, let partnerHex, _):
            ringingShell(
                title: model.userName(forPubkeyHex: partnerHex),
                subtitle: "Connecting…", systemImage: "phone.fill"
            ) {
                roundActionButton(
                    title: "End call", systemImage: "phone.down.fill",
                    fill: .red, action: { model.calls.endCall() }
                )
                .accessibilityIdentifier("call.cancel.\(callId)")
            }
        case .inCall(_, let partnerHex, let media):
            InCallView(model: model, partnerHex: partnerHex, media: media)
        }
    }

    /// The one ringing shell: opaque black full-bleed, the
    /// person's name and status near the top, actions as
    /// fixed-size round buttons at the bottom.
    private func ringingShell(
        title: String, subtitle: String, systemImage: String,
        @ViewBuilder actions: () -> some View
    ) -> some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                Image(systemName: "person.crop.circle.fill")
                    .font(.system(size: 84))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.top, 72)
                Text(title)
                    .font(.title2).bold().foregroundStyle(.white)
                    .padding(.top, 16)
                Text(subtitle)
                    .font(.subheadline).foregroundStyle(.white.opacity(0.7))
                    .padding(.top, 4)
                Image(systemName: systemImage)
                    .font(.title3).foregroundStyle(.white.opacity(0.7))
                    .padding(.top, 12)
                Spacer()
                actions()
                    .padding(.bottom, 40)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// One fixed-size round ringing action (Answer, Decline,
    /// Cancel, End): 72pt circle, icon above a short label.
    private func roundActionButton(
        title: String, systemImage: String, fill: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            ZStack {
                Circle().fill(fill)
                VStack(spacing: 2) {
                    Image(systemName: systemImage)
                        .font(.system(size: 24, weight: .semibold))
                    Text(title)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
            }
            .frame(width: 72, height: 72)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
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

    /// Width of the one control row (buttons + spacing + panel
    /// padding) at the size chosen for `containerWidth`. The
    /// row plus the screen insets must fit the container: at
    /// 375pt wide, voice (3) and video (5) rows both fit with
    /// margin to spare, so buttons never overlap or stretch.
    static func rowWidth(forContainerWidth containerWidth: CGFloat, count: Int) -> CGFloat {
        guard count > 0 else { return 0 }
        let size = buttonSize(forContainerWidth: containerWidth, count: count)
        return size * CGFloat(count)
            + interButtonSpacing * CGFloat(count - 1)
            + panelHorizontalPadding * 2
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

/// In-call: opaque full-screen surface. Remote video fills
/// the screen for video calls (local preview in the corner);
/// voice calls get a clean centered avatar. The person's
/// name, call status, and quality label sit at the top, and
/// ONE control bar — a horizontal row of fixed-size round
/// buttons — sits at the bottom. Nothing is transparent and
/// no button stretches or overlaps.
struct InCallView: View {
    @ObservedObject var model: AppModel
    let partnerHex: String
    let media: CallMedia

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if media == .video, let remote = model.calls.remoteVideoTrack {
                RTCVideoViewWrapper(track: remote).ignoresSafeArea()
            }
            VStack(spacing: 0) {
                header
                if media == .video, let local = model.calls.localVideoTrack {
                    HStack {
                        Spacer()
                        RTCVideoViewWrapper(track: local)
                            .frame(width: 96, height: 128)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                            .clipped()
                    }
                    .padding(.trailing, 16)
                    .padding(.top, 8)
                }
                Spacer()
                if media != .video {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 96))
                        .foregroundStyle(.white.opacity(0.9))
                    Spacer()
                }
                controls
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// Name, call status, and quality at the top of the call.
    private var header: some View {
        VStack(spacing: 3) {
            Text(model.userName(forPubkeyHex: partnerHex))
                .font(.title3).bold().foregroundStyle(.white)
                .lineLimit(1)
            Text(model.calls.isReconnecting ? "Reconnecting…" : "In call")
                .font(.subheadline).foregroundStyle(.white.opacity(0.75))
            Text(model.calls.callQuality.label)
                .font(.caption).foregroundStyle(.white.opacity(0.6))
                .accessibilityIdentifier("call.quality")
            if model.calls.isReconnecting {
                Text("Reconnecting…")
                    .font(.caption).bold().foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Color.orange, in: Capsule())
                    .padding(.top, 4)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
        .padding(.top, 12)
        .padding(.horizontal, 16)
    }

    /// The one control bar: a single horizontal row of
    /// fixed-size round buttons with even spacing, sized for
    /// a 375pt-wide screen with margin to spare.
    private var controls: some View {
        let items = CallControls.items(
            isMuted: model.calls.isMuted,
            isSpeakerOn: model.calls.isSpeakerOn,
            isCameraOn: model.calls.isCameraOn,
            media: media
        )
        let size = CallControls.buttonSize(
            forContainerWidth: 375, count: items.count
        )
        return HStack(spacing: CallControls.interButtonSpacing) {
            ForEach(items) { item in
                controlButton(item: item, size: size)
            }
        }
        .padding(.horizontal, CallControls.panelHorizontalPadding)
        .padding(.vertical, 10)
        .background(Color(white: 0.14), in: RoundedRectangle(cornerRadius: 24))
        .padding(.horizontal, CallControls.screenHorizontalInset)
        .padding(.bottom, 12)
    }

    private func controlButton(item: CallControlItem, size: CGFloat) -> some View {
        Button { perform(item.kind) } label: {
            ZStack {
                Circle().fill(
                    item.isDestructive ? Color.red : Color.white.opacity(0.22)
                )
                VStack(spacing: 2) {
                    Image(systemName: item.systemImage)
                        .font(.system(size: 20, weight: .semibold))
                    Text(item.title)
                        .font(.system(size: 10, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
            }
            .frame(width: size, height: size)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("call.control.\(item.id)")
        .accessibilityLabel(item.title)
    }

    private func perform(_ kind: CallControlItem.Kind) {
        switch kind {
        case .mute: model.calls.toggleMute()
        case .speaker: model.calls.toggleSpeaker()
        case .camera: model.calls.toggleCamera()
        case .flip: model.calls.flipCamera()
        case .end: model.calls.endCall()
        }
    }
}

/// "Missed call" banner at the top of a person's room, with
/// Dismiss and Call back. Shown until dismissed or you talk.
struct MissedCallBanner: View {
    @ObservedObject var model: AppModel
    let partnerHex: String

    var body: some View {
        if model.missedCalls.hasMissedCall(from: partnerHex) {
            VStack(spacing: 8) {
                WordsRow(spacing: 10) {
                    HStack(spacing: 10) {
                        Image(systemName: "phone.missed.fill").foregroundStyle(.red)
                        Text("Missed call").font(.subheadline).bold()
                    }
                    Button("Call back") {
                        Task { await model.calls.startCall(partnerHex: partnerHex, media: .voice) }
                    }
                    .buttonStyle(.glass)
                    Button("Dismiss") { model.missedCalls.dismissMissedCall(from: partnerHex) }
                        .buttonStyle(.glass)
                }
                if let note = model.missedCalls.voiceNote(forPartnerHex: partnerHex) {
                    VoiceNoteRow(model: model, player: model.missedCalls.voiceNotePlayer, note: note)
                }
            }
            .padding(12)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal)
            .padding(.top, 8)
        }
    }
}
