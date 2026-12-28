import AVKit
import Combine
import os
import SwiftUI
import UIKit

// MARK: - Watch Together (living-room TV)

func formatTVPosition(_ seconds: UInt64) -> String {
    let s = Int(seconds)
    if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) }
    return String(format: "%d:%02d", s / 60, s % 60)
}

private func formatPlaybackRate(_ rate: Double) -> String {
    rate == floor(rate) ? String(format: "%.0f", rate) : String(rate)
}

/// Library picker for putting something on / changing the TV.
struct TVLibraryPicker: View {
    @ObservedObject var model: AppModel
    var title: String
    var onPick: (NodeWatchItem) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(model.tv.watchItems) { item in
                Button {
                    onPick(item)
                    dismiss()
                } label: {
                    TVLibraryRow(model: model, item: item)
                }
                .buttonStyle(.plain)
            }
            .navigationTitle(title)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .task { if model.tv.watchItems.isEmpty { await model.tv.loadWatch() } }
        }
    }
}

/// One picker row: poster (via the model's existing poster path),
/// title, progress bar + remaining time, and a Watched mark, all
/// from the model's loaded progress.
private struct TVLibraryRow: View {
    @ObservedObject var model: AppModel
    var item: NodeWatchItem
    @State private var posterData: Data?

    var body: some View {
        let progress = model.tv.watchProgress(for: item)
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.secondary.opacity(0.15))
                .frame(width: 44, height: 66)
                .overlay {
                    if let posterData, let image = UIImage(data: posterData) {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        Image(systemName: item.kind == "episode" ? "tv" : "film")
                            .foregroundStyle(.secondary)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).font(.headline).lineLimit(2)
                Text(item.kind == "episode" ? "\(item.show_title) · S\(item.season) E\(item.episode)" : "Movie")
                    .font(.caption).foregroundStyle(.secondary)
                if let progress, progress.watched {
                    Label("Watched", systemImage: "checkmark.circle.fill")
                        .font(.caption).foregroundStyle(.secondary)
                } else if let progress, progress.position_seconds > 0, item.runtime_seconds > 0 {
                    ProgressView(value: Watch.progressFraction(item: item, progress: progress))
                    Text("\(formatTVPosition(item.runtime_seconds - min(progress.position_seconds, item.runtime_seconds))) left")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Image(systemName: "play.circle")
        }
        .task(id: item.poster_blob_id) { posterData = await model.tv.posterData(for: item) }
    }
}

/// The one living-room TV. Off: put something on. On: what's
/// playing, who holds the remote, who's on the couch; tap to join.
struct TVCardView: View {
    @ObservedObject var model: AppModel
    @State private var showPicker = false
    @State private var showPlayer = false
    @State private var posterData: Data?
    @Environment(\.dynamicTypeSize) private var typeSize

