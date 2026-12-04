import PhotosUI
import SwiftUI
import UIKit

/// One photo's image: the loaded picture, a failure with
/// retry, or a spinner while it loads. Owns the fetch.
struct PhotoImageView: View {
    @ObservedObject var model: AppModel
    let blobIdHex: String

    var body: some View {
        Group {
            if let image = model.wallPhotoImage(for: blobIdHex) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 20))
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
            } else if model.wallPhotoFailed(blobIdHex) {
                RoundedRectangle(cornerRadius: 20)
                    .fill(Color.secondary.opacity(0.12))
                    .frame(height: 220)
                    .overlay {
                        VStack(spacing: 8) {
                            Text("This photo couldn't load.")
                                .font(.subheadline).foregroundStyle(.secondary)
                            Button("Try again") {
                                Task { _ = await model.fetchWallPhotoImage(blobIdHex: blobIdHex) }
                            }
                            .buttonStyle(.glass)
                        }
                    }
            } else {
                RoundedRectangle(cornerRadius: 20)
                    .fill(Color.secondary.opacity(0.12))
                    .frame(height: 220)
                    .overlay {
                        ProgressView()
                    }
            }
        }
        .task(id: blobIdHex) { _ = await model.fetchWallPhotoImage(blobIdHex: blobIdHex) }
    }
}

/// The comment thread for one photo: error line, empty line,
/// then one glass row per comment.
struct PhotoCommentList: View {
    @ObservedObject var model: AppModel
    let blobIdHex: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let message = model.feedCommentErrors[blobIdHex] {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.red)
            }
            if model.feedComments(for: blobIdHex).isEmpty {
                Text("No comments yet")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(model.feedComments(for: blobIdHex)) { comment in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(authorLabel(comment.member_pubkey))
                            .font(.subheadline).bold()
                        Text(AppModel.formatTime(comment.created_at))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text(comment.text)
                        .font(.subheadline)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }

    private func authorLabel(_ pubkeyHex: String) -> String {
        if pubkeyHex.caseInsensitiveCompare(model.myPubkeyHex ?? "") == .orderedSame {
            return "You"
        }
        return model.userName(forPubkeyHex: pubkeyHex)
    }
}

/// Composer for one photo's thread; posts through the model.
struct PhotoCommentComposer: View {
    @ObservedObject var model: AppModel
    let blobIdHex: String
    @State private var commentText = ""
    @State private var posting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Add a comment").font(.subheadline).bold()
            HStack(spacing: 8) {
                TextField("Write a comment", text: $commentText, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)
                Button(posting ? "Posting…" : "Post") {
                    let text = commentText
                    commentText = ""
                    posting = true
                    Task {
                        await model.sendFeedComment(blobIdHex: blobIdHex, text: text)
                        posting = false
                    }
                }
                .buttonStyle(.glassProminent)
                .disabled(
                    posting
                        || commentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }
        }
    }
}

