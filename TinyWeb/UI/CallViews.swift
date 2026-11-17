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
                    Text("In call").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            if media == .video, let local = model.localVideoTrack {
                VStack {
                    HStack {
                        Spacer()
                        RTCVideoViewWrapper(track: local)
                            .frame(width: 96, height: 128)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                            .padding()
                    }
                    Spacer()
                }
            }
            VStack {
                Spacer()
                controls
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 14) {
            controlButton(
                title: model.isMuted ? "Unmute" : "Mute",
                systemImage: model.isMuted ? "mic.slash.fill" : "mic.fill"
            ) { model.toggleMute() }
            controlButton(
                title: model.isSpeakerOn ? "Speaker on" : "Speaker",
                systemImage: model.isSpeakerOn ? "speaker.wave.3.fill" : "speaker.fill"
            ) { model.toggleSpeaker() }
            if media == .video {
                controlButton(
                    title: model.isCameraOn ? "Camera off" : "Camera",
                    systemImage: model.isCameraOn ? "video.fill" : "video.slash.fill"
                ) { model.toggleCamera() }
                controlButton(title: "Flip", systemImage: "camera.rotate.fill") {
                    model.flipCamera()
                }
            }
            Button(role: .destructive) { model.endCall() } label: {
                Label("End", systemImage: "phone.down.fill")
            }
            .buttonStyle(.glassProminent)
        }
        .padding()
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
        .padding()
    }

    private func controlButton(title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
        }
        .buttonStyle(.glass)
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