    /// The poster beside the words, or above them at large text.
    private var posterLayout: AnyLayout {
        typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(spacing: 12))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            WordsRow {
                HStack(spacing: 8) {
                    Image(systemName: "tv").font(.title3)
                    Text("Living Room TV").font(.headline)
                }
                if model.tv.tvIsOn {
                    TimelineView(.periodic(from: Date(), by: 1)) { context in
                        Text(model.tv.tvIsStandingBy(now: context.date) ? "Standing by" : (model.tv.tvState?.status == "playing" ? "Playing" : "Paused"))
                            .font(.caption).bold().foregroundStyle(.secondary)
                    }
                }
            }
            if model.tv.tvIsOn, let state = model.tv.tvState {
                Button { showPlayer = true } label: {
                    posterLayout {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color.secondary.opacity(0.15))
                            .frame(width: 96, height: 54)
                            .overlay {
                                if let posterData, let image = UIImage(data: posterData) {
                                    Image(uiImage: image).resizable().scaledToFill()
                                } else {
                                    Image(systemName: "tv")
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(model.tv.tvItem?.title ?? "On TV").font(.subheadline).bold().lineLimit(2)
                                TimelineView(.periodic(from: Date(), by: 1)) { context in
                                    VStack(alignment: .leading, spacing: 3) {
                                        if let standby = model.tv.tvStandingByText(now: context.date) {
                                            Text(standby).font(.caption).bold().foregroundStyle(.secondary)
                                        }
                                        Text(formatTVPosition(model.tv.tvDisplayPosition(now: context.date)))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Text("Remote: \(model.userName(forPubkeyHex: state.remote_member_pubkey))")
                                    .font(.caption).foregroundStyle(.secondary)
                                if !model.tv.couchSeats.isEmpty {
                                    Text("On the couch: \(model.tv.couchMemberNames().joined(separator: ", "))")
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .buttonStyle(.plain)
                Text("Tap to join the TV").font(.caption).foregroundStyle(.secondary)
            } else {
                Text("TV is off").font(.subheadline).foregroundStyle(.secondary)
                Button { showPicker = true } label: {
                    Label("Put something on", systemImage: "play.tv")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
            }
            if let notice = model.tv.tvNotice {
                Text(notice).font(.caption).foregroundStyle(.orange)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
        .task { await model.tv.loadTV() }
        .task(id: model.tv.tvItem?.poster_blob_id) {
            if let item = model.tv.tvItem { posterData = await model.tv.posterData(for: item) }
        }
        .sheet(isPresented: $showPicker) {
            TVLibraryPicker(model: model, title: "Put on the TV") { item in
                Task {
                    await model.tv.turnOnTV(item: item)
                    if model.tv.tvIsOn { showPlayer = true }
                }
            }
        }
        .fullScreenCover(isPresented: $showPlayer) {
            TVPlayerView(model: model)
        }
    }
}

/// Couch chat strip: lines with sender names; remote requests
/// read "<name> asked for the remote".
struct CouchChatStrip: View {
    @ObservedObject var model: AppModel
    @State private var expanded = true
    @State private var draft = ""
    @State private var sending = false
    @Environment(\.dynamicTypeSize) private var typeSize

    /// A name beside its line, or above it at large text.
    private var lineLayout: AnyLayout {
        typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 6))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { withAnimation { expanded.toggle() } } label: {
                HStack {
                    Label("Couch chat", systemImage: "bubble.left.and.bubble.right").font(.subheadline).bold().foregroundStyle(.white)
                    Spacer()
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption)
                }
            }
            .buttonStyle(.plain)
            if expanded {
                if model.tv.couchChatLines.isEmpty {
                    Text("Nothing said yet.").font(.caption).foregroundStyle(.white.opacity(0.6))
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(model.tv.couchChatLines) { line in
                                lineLayout {
                                    Text(model.userName(forPubkeyHex: line.member_pubkey)).font(.caption).bold().foregroundStyle(.white)
                                    Text(TV.chatDisplayText(kind: line.kind, text: line.text,
                                                            senderName: model.userName(forPubkeyHex: line.member_pubkey)))
                                        .font(.caption).foregroundStyle(.white)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 140)
                }
                HStack(spacing: 8) {
                    TextField("Say something…", text: $draft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { send() }
                    Button { send() } label: { Image(systemName: "paperplane.fill") }
                        .disabled(sending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(12)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
    }

    private func send() {
        guard !sending else { return }
        let sent = draft
        sending = true
        Task {
            if await model.tv.sendCouchChat(text: sent), draft == sent { draft = "" }
            sending = false
        }
    }
}

// MARK: - Player surface (no system chrome)

/// AVPlayer-backed surface with NO system playback controls:
/// an AVPlayerViewController with showsPlaybackControls = false.
/// Aspect-fit, black, edge-to-edge; the same AVPlayer instance
/// drives it, so all existing sync logic is untouched.
private struct TVPlayerSurface: UIViewControllerRepresentable {
    var player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.showsPlaybackControls = false
        controller.videoGravity = .resizeAspect
        controller.view.backgroundColor = .black
        controller.player = player
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
        controller.showsPlaybackControls = false
    }
}

// MARK: - Gesture surface (video area only)

enum TVGesturePhase { case began, changed, ended, cancelled }

/// Transparent UIKit gesture layer over the video (SwiftUI sits
/// above it, so chrome controls keep their own hits). Reports:
/// single/double tap (with x fraction), horizontal scrub and
/// vertical level pans (with normalized deltas), two-finger tap,
/// and long-press. All interpretation stays in the view.
private struct TVGestureSurface: UIViewRepresentable {
    var onSingleTap: () -> Void
    var onDoubleTap: (CGFloat) -> Void // x fraction 0...1
    var onScrub: (TVGesturePhase, Double) -> Void // phase, target seconds
    var onVerticalPan: (TVGesturePhase, Bool, CGFloat) -> Void // phase, isRightHalf, deltaFraction (+ = up)
    var onTwoFingerTap: () -> Void
    var onLongPress: () -> Void
    /// Reads the scrub start position / runtime at pan start.
    var scrubStartSeconds: () -> Double
    var scrubRuntimeSeconds: () -> Double

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let coordinator = context.coordinator
        coordinator.host = self

        let pan = UIPanGestureRecognizer(target: coordinator, action: #selector(Coordinator.handlePan(_:)))
        let doubleTap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.require(toFail: pan)
        let singleTap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleSingleTap(_:)))
        singleTap.require(toFail: doubleTap)
        singleTap.require(toFail: pan)
        let twoFinger = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleTwoFingerTap(_:)))
        twoFinger.numberOfTouchesRequired = 2
        twoFinger.require(toFail: pan)
        let longPress = UILongPressGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleLongPress(_:)))
        longPress.minimumPressDuration = 0.8
        for recognizer in [singleTap, doubleTap, twoFinger, pan, longPress] as [UIGestureRecognizer] {
            recognizer.delegate = coordinator
            view.addGestureRecognizer(recognizer)
        }
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.host = self
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var host: TVGestureSurface?
        private var scrubStart: Double = 0
        private var scrubRuntime: Double = 0
        private var panIsHorizontal: Bool?

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        @objc func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended else { return }
            host?.onSingleTap()
        }

        @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let view = recognizer.view, view.bounds.width > 0 else { return }
            host?.onDoubleTap(recognizer.location(in: view).x / view.bounds.width)
        }

        @objc func handleTwoFingerTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended else { return }
            host?.onTwoFingerTap()
        }