/// The photo wall: a feed of post cards, newest first.
struct PhotoWallFeedView: View {
    @ObservedObject var model: AppModel
    @State private var showPhotoPicker = false
    @State private var pickedPhotoItem: PhotosPickerItem?
    @State private var pendingImageData: Data?
    @State private var showCaptionSheet = false
    @State private var captionDraft = ""

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if let postError = model.wallPhotoPostError {
                    Text(postError)
                        .font(.subheadline).foregroundStyle(.red)
                }
                if model.wallPosts.isEmpty {
                    if let wallError = model.photoWallError {
                        Text("Photos couldn't load: \(wallError)")
                            .font(.subheadline).foregroundStyle(.red)
                    } else {
                        Text("No photos on the wall yet.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                ForEach(model.wallPosts) { post in
                    PhotoPostCard(model: model, post: post)
                }
            }
            .padding()
        }
        .background(AppBackground())
        .navigationTitle("Photo Wall")
        .task {
            await model.refreshPhotoPosts()
            model.markPhotoWallSeen()
        }
        .refreshable { await model.refreshPhotoPosts() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showPhotoPicker = true
                } label: {
                    Label("Add photo", systemImage: "plus")
                }
                .disabled(model.isPostingWallPhoto)
            }
        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $pickedPhotoItem,
            matching: .images)
        .onChange(of: pickedPhotoItem) { _, item in
            guard let item else { return }
            Task {
                let data = try? await item.loadTransferable(type: Data.self)
                pickedPhotoItem = nil
                // A failed load hands over empty data on
                // purpose: image preparation then fails with
                // the plain unreadable-photo error in the feed
                // instead of the pick failing silently.
                pendingImageData = data ?? Data()
                captionDraft = ""
                showCaptionSheet = true
            }
        }
        .sheet(isPresented: $showCaptionSheet) {
            NavigationStack {
                VStack(alignment: .leading, spacing: 16) {
                    if let pendingImageData, let preview = UIImage(data: pendingImageData) {
                        Image(uiImage: preview)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: 20))
                    }
                    TextField("Add a caption (optional)", text: $captionDraft, axis: .vertical)
                        .lineLimit(1...4)
                        .textFieldStyle(.roundedBorder)
                    Spacer()
                }
                .padding()
                .background(AppBackground())
                .navigationTitle("New Photo")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { showCaptionSheet = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(model.isPostingWallPhoto ? "Posting…" : "Post") {
                            let pending = pendingImageData
                            let caption = captionDraft
                            Task {
                                if let pending {
                                    await model.postWallPhoto(imageData: pending, caption: caption)
                                }
                                showCaptionSheet = false
                            }
                        }
                        .disabled(model.isPostingWallPhoto || pendingImageData == nil)
                    }
                }
            }
        }
    }
}

/// One post on the wall: poster + time header, the photo
/// (tapping opens the detail view), the caption, then the
/// comment thread and composer.
struct PhotoPostCard: View {
    @ObservedObject var model: AppModel
    let post: NodePhotoPost

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(authorLabel(post.poster_member_pubkey))
                    .font(.subheadline).bold()
                Spacer()
                Text(AppModel.formatTime(post.created_at))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            NavigationLink(value: HouseDestination.photo(post.blob_id)) {
                PhotoImageView(model: model, blobIdHex: post.blob_id)
            }
            .buttonStyle(.plain)
            if !post.caption.isEmpty {
                (Text(authorLabel(post.poster_member_pubkey)).bold()
                    + Text(" " + post.caption))
                    .font(.subheadline)
            }
            PhotoCommentList(model: model, blobIdHex: post.blob_id)
            PhotoCommentComposer(model: model, blobIdHex: post.blob_id)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
        .task(id: post.blob_id) {
            await model.loadFeedComments(blobIdHex: post.blob_id)
        }
    }

    private func authorLabel(_ pubkeyHex: String) -> String {
        if pubkeyHex.caseInsensitiveCompare(model.myPubkeyHex ?? "") == .orderedSame {
            return "You"
        }
        return model.userName(forPubkeyHex: pubkeyHex)
    }
}

/// Full-screen photo with the comment thread underneath.
struct PhotoDetailView: View {
    @ObservedObject var model: AppModel
    let post: NodePhotoPost

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                PhotoImageView(model: model, blobIdHex: post.blob_id)
                if !post.caption.isEmpty {
                    (Text(authorLabel(post.poster_member_pubkey)).bold()
                        + Text(" " + post.caption))
                        .font(.subheadline)
                }
                Text("Comments").font(.title3).bold()
                PhotoCommentList(model: model, blobIdHex: post.blob_id)
                PhotoCommentComposer(model: model, blobIdHex: post.blob_id)
            }
            .padding()
        }
        .background(AppBackground())
        .navigationTitle("Photo")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: post.blob_id) {
            await model.loadFeedComments(blobIdHex: post.blob_id)
        }
    }

    private func authorLabel(_ pubkeyHex: String) -> String {
        if pubkeyHex.caseInsensitiveCompare(model.myPubkeyHex ?? "") == .orderedSame {
            return "You"
        }
        return model.userName(forPubkeyHex: pubkeyHex)
    }
}

