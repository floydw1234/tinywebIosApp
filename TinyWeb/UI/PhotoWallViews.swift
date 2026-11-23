import SwiftUI
import UIKit

/// Full-screen photo with the comment thread underneath.
struct PhotoDetailView: View {
    @ObservedObject var model: AppModel
    let photoBlobIdHex: String
    @State private var commentText = ""
    @State private var posting = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                photoSection
                commentsSection
                composerSection
            }
            .padding()
        }
        .background(AppBackground())
        .navigationTitle("Photo")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: photoBlobIdHex) {
            model.setOpenPhotoBlobId(photoBlobIdHex)
            await model.loadPhotoComments()
            _ = await model.fetchWallPhotoImage(blobIdHex: photoBlobIdHex)
        }
    }

    @ViewBuilder
    private var photoSection: some View {
        if let image = model.wallPhotoImage(for: photoBlobIdHex) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 20))
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
        } else if model.wallPhotoFailed(photoBlobIdHex) {
            RoundedRectangle(cornerRadius: 20)
                .fill(Color.secondary.opacity(0.12))
                .frame(height: 220)
                .overlay {
                    VStack(spacing: 8) {
                        Text("This photo couldn't load.")
                            .font(.subheadline).foregroundStyle(.secondary)
                        Button("Try again") {
                            Task { _ = await model.fetchWallPhotoImage(blobIdHex: photoBlobIdHex) }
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

    private var commentsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Comments").font(.title3).bold()
            if let message = model.photoCommentError {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.red)
            }
            if model.photoComments.isEmpty {
                Text("No comments yet. Add one below.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(model.photoComments) { comment in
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

    private var composerSection: some View {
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
                        await model.sendPhotoComment(text: text)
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

    private func authorLabel(_ pubkeyHex: String) -> String {
        if pubkeyHex.caseInsensitiveCompare(model.myPubkeyHex ?? "") == .orderedSame {
            return "You"
        }
        return model.userName(forPubkeyHex: pubkeyHex)
    }
}

/// One thumbnail on the living-room strip; opens the detail view.
struct PhotoWallThumb: View {
    @ObservedObject var model: AppModel
    let photo: NodeWallPhoto

    var body: some View {
        NavigationLink(value: HouseDestination.photo(photo.blob_id)) {
            Group {
                if let image = model.wallPhotoImage(for: photo.blob_id) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else if model.wallPhotoFailed(photo.blob_id) {
                    Color.secondary.opacity(0.15)
                        .overlay {
                            Image(systemName: "photo.badge.exclamationmark")
                                .foregroundStyle(.secondary)
                        }
                } else {
                    Color.secondary.opacity(0.15)
                        .overlay { ProgressView().controlSize(.small) }
                }
            }
            .frame(width: 88, height: 88)
            .clipShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .task { _ = await model.fetchWallPhotoImage(blobIdHex: photo.blob_id) }
    }
}