        @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            guard recognizer.state == .began else { return }
            host?.onLongPress()
        }

        @objc func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard let view = recognizer.view, view.bounds.width > 0, view.bounds.height > 0 else { return }
            let translation = recognizer.translation(in: view)
            switch recognizer.state {
            case .began:
                panIsHorizontal = nil
                scrubStart = host?.scrubStartSeconds() ?? 0
                scrubRuntime = host?.scrubRuntimeSeconds() ?? 0
            case .changed:
                // Lock the axis once the drag has a clear direction.
                if panIsHorizontal == nil, max(abs(translation.x), abs(translation.y)) > 8 {
                    panIsHorizontal = abs(translation.x) >= abs(translation.y)
                    reportPan(recognizer, phase: .began, translation: translation)
                } else if panIsHorizontal != nil {
                    reportPan(recognizer, phase: .changed, translation: translation)
                }
            case .ended:
                if panIsHorizontal != nil { reportPan(recognizer, phase: .ended, translation: translation) }
                panIsHorizontal = nil
            case .cancelled, .failed:
                if panIsHorizontal != nil { reportPan(recognizer, phase: .cancelled, translation: translation) }
                panIsHorizontal = nil
            default:
                break
            }
        }

        private func reportPan(_ recognizer: UIPanGestureRecognizer, phase: TVGesturePhase, translation: CGPoint) {
            guard let view = recognizer.view, let host else { return }
            if panIsHorizontal == true {
                let target = PlayerSeekMath.clampedSkip(
                    current: scrubStart, delta: Double(translation.x / view.bounds.width) * max(scrubRuntime, 0),
                    runtime: scrubRuntime)
                host.onScrub(phase, target)
            } else {
                let isRightHalf = recognizer.location(in: view).x >= view.bounds.width / 2
                host.onVerticalPan(phase, isRightHalf, -translation.y / view.bounds.height)
            }
        }
    }
}