/// Pure rotation state for the photo-wall slideshow: which
/// post is showing, whether auto-advance is paused, and a
/// timer epoch that bumps on every manual move so the view
/// can restart its sleep and give the new photo a full
/// interval. Kept free of views and timers so the rotation
/// order, wrap-around, pause and timer-reset rules are
/// unit-testable without a screen. Posts stay in the order
/// the feed returns them (newest first); this type only
/// moves an index over that order, it never re-sorts.
struct PhotoWallSlideshow: Equatable {
    /// Seconds each photo stays on the wall.
    static let advanceInterval: TimeInterval = 6

    private(set) var currentIndex: Int = 0
    private(set) var isPaused: Bool = false
    /// Bumped on manual advance/go-back only; the view keys
    /// its auto-advance task on this (plus the paused flag),
    /// so a manual move resets the auto-advance timer.
    private(set) var timerEpoch: Int = 0

    func currentPost(in posts: [NodePhotoPost]) -> NodePhotoPost? {
        guard !posts.isEmpty else { return nil }
        return posts[min(max(currentIndex, 0), posts.count - 1)]
    }

    /// Auto-advance one step, wrapping to the start at the
    /// end. A paused wall never moves on a tick.
    mutating func tick(count: Int) {
        guard !isPaused, count > 0 else { return }
        currentIndex = Self.nextIndex(after: currentIndex, count: count)
    }

    /// Manual advance: move one step (wrapping) and reset
    /// the auto-advance timer, paused or not.
    mutating func advance(count: Int) {
        guard count > 0 else { currentIndex = 0; return }
        currentIndex = Self.nextIndex(after: currentIndex, count: count)
        timerEpoch += 1
    }

    /// Manual go-back: move one step back (wrapping from
    /// the first photo to the last) and reset the timer.
    mutating func goBack(count: Int) {
        guard count > 0 else { currentIndex = 0; return }
        let normalized = ((currentIndex % count) + count) % count
        currentIndex = (normalized - 1 + count) % count
        timerEpoch += 1
    }

    mutating func togglePause() { isPaused.toggle() }

    mutating func setPaused(_ paused: Bool) { isPaused = paused }

    /// Keep the index valid when the post count changes
    /// (a refresh shrinking the wall must not strand it).
    mutating func clamp(count: Int) {
        if count <= 0 {
            currentIndex = 0
        } else if currentIndex >= count || currentIndex < 0 {
            currentIndex = 0
        }
    }

    private static func nextIndex(after index: Int, count: Int) -> Int {
        let normalized = ((index % count) + count) % count
        return (normalized + 1) % count
    }
}

