import AVKit
import Combine
import SwiftUI

/// Layout constants for Watch poster art. Two flexible
/// columns; every poster area is 16:9, sized from the column
/// width so a poster can never widen its tile past the column.
enum WatchLayout {
    static let columnCount = 2
    static let gridSpacing: CGFloat = 12
    static let posterAspectRatio: CGFloat = 16.0 / 9.0
    static let cornerRadius: CGFloat = 12

    static var columns: [GridItem] {
        Array(
            repeating: GridItem(.flexible(), spacing: gridSpacing),
            count: columnCount
        )
    }

    static func posterHeight(forWidth width: CGFloat) -> CGFloat {
        width / posterAspectRatio
    }
}

/// Watch: the living-room TV. Everything here is watched
/// together — the shelf below is the family's library,
/// listed so everyone can see what there is; putting
/// something on happens on the TV card. There is no solo
/// player (togetherness rule, Nov 19, 2026: if people
/// want to do things alone, they can — just not in
/// tinyweb).
struct WatchView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ErrorBanner(model: model)
                    TVCardView(model: model)
                    if model.watchItems.isEmpty {
                        ContentUnavailableView(
                            "Nothing to Watch Yet",
                            systemImage: "tv.slash",
                            description: Text(Watch.emptyShelfMessage)
                        )
                    } else {
                        shelfList
                    }
                }
                .padding()
            }
            .refreshable { await model.loadWatch(); await model.loadTV() }
        }
        .navigationTitle("Watch")
        .task { await model.loadWatch(); await model.loadTV() }
    }

    /// The library, read-only: titles only. Watching is
    /// on the TV, together.
    private var shelfList: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("On the shelf").font(.title3).bold()
            Text("Everything on the shelf is watched together on the TV.")
                .font(.subheadline).foregroundStyle(.secondary)
            ForEach(model.watchItems) { item in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).font(.headline)
                        Text(item.kind == "episode" ? "\(item.show_title) · S\(item.season) E\(item.episode)" : "Movie")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(10)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }
}

// MARK: - Watch Together (living-room TV)

func formatTVPosition(_ seconds: UInt64) -> String {
    let s = Int(seconds)
    if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) }
    return String(format: "%d:%02d", s / 60, s % 60)
}

/// Library picker for putting something on / changing the TV.
struct TVLibraryPicker: View {
    @ObservedObject var model: AppModel
    var title: String
    var onPick: (NodeWatchItem) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(model.watchItems) { item in
                Button {
                    onPick(item)
                    dismiss()
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).font(.headline)
                            Text(item.kind == "episode" ? "\(item.show_title) · S\(item.season) E\(item.episode)" : "Movie")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "play.circle")
                    }
                }
                .buttonStyle(.plain)
            }
            .navigationTitle(title)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .task { if model.watchItems.isEmpty { await model.loadWatch() } }
        }
    }
}

