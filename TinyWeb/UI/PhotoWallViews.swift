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
            if let image = model.photoWall.wallPhotoImage(for: blobIdHex) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 20))
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
            } else if model.photoWall.wallPhotoFailed(blobIdHex) {
                RoundedRectangle(cornerRadius: 20)
                    .fill(Color.secondary.opacity(0.12))
                    .frame(height: 220)
                    .overlay {
                        VStack(spacing: 8) {
                            Text("This photo couldn't load.")
                                .font(.subheadline).foregroundStyle(.secondary)
                            Button("Try again") {
                                Task { _ = await model.photoWall.fetchWallPhotoImage(blobIdHex: blobIdHex) }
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
        .task(id: blobIdHex) { _ = await model.photoWall.fetchWallPhotoImage(blobIdHex: blobIdHex) }
    }
}

/// The comment thread for one photo: error line, empty line,
/// then one glass row per comment.
struct PhotoCommentList: View {
    @ObservedObject var model: AppModel
    let blobIdHex: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let message = model.photoWall.feedCommentErrors[blobIdHex] {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.red)
            }
            if model.photoWall.feedComments(for: blobIdHex).isEmpty {
                Text("No comments yet")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(model.photoWall.feedComments(for: blobIdHex)) { comment in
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
                    let sent = commentText
                    posting = true
                    Task {
                        if await model.photoWall.sendFeedComment(blobIdHex: blobIdHex, text: sent), commentText == sent {
                            commentText = ""
                        }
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

/// Photos: a feed of post cards, newest first.
struct PhotoWallFeedView: View {
    @ObservedObject var model: AppModel
    @State private var showPhotoPicker = false
    @State private var pickedPhotoItem: PhotosPickerItem?
    @State private var pendingImageData: Data?
    @State private var showCaptionSheet = false
    @State private var captionDraft = ""
    @State private var isOnScreen = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if let postError = model.photoWall.wallPhotoPostError {
                    Text(postError)
                        .font(.subheadline).foregroundStyle(.red)
                }
                if model.photoWall.wallPosts.isEmpty {
                    if let wallError = model.photoWall.photoWallError {
                        Text("Photos couldn't load: \(wallError)")
                            .font(.subheadline).foregroundStyle(.red)
                    } else {
                        Text("No photos yet. Add the first one with the plus.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                ForEach(model.photoWall.wallPosts) { post in
                    PhotoPostCard(model: model, post: post)
                }
            }
            .padding()
        }
        .safeAreaInset(edge: .top) { ErrorBanner(model: model) }
        .background(AppBackground())
        .navigationTitle(AppTab.photos.title)
        .task {
            await model.photoWall.refreshPhotoPosts()
            model.photoWall.markPhotoWallSeen()
        }
        .onAppear { isOnScreen = true }
        .onDisappear { isOnScreen = false }
        // One that arrives while the feed is on screen has been seen
        // too, but not while its tab is behind another one.
        .onChange(of: model.photoWall.wallPosts) {
            if isOnScreen { model.photoWall.markPhotoWallSeen() }
        }
        .refreshable { await model.photoWall.refreshPhotoPosts() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showPhotoPicker = true
                } label: {
                    Label("Add photo", systemImage: "plus")
                }
                .disabled(model.photoWall.isPostingWallPhoto)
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
                    if let postError = model.photoWall.wallPhotoPostError {
                        Text(postError)
                            .font(.subheadline).foregroundStyle(.red)
                    }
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
                        Button(model.photoWall.isPostingWallPhoto ? "Posting…" : "Post") {
                            let pending = pendingImageData
                            let caption = captionDraft
                            Task {
                                // The sheet (and its caption) stays
                                // until the box has the post.
                                if let pending,
                                   await model.photoWall.postWallPhoto(imageData: pending, caption: caption) {
                                    showCaptionSheet = false
                                }
                            }
                        }
                        .disabled(model.photoWall.isPostingWallPhoto || pendingImageData == nil)
                    }
                }
            }
        }
    }
}

/// One post in the feed: poster + time header, the photo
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
            NavigationLink(value: model.destination(.photo(post.blob_id))) {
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
            await model.photoWall.loadFeedComments(blobIdHex: post.blob_id)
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
            await model.photoWall.loadFeedComments(blobIdHex: post.blob_id)
        }
    }

    private func authorLabel(_ pubkeyHex: String) -> String {
        if pubkeyHex.caseInsensitiveCompare(model.myPubkeyHex ?? "") == .orderedSame {
            return "You"
        }
        return model.userName(forPubkeyHex: pubkeyHex)
    }
}
