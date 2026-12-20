import PencilKit
import SwiftUI
import UIKit

/// Drawing telephone: hold a book, see only its last
/// page, add yours — a phrase, or a drawing of the phrase
/// you were handed. When the books come home, everyone
/// reads them all.
struct TelephoneBoardView: View {
    let model: AppModel
    let game: FoldedGame

    @State private var phrase = ""
    @State private var sending = false
    @State private var canvasView = PKCanvasView()

    private var t: TelephoneState? { game.telephone }

    private var mySeat: Int? {
        guard let me = model.myPubkeyHex else { return nil }
        return game.players.firstIndex {
            $0.caseInsensitiveCompare(me) == .orderedSame
        }
    }

    private func name(ofSeat seat: Int) -> String {
        guard game.players.indices.contains(seat) else { return "Someone" }
        return model.userName(forPubkeyHex: game.players[seat])
    }

    var body: some View {
        if let t {
            VStack(alignment: .leading, spacing: 12) {
                if game.finished || t.isComplete {
                    booksSection(t: t)
                } else if let seat = mySeat, let book = t.bookInHand(seat: seat) {
                    myTurnSection(t: t, seat: seat, book: book)
                } else {
                    waitingSection(t: t)
                }
            }
        }
    }

    // MARK: - My turn

    @ViewBuilder
    private func myTurnSection(t: TelephoneState, seat: Int, book: Int) -> some View {
        Text(book == seat
             ? "Your book is in your hands."
             : "You're holding \(name(ofSeat: book))'s book.")
            .font(.headline)
        if let last = t.books[book].last {
            Text(last.isDrawing ? "The last page is a drawing:" : "The last page says:")
                .font(.subheadline).foregroundStyle(.secondary)
            entryView(entry: last, showAuthor: false)
        }
        if t.expectedIsDrawing(book: book) {
            Text("Draw it — the next person has to guess what it is.")
                .font(.subheadline).foregroundStyle(.secondary)
            TelephoneCanvas(canvasView: $canvasView)
                .frame(height: 280)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color(.separator), lineWidth: 1)
                )
            HStack {
                Button("Clear") { canvasView.drawing = PKDrawing() }
                    .buttonStyle(.glass)
                Spacer()
                Button {
                    let size = canvasView.bounds.size
                    if size.width > 0, let png = TelephonePNG.png(
                        from: canvasView.drawing, size: size) {
                        Task { await model.gameRoom.postTelephoneDrawing(game: game, png: png) }
                    }
                } label: {
                    Label("Pass the book", systemImage: "hand.point.right.fill")
                }
                .buttonStyle(.glassProminent)
                .disabled(canvasView.drawing.strokes.isEmpty)
            }
        } else {
            Text(t.books[book].isEmpty
                 ? "Start the book: write a phrase for the next person to draw."
                 : "What is this drawing? Write your best guess — it becomes the next phrase.")
                .font(.subheadline).foregroundStyle(.secondary)
            TextField("A phrase…", text: $phrase, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2)
            HStack {
                Text("\(Telephone.phraseLength(phrase))/\(Telephone.maxPhraseLength)")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button {
                    let sent = phrase
                    sending = true
                    Task {
                        if await model.gameRoom.postTelephonePhrase(game: game, text: sent), phrase == sent { phrase = "" }
                        sending = false
                    }
                } label: {
                    Label("Pass the book", systemImage: "hand.point.right.fill")
                }
                .buttonStyle(.glassProminent)
                .disabled(
                    sending
                        || phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || Telephone.phraseLength(phrase) > Telephone.maxPhraseLength
                )
            }
        }
    }

    // MARK: - Waiting

    private func waitingSection(t: TelephoneState) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("The books are out of your hands right now.", systemImage: "books.vertical")
                .font(.subheadline).foregroundStyle(.secondary)
            ForEach(Array(t.books.indices), id: \.self) { b in
                HStack {
                    Text("\(name(ofSeat: b))'s book")
                    Spacer()
                    Text("\(t.books[b].count) of \(t.playerCount) pages")
                        .foregroundStyle(.secondary)
                }
                .font(.subheadline)
            }
        }
    }

    // MARK: - The books come home

    @ViewBuilder
    private func booksSection(t: TelephoneState) -> some View {
        Text("The books are home — read them all.")
            .font(.headline)
        ForEach(Array(t.books.indices), id: \.self) { b in
            VStack(alignment: .leading, spacing: 8) {
                Text("\(name(ofSeat: b))'s book")
                    .font(.title3).fontWeight(.semibold)
                ForEach(Array(t.books[b].enumerated()), id: \.offset) { _, entry in
                    entryView(entry: entry, showAuthor: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
        }
    }

    @ViewBuilder
    private func entryView(entry: TelephoneEntry, showAuthor: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if entry.isDrawing, let blob = entry.blobIdHex {
                TelephoneDrawingView(model: model, blobIdHex: blob)
            } else if let text = entry.text {
                Text(text)
                    .font(.body)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color(.secondarySystemBackground))
                    )
            }
            if showAuthor {
                Text(entry.isDrawing ? "drawn by \(name(ofSeat: entry.seat))"
                                     : "written by \(name(ofSeat: entry.seat))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// A drawing from the blob store, shown on white — the
/// pages are paper, whatever the phone's theme says.
struct TelephoneDrawingView: View {
    let model: AppModel
    let blobIdHex: String

    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                ProgressView()
                    .frame(height: 120)
            }
        }
        .frame(maxWidth: .infinity)
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .task(id: blobIdHex) {
            if let data = await model.gameRoom.fetchTelephoneDrawing(blobIdHex: blobIdHex) {
                image = UIImage(data: data)
            }
        }
    }
}

/// The drawing pad: black pen on white paper.
struct TelephoneCanvas: UIViewRepresentable {
    @Binding var canvasView: PKCanvasView

    func makeUIView(context: Context) -> PKCanvasView {
        canvasView.drawingPolicy = .anyInput
        canvasView.backgroundColor = .white
        canvasView.tool = PKInkingTool(.pen, color: .black, width: 4)
        return canvasView
    }

    func updateUIView(_ uiView: PKCanvasView, context: Context) {}
}

/// PNG export on a white ground, so a page looks the same
/// on every phone.
enum TelephonePNG {
    static func png(from drawing: PKDrawing, size: CGSize) -> Data? {
        let rect = CGRect(origin: .zero, size: size)
        let img = drawing.image(from: rect, scale: 1)
        let renderer = UIGraphicsImageRenderer(size: size)
        let composed = renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(rect)
            img.draw(at: .zero)
        }
        return composed.pngData()
    }
}
