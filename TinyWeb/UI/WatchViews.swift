import AVKit
import Combine
import SwiftUI

/// Layout constants for the Watch shelf grid. Two flexible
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

/// Watch: the living-room TV shelf. Continue Watching first,
/// then Movies, then Shows grouped by show and season. Plain
/// poster/title grid — no recommendations, no autoplay.
struct WatchView: View {
    @ObservedObject var model: AppModel
    @State private var selectedItem: NodeWatchItem?

    private let columns = WatchLayout.columns

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ErrorBanner(model: model)
                    if model.watchItems.isEmpty {
                        ContentUnavailableView(
                            "Nothing to Watch Yet",
                            systemImage: "tv.slash",
                            description: Text("Movies and shows added to the family box will appear here.")
                        )
                    } else {
                        continueSection
                        moviesSection
                        showsSection
                    }
                }
                .padding()
            }
            .refreshable { await model.loadWatch() }
        }
        .navigationTitle("Watch")
        .task { await model.loadWatch() }
        .fullScreenCover(item: $selectedItem) { item in
            WatchPlayerView(model: model, item: item)
        }
    }

    @ViewBuilder
    private var continueSection: some View {
        let rows = model.continueWatching
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Continue Watching").font(.title3).bold()
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(rows, id: \.item.item_id) { row in
                        WatchTile(model: model, item: row.item, progress: row.progress) {
                            selectedItem = row.item
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var moviesSection: some View {
        let movies = model.watchMovies
        if !movies.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Movies").font(.title3).bold()
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(movies) { item in
                        WatchTile(model: model, item: item, progress: model.watchProgress(for: item)) {
                            selectedItem = item
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var showsSection: some View {
        let shows = model.watchShows
        if !shows.isEmpty {
            VStack(alignment: .leading, spacing: 16) {
                Text("Shows").font(.title3).bold()
                ForEach(shows) { show in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(show.showTitle.isEmpty ? "Show" : show.showTitle)
                            .font(.headline)
                        ForEach(show.seasons, id: \.season) { season in
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Season \(season.season)")
                                    .font(.subheadline).bold()
                                    .foregroundStyle(.secondary)
                                LazyVGrid(columns: columns, spacing: 12) {
                                    ForEach(season.episodes) { item in
                                        WatchTile(model: model, item: item, progress: model.watchProgress(for: item)) {
                                            selectedItem = item
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

/// One poster/title tile. Shows the poster when the item has
/// one (fetched whole and cached in memory), else a title tile.
struct WatchTile: View {
    @ObservedObject var model: AppModel
    let item: NodeWatchItem
    var progress: NodeWatchProgress?
    var onTap: () -> Void
    @State private var posterData: Data?

    private var subtitle: String {
        if item.kind == "episode" {
            return "S\(item.season) E\(item.episode)"
        }
        return item.title
    }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 6) {
                RoundedRectangle(cornerRadius: WatchLayout.cornerRadius)
                    .fill(Color.secondary.opacity(0.15))
                    .frame(maxWidth: .infinity)
                    .aspectRatio(WatchLayout.posterAspectRatio, contentMode: .fit)
                    .overlay {
                        if let posterData, let image = UIImage(data: posterData) {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFill()
                        } else {
                            Text(item.title)
                                .font(.subheadline).bold()
                                .multilineTextAlignment(.center)
                                .padding(8)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: WatchLayout.cornerRadius))
                    .clipped()

                Text(item.kind == "episode" ? item.title : item.title)
                    .font(.caption).bold()
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if item.kind == "episode" {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if let progress, progress.position_seconds > 0, !progress.watched {
                    ProgressView(value: Watch.progressFraction(item: item, progress: progress))
                        .tint(.accentColor)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .task(id: item.poster_blob_id) {
            if let cached = model.cachedPosterData(for: item) {
                posterData = cached
            } else {
                posterData = await model.posterData(for: item)
            }
        }
    }
}

/// Native player: streams from the family box with a stream
/// token URL, resumes where this member left off, and saves
/// progress every ~15 seconds, on pause, and on close.
struct WatchPlayerView: View {
    @ObservedObject var model: AppModel
    let item: NodeWatchItem
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var errorText: String?
    @State private var didSeek = false
    @State private var resumePosition: UInt64 = 0
    @State private var lastSavedAt: Date = .distantPast
    @State private var timeObserver: Any?
    @State private var pauseObserver: AnyCancellable?
    @State private var statusObserver: AnyCancellable?

    private var savedPosition: UInt64 {
        Watch.resumePositionSeconds(progress: model.watchProgress(for: item))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let player {
                VideoPlayer(player: player)
                    .ignoresSafeArea()
            } else if let errorText {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle).foregroundStyle(.white)
                    Text(errorText)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                }
                .padding()
            } else {
                ProgressView().tint(.white)
            }
            VStack {
                HStack {
                    Spacer()
                    Button {
                        saveNow()
                        dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title)
                            .foregroundStyle(.white)
                    }
                }
                Spacer()
            }
            .padding()
        }
        .task { await setUp() }
        .onDisappear {
            saveNow()
            tearDown()
        }
    }

    private func setUp() async {
        do {
            // Snapshot the resume position before any progress
            // save can overwrite the model's saved row.
            resumePosition = savedPosition
            let url = try await model.playbackURL(for: item)
            let playerItem = AVPlayerItem(url: url)
            let newPlayer = AVPlayer(playerItem: playerItem)
            player = newPlayer
            pauseObserver = newPlayer.publisher(for: \.timeControlStatus)
                .sink { status in
                    if status == .paused {
                        Task { @MainActor in saveNow() }
                    }
                }
            // Seek as soon as the item is ready, before playing,
            // so playback starts at the saved position.
            statusObserver = playerItem.publisher(for: \.status)
                .sink { status in
                    if status == .readyToPlay {
                        Task { @MainActor in seekIfNeeded() }
                    } else if status == .failed {
                        Task { @MainActor in errorText = "Could not start playback." }
                    }
                }
            // Periodic save (~every 15 s of playback).
            let interval = CMTime(seconds: 1, preferredTimescale: 600)
            timeObserver = newPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { _ in
                Task { @MainActor in
                    if Date().timeIntervalSince(lastSavedAt) >= 15 {
                        saveNow()
                    }
                }
            }
            if resumePosition == 0 {
                didSeek = true
                newPlayer.play()
            }
        } catch {
            errorText = "Could not start playback (\(AppModel.describe(error)))."
        }
    }

    private func seekIfNeeded() {
        guard !didSeek, let player, let currentItem = player.currentItem else { return }
        guard currentItem.status == .readyToPlay else { return }
        didSeek = true
        let target = resumePosition
        if target > 0 {
            player.seek(
                to: CMTime(seconds: Double(target), preferredTimescale: 600),
                toleranceBefore: .zero, toleranceAfter: .zero
            ) { _ in
                Task { @MainActor in player.play() }
            }
        } else {
            player.play()
        }
    }

    private func currentPositionSeconds() -> UInt64 {
        guard let player else { return savedPosition }
        let seconds = player.currentTime().seconds
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return UInt64(seconds)
    }

    private func playerDurationSeconds() -> Double? {
        guard let duration = player?.currentItem?.duration.seconds,
              duration.isFinite, duration > 0 else { return nil }
        return duration
    }

    private func saveNow() {
        // Never save before the resume seek: the position is
        // still ~0 and would overwrite the saved row.
        guard player != nil, didSeek else { return }
        lastSavedAt = Date()
        let position = currentPositionSeconds()
        let duration = playerDurationSeconds()
        let model = model
        let item = item
        Task { await model.saveWatchProgress(item: item, positionSeconds: position, playerDurationSeconds: duration) }
    }

    private func tearDown() {
        pauseObserver?.cancel()
        pauseObserver = nil
        statusObserver?.cancel()
        statusObserver = nil
        if let player, let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        player?.pause()
        player = nil
    }
}