/// The one living-room TV. Off: put something on. On: what's
/// playing, who holds the remote, who's on the couch; tap to join.
struct TVCardView: View {
    @ObservedObject var model: AppModel
    @State private var showPicker = false
    @State private var showPlayer = false
    @State private var posterData: Data?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "tv").font(.title3)
                Text("Living Room TV").font(.headline)
                Spacer()
                if model.tvIsOn {
                    TimelineView(.periodic(from: Date(), by: 1)) { context in
                        Text(model.tvIsStandingBy(now: context.date) ? "Standing by" : (model.tvState?.status == "playing" ? "Playing" : "Paused"))
                            .font(.caption).bold().foregroundStyle(.secondary)
                    }
                }
            }
            if model.tvIsOn, let state = model.tvState {
                Button { showPlayer = true } label: {
                    HStack(spacing: 12) {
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
                        VStack(alignment: .leading, spacing: 3) {
                            Text(model.tvItem?.title ?? "On TV").font(.subheadline).bold().lineLimit(2)
                            TimelineView(.periodic(from: Date(), by: 1)) { context in
                                VStack(alignment: .leading, spacing: 3) {
                                    if let standby = model.tvStandingByText(now: context.date) {
                                        Text(standby).font(.caption).bold().foregroundStyle(.secondary)
                                    }
                                    Text(formatTVPosition(model.tvDisplayPosition(now: context.date)))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Text("Remote: \(model.userName(forPubkeyHex: state.remote_member_pubkey))")
                                .font(.caption).foregroundStyle(.secondary)
                            if !model.couchSeats.isEmpty {
                                Text("On the couch: \(model.couchMemberNames().joined(separator: ", "))")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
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
            if let notice = model.tvNotice {
                Text(notice).font(.caption).foregroundStyle(.orange)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
        .task { await model.loadTV() }
        .task(id: model.tvItem?.poster_blob_id) {
            if let item = model.tvItem { posterData = await model.posterData(for: item) }
        }
        .sheet(isPresented: $showPicker) {
            TVLibraryPicker(model: model, title: "Put on the TV") { item in
                Task {
                    await model.turnOnTV(item: item)
                    if model.tvIsOn { showPlayer = true }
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
                if model.couchChatLines.isEmpty {
                    Text("Nothing said yet.").font(.caption).foregroundStyle(.white.opacity(0.6))
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(model.couchChatLines) { line in
                                HStack(alignment: .top, spacing: 6) {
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
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(12)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
    }

    private func send() {
        let text = draft
        draft = ""
        Task { await model.sendCouchChat(text: text) }
    }
}

/// Synced TV player: mirrors the TV state, resyncs on version
/// change or >2s drift, seats you on the couch, and (for the
/// remote holder) publishes transport. Also saves personal
/// progress like solo watching.
struct TVPlayerView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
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
    @State private var endObserver: NSObjectProtocol?

    private var item: NodeWatchItem? { model.tvItem }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                playerArea
                controls
            }
            VStack {
                HStack {
                    Spacer()
                    Button {
                        saveNow()
                        dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill").font(.title).foregroundStyle(.white)
                    }
                }
                Spacer()
            }
            .padding()
        }
        .task { await setUp() }
        .task { await pollLoop() }
        .task { await seatHeartbeatLoop() }
        .onChange(of: model.tvState?.updated_at) { _, _ in resync() }
        .onChange(of: model.tvState?.session_id) { _, _ in Task { await reloadIfItemChanged() } }
        .onChange(of: model.tvState?.item_id) { _, _ in Task { await reloadIfItemChanged() } }
        .onDisappear {
            saveNow()
            tearDown()
            Task { await model.setCouchSeat(seated: false) }
        }
        .sheet(isPresented: $showPicker) {
            TVLibraryPicker(model: model, title: "Change what's on") { picked in
                Task { await model.changeTVItem(item: picked) }
            }
        }
    }

    @ViewBuilder
    private var playerArea: some View {
        if let player {
            VideoPlayer(player: player)
                .frame(maxHeight: .infinity)
        } else if let errorText {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.white)
                Text(errorText).foregroundStyle(.white).multilineTextAlignment(.center)
            }
            .padding()
            .frame(maxHeight: .infinity)
        } else {
            ProgressView().tint(.white).frame(maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let notice = model.tvNotice {
                Text(notice).font(.caption).foregroundStyle(.orange)
                    .task(id: notice) {
                        try? await Task.sleep(nanoseconds: 4_000_000_000)
                        if model.tvNotice == notice { model.tvNotice = nil }
                    }
            }
            if let request = model.pendingRemoteRequest {
                HStack(spacing: 8) {
                    Text("\(model.userName(forPubkeyHex: request.member_pubkey)) asked for the remote")
                        .font(.caption).foregroundStyle(.white)
                    Spacer()
                    Button("Pass") {
                        Task { await model.passTVRemote(toMemberHex: request.member_pubkey) }
                    }
                    .buttonStyle(.glassProminent)
                    .font(.caption)
                }
                .padding(10)
                .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
            }
            if let state = model.tvState, model.tvIsOn {
                HStack(spacing: 6) {
                    Text(item?.title ?? "On TV").font(.subheadline).bold().foregroundStyle(.white).lineLimit(1)
                    Spacer()
                    TimelineView(.periodic(from: Date(), by: 1)) { context in
                        HStack(spacing: 6) {
                            if let standby = model.tvStandingByText(now: context.date) {
                                Text(standby).font(.caption).bold().foregroundStyle(.white.opacity(0.7))
                            } else {
                                Text(state.status == "playing" ? "Playing" : "Paused").font(.caption).foregroundStyle(.white.opacity(0.7))
                            }
                            Text(formatTVPosition(model.tvDisplayPosition(now: context.date))).font(.caption).foregroundStyle(.white.opacity(0.7))
                        }
                    }
                }
                if model.iHoldTVRemote {
                    HStack(spacing: 12) {
                        Button {
                            let playing = state.status != "playing"
                            Task { await model.setTVPlaying(playing, positionSeconds: UInt64(max(player?.currentTime().seconds ?? Double(model.tvLivePosition()), 0))) }
                        } label: {
                            Image(systemName: state.status == "playing" ? "pause.fill" : "play.fill").font(.title2)
                        }
                        Slider(value: $seekValue, in: 0...Double(max(item?.runtime_seconds ?? 3600, 1)), onEditingChanged: { editing in
                            isSeeking = editing
                            if !editing {
                                player?.seek(to: CMTime(seconds: seekValue, preferredTimescale: 600))
                                Task { await model.seekTV(to: UInt64(seekValue)) }
                            }
                        })
                        Menu {
                            Button("Change what's on") { showPicker = true }
                            Button("Turn TV off", role: .destructive) {
                                Task { await model.turnOffTV(); dismiss() }
                            }
                        } label: { Image(systemName: "ellipsis.circle").font(.title3) }
                    }
                    .foregroundStyle(.white)
                } else {
                    HStack(spacing: 10) {
                        Button { Task { await model.askForTVRemote() } } label: {
                            Label("Ask for the remote", systemImage: "hand.raised")
                        }
                        .buttonStyle(.glass)
                        Menu {
                            Button("Take the remote") { Task { await model.takeTVRemote() } }
                        } label: { Image(systemName: "ellipsis.circle").font(.title3) }
                        Spacer()
                        Text("Remote: \(model.userName(forPubkeyHex: state.remote_member_pubkey))")
                            .font(.caption).foregroundStyle(.white.opacity(0.7))
                    }
                    .foregroundStyle(.white)
                }
                couchList(state: state)
            }
            CouchChatStrip(model: model)
        }
        .padding(14)
        .background(Color.black.opacity(0.85))
    }

    @ViewBuilder
    private func couchList(state: NodeTVState) -> some View {
        if !model.couchSeats.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("On the couch").font(.caption).bold().foregroundStyle(.white.opacity(0.8))
                ForEach(model.couchSeats) { seat in
                    HStack {
                        Text(model.userName(forPubkeyHex: seat.member_pubkey)).font(.caption).foregroundStyle(.white)
                        if seat.member_pubkey == state.remote_member_pubkey {
                            Text("· remote").font(.caption).foregroundStyle(.white.opacity(0.6))
                        }
                        Spacer()
                        if model.iHoldTVRemote && seat.member_pubkey != model.myPubkeyHex {
                            Button("Pass remote") {
                                Task { await model.passTVRemote(toMemberHex: seat.member_pubkey) }
                            }
                            .font(.caption)
                        }
                    }
                }
            }
        }
    }

    // MARK: Playback sync

    private func setUp() async {
        if model.watchItems.isEmpty { await model.loadWatch() }
        await model.loadTV()
        await model.setCouchSeat(seated: true)
        await model.loadCouchChat(reset: true)
        guard model.tvIsOn else { errorText = "The TV is off."; return }
        await startPlayerForCurrentItem()
    }

    private func startPlayerForCurrentItem() async {
        guard let current = item else { errorText = "That item isn't on the shelf here."; return }
        do {
            tearDownPlayerOnly()
            didSeek = false
            currentItemId = current.item_id
            let url = try await model.playbackURL(for: current)
            let playerItem = AVPlayerItem(url: url)
            let newPlayer = AVPlayer(playerItem: playerItem)
            player = newPlayer
            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime, object: playerItem, queue: .main
            ) { _ in
                Task { @MainActor in
                    newPlayer.pause()
                    model.reevaluateTVStandbyAutoOff()
                }
            }
            statusObserver = playerItem.publisher(for: \.status)
                .sink { status in
                    if status == .readyToPlay { Task { @MainActor in seekToLiveAndMatch() } }
                    else if status == .failed { Task { @MainActor in errorText = "Could not start playback." } }
                }
            let interval = CMTime(seconds: 1, preferredTimescale: 600)
            timeObserver = newPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
                Task { @MainActor in
                    if !isSeeking { seekValue = time.seconds.isFinite ? time.seconds : 0 }
                    if Date().timeIntervalSince(lastSavedAt) >= 15 { saveNow() }
                }
            }
        } catch {
            errorText = "Could not start playback. \(FriendlyError.message(for: error))"
        }
    }

    private func reloadIfItemChanged() async {
        guard model.tvIsOn else {
            player?.pause()
            dismiss()
            return
        }
        guard let current = item, current.item_id != currentItemId else { resync(); return }
        await startPlayerForCurrentItem()
    }

    private func seekToLiveAndMatch() {
        guard let player, let state = model.tvState else { return }
        let live = model.tvDisplayPosition()
        didSeek = true
        player.seek(to: CMTime(seconds: Double(live), preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { _ in
            Task { @MainActor in
                if model.tvIsStandingBy() { player.pause() }
                else if state.status == "playing" { player.play() } else { player.pause() }
            }
        }
    }

    /// Poll-driven resync: match play/pause, seek when drifted.
    private func resync() {
        guard let player, let state = model.tvState, didSeek else { return }
        guard model.tvIsOn else { player.pause(); return }
        guard state.item_id == currentItemId else { return }
        if model.tvIsStandingBy() { player.pause(); return }
        let live = Double(model.tvLivePosition())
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
            let before = model.tvState?.updated_at
            await model.loadTV()
            await model.loadCouchChat()
            if model.tvState?.updated_at != before { resync() } else { resync() }
            if !model.tvIsOn && currentItemId != nil { dismiss(); return }
        }
    }

    private func seatHeartbeatLoop() async {
        while !Task.isCancelled {
            do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
            if Task.isCancelled { return }
            await model.setCouchSeat(seated: true)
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
        Task { await model.saveWatchProgress(item: current, positionSeconds: position,
                                             playerDurationSeconds: (duration?.isFinite == true && (duration ?? 0) > 0) ? duration : nil) }
    }

    private func tearDownPlayerOnly() {
        statusObserver?.cancel(); statusObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        if let player, let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        player?.pause(); player = nil
    }

    private func tearDown() { tearDownPlayerOnly() }
}