/// Synced TV player: mirrors the TV state, resyncs on version
/// change or >2s drift, seats you on the couch, and (for the
/// remote holder) publishes transport. Also saves personal
/// progress like solo watching. Chrome is custom SwiftUI over a
/// control-less AVPlayer surface (Jellyfin-style); all transport
/// still goes through the existing AppModel TV funnels.
struct TVPlayerView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var systemTextSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var player: AVPlayer?
    @State private var errorText: String?
    @State private var didSeek = false
    @State private var currentItemId: String?
    @State private var seekValue: Double = 0
    @State private var isSeeking = false
    @State private var showPicker = false
    @State private var lastSavedAt: Date = .distantPast
    @State private var timeObserver: Any?
    @State private var statusObserver: AnyCancellable?
    @State private var errorObserver: AnyCancellable?
    @State private var startWatchdogTask: Task<Void, Never>?
    @State private var endObserver: NSObjectProtocol?

    private static let playerLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "TVPlayer")
    // Jellyfin chrome state
    @State private var chrome = PlayerChromeState()
    @State private var isScrubbing = false
    @State private var bufferedSeconds: Double = 0
    @State private var skipFlash: SkipFlash?
    @State private var levelIndicator: LevelIndicator?
    @State private var levelStartValue: Double = 0
    @State private var showUnlockedLabel = false
    @State private var trackTick = 0

    private struct SkipFlash: Equatable { var forward: Bool; var text: String }
    private struct LevelIndicator: Equatable { var label: String; var value: Double }

    private var item: NodeWatchItem? { model.tv.tvItem }
    private var runtimeSeconds: Double { Double(max(item?.runtime_seconds ?? 3600, 1)) }
    private var isStandingBy: Bool { model.tv.tvIsStandingBy() }
    private var textSize: DynamicTypeSize {
        LargeText.playerWords(at: systemTextSize, isShort: verticalSizeClass == .compact)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            playerArea
            gestureLayer
            chromeOverlay.dynamicTypeSize(textSize)
            if chrome.isLocked { lockedOverlay }
            if let skipFlash { skipFlashOverlay(skipFlash) }
            if let levelIndicator { levelOverlay(levelIndicator).dynamicTypeSize(textSize) }
            if showUnlockedLabel {
                Text("Gestures unlocked")
                    .font(.caption).bold().foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .glassEffect(.regular, in: Capsule())
            }
            if chrome.isChatOpen { chatOverlay.dynamicTypeSize(textSize) }
        }
        .task { await setUp() }
        .task { await pollLoop() }
        .task { await seatHeartbeatLoop() }
        .task(id: autoHideKey) { await autoHideLoop() }
        .onChange(of: model.tv.tvState?.updated_at) { _, _ in resync() }
        .onChange(of: model.tv.tvState?.session_id) { _, _ in Task { await reloadIfItemChanged() } }
        .onChange(of: model.tv.tvState?.item_id) { _, _ in Task { await reloadIfItemChanged() } }
        .onDisappear {
            saveNow()
            tearDown()
            Task { await model.tv.setCouchSeat(seated: false) }
        }
        .sheet(isPresented: $showPicker) {
            TVLibraryPicker(model: model, title: "Change what's on") { picked in
                Task { await model.tv.changeTVItem(item: picked) }
            }
        }
    }

    /// Restarts whenever an interaction or state change must
    /// restart the 4s auto-hide clock.
    private var autoHideKey: String {
        "\(chrome.isChromeVisible)|\(chrome.isLocked)|\(chrome.isChatOpen)|\(isSeeking)|\(isScrubbing)|\(model.tv.tvState?.status ?? "")|\(isStandingBy)|\(chrome.lastInteraction.timeIntervalSince1970)"
    }

    private func autoHideLoop() async {
        while !Task.isCancelled {
            let playing = model.tv.tvState?.status == "playing" && !isStandingBy
            if chrome.shouldAutoHide(isPlaying: playing, isSeeking: isSeeking || isScrubbing, now: Date()) {
                withAnimation(.easeOut(duration: 0.3)) { chrome.isChromeVisible = false }
                return
            }
            do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return }
        }
    }

    private func noteInteraction() {
        chrome.noteInteraction()
    }

    // MARK: Video + gestures

    @ViewBuilder
    private var playerArea: some View {
        if let errorText {
            // An error must never hide behind a black player surface.
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.white)
                Text(errorText).foregroundStyle(.white).multilineTextAlignment(.center)
            }
            .padding()
        } else if let player {
            TVPlayerSurface(player: player)
                .ignoresSafeArea()
        } else {
            ProgressView().tint(.white)
        }
    }

    private var gestureLayer: some View {
        TVGestureSurface(
            onSingleTap: {
                guard !chrome.isLocked else { return }
                withAnimation(.easeOut(duration: 0.2)) { chrome.toggleChrome() }
            },
            onDoubleTap: { xFraction in
                guard !chrome.isLocked else { return }
                noteInteraction()
                if xFraction < 1.0 / 3.0 {
                    skipBy(delta: -10, flashForward: false)
                } else if xFraction > 2.0 / 3.0 {
                    skipBy(delta: 30, flashForward: true)
                }
            },
            onScrub: { phase, target in
                guard !chrome.isLocked else { return }
                handleScrub(phase: phase, target: target)
            },
            onVerticalPan: { phase, isRightHalf, delta in
                guard !chrome.isLocked else { return }
                handleVerticalPan(phase: phase, isRightHalf: isRightHalf, delta: delta)
            },
            onTwoFingerTap: {
                guard !chrome.isLocked else { return }
                noteInteraction()
                guard model.tv.iHoldTVRemote, let state = model.tv.tvState else { return }
                let playing = state.status != "playing"
                Task { await model.tv.setTVPlaying(playing, positionSeconds: UInt64(max(player?.currentTime().seconds ?? Double(model.tv.tvLivePosition()), 0))) }
            },
            onLongPress: {
                guard chrome.isLocked else { return }
                chrome.setLocked(false)
                showUnlockedLabel = true
                Task {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    showUnlockedLabel = false
                }
            },
            scrubStartSeconds: { seekValue },
            scrubRuntimeSeconds: { runtimeSeconds }
        )
        .ignoresSafeArea()
    }

    private func handleScrub(phase: TVGesturePhase, target: Double) {
        noteInteraction()
        guard model.tv.iHoldTVRemote else { return }
        switch phase {
        case .began:
            isScrubbing = true
            seekValue = target
        case .changed:
            seekValue = target
        case .ended:
            isScrubbing = false
            seekValue = target
            player?.seek(to: CMTime(seconds: target, preferredTimescale: 600))
            Task { await model.tv.seekTV(to: UInt64(target)) }
        case .cancelled:
            isScrubbing = false
        }
    }

    private func handleVerticalPan(phase: TVGesturePhase, isRightHalf: Bool, delta: CGFloat) {
        // Per-device only: this device's volume (right half) or
        // screen brightness (left half). Never published.
        switch phase {
        case .began:
            levelStartValue = isRightHalf ? Double(player?.volume ?? 0) : Double(UIScreen.main.brightness)
            levelIndicator = LevelIndicator(label: isRightHalf ? "Volume" : "Brightness", value: levelStartValue)
        case .changed, .ended:
            let value = min(max(levelStartValue + Double(delta), 0), 1)
            if isRightHalf { player?.volume = Float(value) } else { UIScreen.main.brightness = CGFloat(value) }
            levelIndicator = LevelIndicator(label: isRightHalf ? "Volume" : "Brightness", value: value)
            if phase == .ended {
                Task {
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    levelIndicator = nil
                }
            }
        case .cancelled:
            levelIndicator = nil
        }
    }

    private func skipBy(delta: Double, flashForward: Bool) {
        guard model.tv.iHoldTVRemote else {
            // One-shot toast via the existing notice channel.
            model.tv.tvNotice = "Ask for the remote to control playback."
            return
        }
        let current = player?.currentTime().seconds ?? seekValue
        let target = PlayerSeekMath.clampedSkip(current: current.isFinite ? current : seekValue, delta: delta, runtime: runtimeSeconds)
        player?.seek(to: CMTime(seconds: target, preferredTimescale: 600))
        seekValue = target
        skipFlash = SkipFlash(forward: flashForward, text: flashForward ? "+30s" : "−10s")
        Task { await model.tv.seekTV(to: UInt64(target)) }
        Task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            skipFlash = nil
        }
    }

    // MARK: Chrome overlay

    @ViewBuilder
    private var chromeOverlay: some View {
        if chrome.isChromeVisible, !chrome.isLocked {
            // Too little height never pushes a button off the screen:
            // the priorities say who gives way, the couch row first.
            VStack(spacing: 0) {
                topBar.layoutPriority(2)
                if let request = model.tv.pendingRemoteRequest {
                    pendingBanner(request)
                        .padding(.horizontal, 14).padding(.top, 8)
                        .layoutPriority(2)
                }
                Spacer()
                bottomChrome.layoutPriority(1)
            }
            .transition(.opacity)
            .simultaneousGesture(TapGesture().onEnded { noteInteraction() })
        }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                saveNow()
                dismiss()
            } label: {
                Image(systemName: "xmark").font(.body).bold()
                    .dynamicTypeSize(...LargeText.insideFixedShape)
                    .frame(width: 36, height: 36)
                    .glassEffect(.regular, in: Circle())
            }
            .buttonStyle(.plain)
            VStack(alignment: .leading, spacing: 1) {
                Text(item?.title ?? "On TV").font(.subheadline).bold().foregroundStyle(.white)
                    // One line while someone asks for the remote: that takes
                    // the height of the second.
                    .lineLimit(textSize.isAccessibilitySize && model.tv.pendingRemoteRequest == nil ? 2 : 1)
                if let item, item.kind == "episode" {
                    Text("\(item.show_title) · S\(item.season) · E\(item.episode)")
                        .font(.caption).foregroundStyle(.white.opacity(0.7)).lineLimit(1)
                }
                TimelineView(.periodic(from: Date(), by: 1)) { context in
                    if let standby = model.tv.tvStandingByText(now: context.date) {
                        Text(standby).font(.caption).bold().foregroundStyle(.white.opacity(0.7)).lineLimit(1)
                    } else {
                        Text(model.tv.tvState?.status == "playing" ? "Playing" : "Paused")
                            .font(.caption).foregroundStyle(.white.opacity(0.7))
                    }
                }
            }
            Spacer()
            Button {
                noteInteraction()
                withAnimation { chrome.isChatOpen.toggle() }
            } label: {
                Image(systemName: "bubble.left.and.bubble.right").font(.body)
                    .dynamicTypeSize(...LargeText.insideFixedShape)
                    .frame(width: 36, height: 36)
                    .glassEffect(.regular, in: Circle())
            }
            .buttonStyle(.plain)
            Button {
                chrome.setLocked(true)
            } label: {
                Image(systemName: "lock.open").font(.body)
                    .dynamicTypeSize(...LargeText.insideFixedShape)
                    .frame(width: 36, height: 36)
                    .glassEffect(.regular, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Lock gestures")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(LinearGradient(colors: [Color.black.opacity(0.55), Color.black.opacity(0)], startPoint: .top, endPoint: .bottom))
    }

    private func pendingBanner(_ request: NodeCouchChatLine) -> some View {
        WordsRow {
            Text("\(model.userName(forPubkeyHex: request.member_pubkey)) asked for the remote")
                .font(.caption).foregroundStyle(.white)
            Button("Pass") {
                noteInteraction()
                Task { await model.tv.passTVRemote(toMemberHex: request.member_pubkey) }
            }
            .buttonStyle(.glassProminent)
            .font(.caption)
        }
        .padding(10)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private var bottomChrome: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let notice = model.tv.tvNotice {
                Text(notice).font(.caption).foregroundStyle(.orange)
                    .task(id: notice) {
                        try? await Task.sleep(nanoseconds: 4_000_000_000)
                        if model.tv.tvNotice == notice { model.tv.tvNotice = nil }
                    }
            }
            if let state = model.tv.tvState, model.tv.tvIsOn {
                if isStandingBy {
                    standbyRow
                }
                seekRow(state: state)
                transportRow(state: state)
                if !model.tv.couchSeats.isEmpty {
                    ViewThatFits(in: .vertical) {
                        couchRow(state: state)
                        Color.clear.frame(height: 0)
                    }
                    .layoutPriority(-1)
                }
            }
        }
        .padding(14)
        .background(LinearGradient(colors: [Color.black.opacity(0), Color.black.opacity(0.75)], startPoint: .top, endPoint: .bottom))
    }

    private var standbyRow: some View {
        WordsRow(spacing: 10) {
            Text(model.tv.tvStandingByText() ?? "Standing by")
                .font(.subheadline).bold().foregroundStyle(.white)
                .lineLimit(textSize.isAccessibilitySize ? 3 : 2)
            if model.tv.iHoldTVRemote {
                Button {
                    noteInteraction()
                    // Replay: local seek to 0 and publish playing at 0.
                    // A playing state stamped at 0 is back under the
                    // runtime, so standby (and its auto-off) clears.
                    player?.seek(to: CMTime(seconds: 0, preferredTimescale: 600))
                    seekValue = 0
                    Task { await model.tv.setTVPlaying(true, positionSeconds: 0) }
                } label: {
                    Label("Replay", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(.glassProminent)
                .font(.caption)
            }
        }
    }

    private func seekRow(state: NodeTVState) -> some View {
        let showTarget = isSeeking || isScrubbing
        return VStack(spacing: 4) {
            if showTarget {
                HStack {
                    Spacer()
                    Text(formatTVPosition(UInt64(max(seekValue, 0))))
                        .font(.caption).bold().foregroundStyle(.white)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .glassEffect(.regular, in: Capsule())
                    Spacer()
                }
            }
            // Beside the slider, or under it once the digits are wide.
            if textSize.isAccessibilitySize {
                seekSlider
                HStack {
                    elapsedTime
                    Spacer()
                    remainingTime
                }
            } else {
                HStack(spacing: 10) {
                    elapsedTime.frame(minWidth: 52, alignment: .leading)
                    seekSlider
                    remainingTime.frame(minWidth: 52, alignment: .trailing)
                }
            }
        }
    }

    private var elapsedTime: some View {
        seekTime(formatTVPosition(UInt64(max(seekValue, 0))))
    }

    private var remainingTime: some View {
        seekTime("-\(formatTVPosition(UInt64(max(runtimeSeconds - seekValue, 0))))")
    }

    private func seekTime(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.white).monospacedDigit()
            .lineLimit(1).fixedSize()
    }

    private var seekSlider: some View {
        ZStack {
            // Buffered range behind the capsule slider.
            GeometryReader { geo in
                Capsule().fill(Color.white.opacity(0.18))
                    .frame(height: 6)
                    .overlay(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.4))
                            .frame(width: geo.size.width * CGFloat(min(max(bufferedSeconds / runtimeSeconds, 0), 1)), height: 6)
                    }
                    .frame(maxHeight: .infinity, alignment: .center)
            }
            .frame(height: 6)
            Slider(value: $seekValue, in: 0...runtimeSeconds, onEditingChanged: { editing in
                noteInteraction()
                isSeeking = editing
                if !editing {
                    player?.seek(to: CMTime(seconds: seekValue, preferredTimescale: 600))
                    Task { await model.tv.seekTV(to: UInt64(seekValue)) }
                }
            })
            .tint(.white)
            .disabled(!model.tv.iHoldTVRemote)
        }
    }

    @ViewBuilder
    private func transportRow(state: NodeTVState) -> some View {
        if model.tv.iHoldTVRemote {
            let play = playButtons(state: state)
            let more = moreButtons(state: state)
            // One row while it fits. Then the play buttons keep a row of
            // their own and the others go under them.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 18) { play; Spacer(); more }
                HStack(spacing: 12) { play; Spacer(minLength: 0); more }
                VStack(spacing: 10) {
                    HStack(spacing: 20) { play }
                    // As tight as the row above: a second line costs height
                    // that the smallest screens don't have.
                    WrappingRow(alignment: .center, spacing: 12, lineSpacing: 10) { more }
                }
                .frame(maxWidth: .infinity)
            }
            .foregroundStyle(.white)
            .dynamicTypeSize(...LargeText.playerControls)
        } else {
            WordsRow(spacing: 10) {
                Text("Remote: \(model.userName(forPubkeyHex: state.remote_member_pubkey))")
                    .font(.caption).foregroundStyle(.white.opacity(0.85))
                if state.may(.takeRemote) {
                    Button {
                        noteInteraction()
                        Task { await model.tv.takeTVRemote() }
                    } label: {
                        Label("Take the remote", systemImage: "arrow.left.arrow.right")
                    }
                    .buttonStyle(.glass)
                    .font(.caption)
                    Menu {
                        Button("Ask for the remote") { Task { await model.tv.askForTVRemote() } }
                    } label: { Image(systemName: "ellipsis.circle").font(.title3) }
                } else {
                    Button {
                        noteInteraction()
                        Task { await model.tv.askForTVRemote() }
                    } label: {
                        Label("Ask for the remote", systemImage: "hand.raised")
                    }
                    .buttonStyle(.glass)
                    .font(.caption)
                }
            }
            .foregroundStyle(.white)
        }
    }

    @ViewBuilder
    private func playButtons(state: NodeTVState) -> some View {
        Button {
            noteInteraction()
            skipBy(delta: -10, flashForward: false)
        } label: { Image(systemName: "gobackward.10").font(.title2) }
        Button {
            noteInteraction()
            let playing = state.status != "playing"
            Task { await model.tv.setTVPlaying(playing, positionSeconds: UInt64(max(player?.currentTime().seconds ?? Double(model.tv.tvLivePosition()), 0))) }
        } label: {
            Image(systemName: state.status == "playing" ? "pause.fill" : "play.fill").font(.title)
                .frame(width: 52, height: 52)
                .glassEffect(.regular, in: Circle())
        }
        Button {
            noteInteraction()
            skipBy(delta: 30, flashForward: true)
        } label: { Image(systemName: "goforward.30").font(.title2) }
    }

    @ViewBuilder
    private func moreButtons(state: NodeTVState) -> some View {
        speedMenu(state: state)
        trackMenus
        Button {
            noteInteraction()
            showPicker = true
        } label: { Image(systemName: "rectangle.stack").font(.title3) }
        .accessibilityLabel("Change what's on")
        Menu {
            Button("Change what's on") { showPicker = true }
            Button("Turn TV off", role: .destructive) {
                Task { await model.tv.turnOffTV(); dismiss() }
            }
        } label: { Image(systemName: "ellipsis.circle").font(.title3) }
    }

    /// Compact couch row inside the chrome: names, holder badged,
    /// Pass remote per seated member for the holder.
    private func couchRow(state: NodeTVState) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(model.tv.couchSeats) { seat in
                    HStack(spacing: 5) {
                        Text(model.userName(forPubkeyHex: seat.member_pubkey))
                            .font(.caption).foregroundStyle(.white)
                        if seat.member_pubkey == state.remote_member_pubkey {
                            Image(systemName: "crown.fill")
                                .font(.caption2).foregroundStyle(.white.opacity(0.7))
                                .accessibilityLabel("holds the remote")
                            Text("remote").font(.caption2).foregroundStyle(.white.opacity(0.6))
                        }
                        if model.tv.iHoldTVRemote && seat.member_pubkey != model.myPubkeyHex {
                            Button("Pass") {
                                noteInteraction()
                                Task { await model.tv.passTVRemote(toMemberHex: seat.member_pubkey) }
                            }
                            .font(.caption2).bold()
                        }
                    }
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .glassEffect(.regular, in: Capsule())
                }
            }
        }
    }

    private var chatOverlay: some View {
        VStack {
            Spacer()
            CouchChatStrip(model: model)
                .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
                .frame(maxHeight: 320)
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private var lockedOverlay: some View {
        VStack {
            HStack {
                Spacer()
                Image(systemName: "lock.fill")
                    .font(.caption).foregroundStyle(.white)
                    .dynamicTypeSize(...LargeText.insideFixedShape)
                    .frame(width: 30, height: 30)
                    .glassEffect(.regular, in: Circle())
            }
            Spacer()
        }
        .padding(14)
        .allowsHitTesting(false)
    }

    private func skipFlashOverlay(_ flash: SkipFlash) -> some View {
        HStack {
            if flash.forward { Spacer() }
            VStack(spacing: 4) {
                Image(systemName: flash.forward ? "goforward.30" : "gobackward.10").font(.title)
                Text(flash.text).font(.caption).bold()
            }
            .foregroundStyle(.white)
            .dynamicTypeSize(...LargeText.insideFixedShape)
            .frame(width: 84, height: 84)
            .glassEffect(.regular, in: Circle())
            if !flash.forward { Spacer() }
        }
        .padding(.horizontal, 36)
        .allowsHitTesting(false)
    }

    private func levelOverlay(_ level: LevelIndicator) -> some View {
        VStack {
            HStack(spacing: 8) {
                Text(level.label).font(.caption2).bold().foregroundStyle(.white)
                GeometryReader { geo in
                    Capsule().fill(Color.white.opacity(0.25))
                        .overlay(alignment: .leading) {
                            Capsule().fill(Color.white)
                                .frame(width: geo.size.width * CGFloat(level.value))
                        }
                }
                .frame(width: 110, height: 5)
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .glassEffect(.regular, in: Capsule())
            Spacer()
        }
        .padding(.top, 64)
        .allowsHitTesting(false)
    }

    // MARK: Track menus (per-viewer, local)

    /// Current item's legible/audible groups; empty when the item
    /// has none (button hidden). Selection is local only.
    private var legibleGroup: AVMediaSelectionGroup? {
        _ = trackTick
        return player?.currentItem?.asset.mediaSelectionGroup(forMediaCharacteristic: .legible)
    }

    private var audibleGroup: AVMediaSelectionGroup? {
        _ = trackTick
        return player?.currentItem?.asset.mediaSelectionGroup(forMediaCharacteristic: .audible)
    }

    /// Holder-only shared speed (TvState field 12); mirrors bench transport presets.
    private func speedMenu(state: NodeTVState) -> some View {
        let current = TV.playbackRateEffective(state.playback_rate)
        return Menu {
            ForEach(TV.playbackRates, id: \.self) { rate in
                Button {
                    noteInteraction()
                    Task { await model.tv.setTVPlaybackRate(rate) }
                } label: {
                    if rate == current {
                        Label("\(formatPlaybackRate(rate))×", systemImage: "checkmark")
                    } else {
                        Text("\(formatPlaybackRate(rate))×")
                    }
                }
            }
        } label: {
            Text("\(formatPlaybackRate(current))×").font(.subheadline).bold()
                .lineLimit(1).fixedSize()
        }
        .accessibilityLabel("Playback speed")
    }

    @ViewBuilder
    private var trackMenus: some View {
        if let group = legibleGroup, !group.options.isEmpty {
            Menu {
                ForEach(trackEntries(kind: .captions, group: group)) { entry in
                    Button {
                        noteInteraction()
                        applyTrackSelection(entry: entry, group: group)
                    } label: {
                        if entry.isSelected { Label(entry.title, systemImage: "checkmark") } else { Text(entry.title) }
                    }
                }
            } label: { Image(systemName: "captions.bubble").font(.title3) }
            .accessibilityLabel("Captions")
        }
        if let group = audibleGroup, !group.options.isEmpty {
            Menu {
                ForEach(trackEntries(kind: .audio, group: group)) { entry in
                    Button {
                        noteInteraction()
                        applyTrackSelection(entry: entry, group: group)
                    } label: {
                        if entry.isSelected { Label(entry.title, systemImage: "checkmark") } else { Text(entry.title) }
                    }
                }
            } label: { Image(systemName: "speaker.wave.2").font(.title3) }
            .accessibilityLabel("Audio")
        }
    }

    private func trackEntries(kind: TrackMenuKind, group: AVMediaSelectionGroup) -> [TrackMenuEntry] {
        let selected = player?.currentItem?.selectedMediaOption(in: group)
        let selectedIndex = selected.flatMap { group.options.firstIndex(of: $0) }
        return TrackMenuModel.entries(
            kind: kind, optionNames: group.options.map(\.displayName), selectedIndex: selectedIndex)
    }

    private func applyTrackSelection(entry: TrackMenuEntry, group: AVMediaSelectionGroup) {
        guard let playerItem = player?.currentItem else { return }
        if let index = TrackMenuModel.selection(for: entry), group.options.indices.contains(index) {
            playerItem.select(group.options[index], in: group)
        } else {
            playerItem.select(nil, in: group)
        }
        trackTick += 1
    }

    // MARK: Playback sync

    private func setUp() async {
        if model.tv.watchItems.isEmpty { await model.tv.loadWatch() }
        await model.tv.loadTV()
        await model.tv.setCouchSeat(seated: true)
        await model.tv.loadCouchChat(reset: true)
        guard model.tv.tvIsOn else { errorText = "The TV is off."; return }
        await startPlayerForCurrentItem()
    }

    private static func readiness(for status: AVPlayerItem.Status) -> PlayerItemReadiness {
        switch status {
        case .readyToPlay: return .readyToPlay
        case .failed: return .failed
        default: return .unknown
        }
    }

    /// Logs the item error's domain/code and the failing URL
    /// path, so the next dead stream names the broken hop.
    private static func logPlayerItemError(_ playerItem: AVPlayerItem, url: URL) {
        if let error = playerItem.error {
            let nsError = error as NSError
            playerLog.error("\(PlayerStartWatchdog.failureLog(domain: nsError.domain, code: nsError.code, urlPath: url.path), privacy: .public)")
        } else {
            playerLog.error("TV player item has no error (status \(playerItem.status.rawValue)) path=\(url.path, privacy: .public)")
        }
    }

    private func startPlayerForCurrentItem() async {
        guard let current = item else { errorText = "That item isn't on the shelf here."; return }
        do {
            tearDownPlayerOnly()
            didSeek = false
            errorText = nil
            currentItemId = current.item_id
            let url = try await model.tv.playbackURL(for: current)
            let playerItem = AVPlayerItem(url: url)
            let newPlayer = AVPlayer(playerItem: playerItem)
            player = newPlayer
            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime, object: playerItem, queue: .main
            ) { _ in
                Task { @MainActor in
                    newPlayer.pause()
                    model.tv.reevaluateTVStandbyAutoOff()
                }
            }
            statusObserver = playerItem.publisher(for: \.status)
                .sink { status in
                    if status == .readyToPlay {
                        Task { @MainActor in
                            startWatchdogTask?.cancel(); startWatchdogTask = nil
                            // A stream that answers late clears the
                            // watchdog message and plays as before.
                            if errorText == PlayerStartWatchdog.notReadyMessage { errorText = nil }
                            trackTick += 1
                            seekToLiveAndMatch()
                        }
                    }
                    else if status == .failed {
                        Task { @MainActor in
                            startWatchdogTask?.cancel(); startWatchdogTask = nil
                            Self.logPlayerItemError(playerItem, url: url)
                            errorText = "Could not start playback."
                        }
                    }
                }
            // Observe the item's error directly, not only via
            // status: some failures surface here first.
            errorObserver = playerItem.publisher(for: \.error)
                .sink { error in
                    guard let error else { return }
                    let nsError = error as NSError
                    Self.playerLog.error("\(PlayerStartWatchdog.failureLog(domain: nsError.domain, code: nsError.code, urlPath: url.path), privacy: .public)")
                }
            // Not-ready watchdog: a dead stream can sit in
            // .unknown forever (black screen, "Playing", 0:00).
            // After the timeout, still not ready is an error.
            let startedAt = Date()
            startWatchdogTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(PlayerStartWatchdog.timeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                if PlayerStartWatchdog.shouldReportNotReady(
                    readiness: Self.readiness(for: playerItem.status), startedAt: startedAt, now: Date()) {
                    Self.logPlayerItemError(playerItem, url: url)
                    errorText = PlayerStartWatchdog.notReadyMessage
                }
            }
            let interval = CMTime(seconds: 1, preferredTimescale: 600)
            timeObserver = newPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
                Task { @MainActor in
                    if !isSeeking && !isScrubbing { seekValue = time.seconds.isFinite ? time.seconds : 0 }
                    if let range = newPlayer.currentItem?.loadedTimeRanges.first?.timeRangeValue {
                        let end = CMTimeGetSeconds(CMTimeAdd(range.start, range.duration))
                        if end.isFinite { bufferedSeconds = end }
                    }
                    if Date().timeIntervalSince(lastSavedAt) >= 15 { saveNow() }
                }
            }
        } catch {
            errorText = "Could not start playback. \(FriendlyError.message(for: error))"
        }
    }

    private func reloadIfItemChanged() async {
        guard model.tv.tvIsOn else {
            player?.pause()
            dismiss()
            return
        }
        guard let current = item, current.item_id != currentItemId else { resync(); return }
        await startPlayerForCurrentItem()
    }

    private func seekToLiveAndMatch() {
        guard let player, let state = model.tv.tvState else { return }
        let live = model.tv.tvDisplayPosition()
        didSeek = true
        applyPlayerPlaybackRate(from: state)
        player.seek(to: CMTime(seconds: Double(live), preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { _ in
            Task { @MainActor in
                if model.tv.tvIsStandingBy() { player.pause() }
                else if state.status == "playing" { player.play() } else { player.pause() }
            }
        }
    }

    private func applyPlayerPlaybackRate(from state: NodeTVState) {
        guard let player else { return }
        let rate = Float(TV.playbackRateEffective(state.playback_rate))
        if player.rate != rate { player.rate = rate }
    }

    /// Poll-driven resync: match play/pause, seek when drifted.
    private func resync() {
        guard let player, let state = model.tv.tvState, didSeek else { return }
        guard model.tv.tvIsOn else { player.pause(); return }
        guard state.item_id == currentItemId else { return }
        if model.tv.tvIsStandingBy() { player.pause(); return }
        applyPlayerPlaybackRate(from: state)
        let live = Double(model.tv.tvLivePosition())
        let current = player.currentTime().seconds
        if TV.driftExceedsTolerance(playerSeconds: current, liveSeconds: UInt64(live)) {
            player.seek(to: CMTime(seconds: live, preferredTimescale: 600))
        }
        if state.status == "playing" {
            if player.timeControlStatus != .playing { player.play() }
        } else if player.timeControlStatus == .playing {
            player.pause()
        }
    }

    private func pollLoop() async {
        while !Task.isCancelled {
            do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            if Task.isCancelled { return }
            let before = model.tv.tvState?.updated_at
            await model.tv.loadTV()
            await model.tv.loadCouchChat()
            if model.tv.tvState?.updated_at != before { resync() } else { resync() }
            if !model.tv.tvIsOn && currentItemId != nil { dismiss(); return }
        }
    }

    private func seatHeartbeatLoop() async {
        while !Task.isCancelled {
            do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
            if Task.isCancelled { return }
            await model.tv.setCouchSeat(seated: true)
        }
    }

    private func currentPositionSeconds() -> UInt64 {
        guard let seconds = player?.currentTime().seconds, seconds.isFinite, seconds > 0 else { return 0 }
        return UInt64(seconds)
    }

    private func saveNow() {
        guard player != nil, didSeek, let current = item else { return }
        lastSavedAt = Date()
        let position = currentPositionSeconds()
        let duration = player?.currentItem?.duration.seconds
        Task { await model.tv.saveWatchProgress(item: current, positionSeconds: position,
                                             playerDurationSeconds: (duration?.isFinite == true && (duration ?? 0) > 0) ? duration : nil) }
    }

    private func tearDownPlayerOnly() {
        startWatchdogTask?.cancel(); startWatchdogTask = nil
        errorObserver?.cancel(); errorObserver = nil
        statusObserver?.cancel(); statusObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        if let player, let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        player?.pause(); player = nil
    }

    private func tearDown() { tearDownPlayerOnly() }
}