/// The wall itself: a full-screen slideshow over every
/// household photo post, in feed order. Read-only — it
/// consumes posts and images through exactly the feed's
/// path (`AppModel.refreshPhotoPosts` over
/// `TinyWebClient.getPhotoPosts()` returning
/// `[NodePhotoPost]`, and `PhotoImageView` /
/// `AppModel.fetchWallPhotoImage(blobIdHex:)` over
/// `TinyWebClient.fetchBlob`) and poster names through
/// `AppModel.userName(forPubkeyHex:)`; posting and
/// commenting stay in the feed.
struct PhotoWallSlideshowView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var slideshow = PhotoWallSlideshow()
    @State private var showDetails = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if model.wallPosts.isEmpty {
                emptyState
            } else if let post = slideshow.currentPost(in: model.wallPosts) {
                slide(post)
                    .id(post.id)
                    .transition(.opacity)
            }
            topBar
        }
        .animation(.easeInOut(duration: 0.6), value: slideshow.currentIndex)
        .toolbar(.hidden, for: .navigationBar)
        .task {
            await model.refreshPhotoPosts()
            slideshow.clamp(count: model.wallPosts.count)
        }
        .task(id: timerTaskId) { await runAutoAdvance() }
        .task(id: slideshow.currentPost(in: model.wallPosts)?.blob_id) {
            await prefetchNext()
        }
        .onChange(of: model.wallPosts.count) { _, count in
            slideshow.clamp(count: count)
        }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .sheet(isPresented: $showDetails) {
            if let post = slideshow.currentPost(in: model.wallPosts) {
                PhotoWallSlideDetail(model: model, post: post)
            }
        }
    }

    private var timerTaskId: String {
        "\(slideshow.timerEpoch)|\(slideshow.isPaused)|\(model.wallPosts.count)"
    }

    private func runAutoAdvance() async {
        while !Task.isCancelled {
            try? await Task.sleep(
                nanoseconds: UInt64(PhotoWallSlideshow.advanceInterval * 1_000_000_000))
            if Task.isCancelled { return }
            slideshow.tick(count: model.wallPosts.count)
        }
    }

    private func prefetchNext() async {
        let posts = model.wallPosts
        guard posts.count > 1,
              let current = slideshow.currentPost(in: posts),
              let index = posts.firstIndex(of: current)
        else { return }
        let next = posts[(index + 1) % posts.count]
        _ = await model.fetchWallPhotoImage(blobIdHex: next.blob_id)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.largeTitle)
                .foregroundStyle(.white.opacity(0.7))
            Text("No photos on the wall yet")
                .font(.headline)
                .foregroundStyle(.white)
            if let wallError = model.photoWallError {
                Text("Photos couldn't load: \(wallError)")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.7))
                    .multilineTextAlignment(.center)
            }
        }
        .padding()
    }

    private var topBar: some View {
        VStack {
            HStack(spacing: 10) {
                if slideshow.isPaused && !model.wallPosts.isEmpty {
                    Label("Paused", systemImage: "pause.fill")
                        .font(.caption).bold()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .glassEffect(.regular, in: Capsule())
                        .accessibilityLabel("Paused")
                }
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill").font(.title)
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close photo wall")
            }
            Spacer()
        }
        .padding()
    }

    private func slide(_ post: NodePhotoPost) -> some View {
        ZStack {
            PhotoImageView(model: model, blobIdHex: post.blob_id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            VStack {
                Spacer()
                captionOverlay(post)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { slideshow.togglePause() }
        .gesture(
            DragGesture(minimumDistance: 24)
                .onEnded { value in
                    if value.translation.width <= -40 {
                        slideshow.advance(count: model.wallPosts.count)
                    } else if value.translation.width >= 40 {
                        slideshow.goBack(count: model.wallPosts.count)
                    }
                }
        )
        .onLongPressGesture(minimumDuration: 0.5) { showDetails = true }
    }

    private func captionOverlay(_ post: NodePhotoPost) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(authorLabel(post.poster_member_pubkey))
                .font(.subheadline).bold()
                .foregroundStyle(.white)
            if !post.caption.isEmpty {
                Text(post.caption)
                    .font(.headline)
                    .foregroundStyle(.white)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
        .padding(.horizontal)
        .padding(.bottom, 28)
    }

    private func authorLabel(_ pubkeyHex: String) -> String {
        if pubkeyHex.caseInsensitiveCompare(model.myPubkeyHex ?? "") == .orderedSame {
            return "You"
        }
        return model.userName(forPubkeyHex: pubkeyHex)
    }
}

/// Long-press details for one slide: poster, post time,
/// caption and comment count, reusing the feed's comment
/// list. Read-only — there is no second comment composer
/// in the wall; commenting stays in the feed.
struct PhotoWallSlideDetail: View {
    @ObservedObject var model: AppModel
    let post: NodePhotoPost
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    PhotoImageView(model: model, blobIdHex: post.blob_id)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(authorLabel(post.poster_member_pubkey))
                            .font(.headline)
                        Text(AppModel.formatTime(post.created_at))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if !post.caption.isEmpty {
                            Text(post.caption).font(.subheadline)
                        }
                        Text(commentCountLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    PhotoCommentList(model: model, blobIdHex: post.blob_id)
                }
                .padding()
            }
            .background(AppBackground())
            .navigationTitle("Photo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: post.blob_id) {
                await model.loadFeedComments(blobIdHex: post.blob_id)
            }
        }
    }

    private var commentCountLabel: String {
        post.comment_count == 1
            ? "1 comment"
            : "\(post.comment_count) comments"
    }

    private func authorLabel(_ pubkeyHex: String) -> String {
        if pubkeyHex.caseInsensitiveCompare(model.myPubkeyHex ?? "") == .orderedSame {
            return "You"
        }
        return model.userName(forPubkeyHex: pubkeyHex)
    }
}
