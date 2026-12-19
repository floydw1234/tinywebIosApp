import PencilKit
import SwiftUI

/// Pictionary and charades at the table — one board, two
/// ways to perform. The performer sees the prompt (and,
/// for pictionary, the drawing pad); everyone else
/// guesses in writing. Charades is acted out on the lobby
/// video — this board carries the prompt and the guesses.
struct PromptGameBoardView: View {
    let model: AppModel
    let game: FoldedGame

    @State private var canvasView = PKCanvasView()
    @State private var guess = ""
    @State private var sending = false
    @State private var drawingImage: UIImage? = nil

    private var isPictionary: Bool { game.gameKind == "pictionary" }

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
        if let pg = game.promptGame {
            VStack(alignment: .leading, spacing: 14) {
                scoreboard(pg)
                if pg.isOver {
                    overLine(pg)
                } else {
                    turnSection(pg)
                }
            }
        } else {
            Text("This game did not fold — the prompts are lost, but the company is still good.")
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func scoreboard(_ pg: PromptGameState) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Scores").font(.headline)
            ForEach(Array(game.players.indices), id: \.self) { seat in
                HStack {
                    Text(name(ofSeat: seat))
                    if seat == mySeat {
                        Text("(you)").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("\(pg.scores[seat])").fontWeight(.semibold)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }

    private func overLine(_ pg: PromptGameState) -> some View {
        Group {
            if let winner = pg.winnerSeat {
                Label("\(name(ofSeat: winner)) wins!",
                      systemImage: "trophy.fill")
                    .font(.headline).foregroundStyle(.orange)
            } else {
                Label("A tie at the top — the glory is shared.",
                      systemImage: "equal.circle")
                    .font(.headline)
            }
        }
    }

    @ViewBuilder
    private func turnSection(_ pg: PromptGameState) -> some View {
        let performer = pg.performerSeat
        let iPerform = mySeat == performer
        VStack(alignment: .leading, spacing: 12) {
            Text("Turn \(pg.turn + 1) of \(pg.prompts.count) — \(iPerform ? "you are" : "\(name(ofSeat: performer)) is") \(isPictionary ? "drawing" : "acting")")
                .font(.caption).foregroundStyle(.secondary)
            if iPerform, let prompt = pg.currentPrompt {
                Text(isPictionary ? "Your word:" : "Your prompt — act it out on the lobby video:")
                    .font(.subheadline).foregroundStyle(.secondary)
                Text(prompt).font(.title2).fontWeight(.bold)
                if isPictionary {
                    TelephoneCanvas(canvasView: $canvasView)
                        .frame(height: 260)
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
                                Task { await model.gameRoom.postPromptDrawing(game: game, png: png) }
                            }
                        } label: {
                            Label("Show the drawing", systemImage: "eye.fill")
                        }
                        .buttonStyle(.glassProminent)
                        .disabled(canvasView.drawing.strokes.isEmpty)
                    }
                    Text("Post the drawing as it grows — everyone watches it take shape.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Button("Give up this turn") {
                    Task { await model.gameRoom.postPromptGiveUp(game: game) }
                }
                .font(.subheadline)
            } else {
                if isPictionary {
                    drawingSection(pg)
                } else {
                    Text("Watch \(name(ofSeat: performer)) on the lobby video and guess what they're acting out.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                HStack {
                    TextField("Your guess…", text: $guess)
                        .textFieldStyle(.roundedBorder)
                    Button("Guess") {
                        let sent = guess
                        sending = true
                        Task {
                            if await model.gameRoom.postPromptGuess(game: game, text: sent), guess == sent { guess = "" }
                            sending = false
                        }
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(sending || guess.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            if !pg.turnGuesses.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Guesses so far").font(.subheadline).fontWeight(.semibold)
                    ForEach(Array(pg.turnGuesses.indices), id: \.self) { i in
                        Text("\(name(ofSeat: pg.turnGuesses[i].seat)): \(pg.turnGuesses[i].text)")
                            .font(.subheadline)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }

    @ViewBuilder
    private func drawingSection(_ pg: PromptGameState) -> some View {
        if let blobId = pg.drawingBlobIdHex {
            Group {
                if let image = drawingImage {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                } else {
                    Text("Fetching the drawing…")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .task(id: blobId) {
                drawingImage = nil
                if let data = await model.gameRoom.fetchPromptDrawing(blobIdHex: blobId) {
                    drawingImage = UIImage(data: data)
                }
            }
        } else {
            Text("The drawing will appear here as soon as it is posted.")
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }
}
