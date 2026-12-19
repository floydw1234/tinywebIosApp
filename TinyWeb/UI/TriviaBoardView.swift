import SwiftUI

/// Trivia night at the table: ten questions, everyone
/// answers on their own phone, the round closes when the
/// last answer lands (or anyone closes it after thirty
/// seconds). Scores are the fold's — every phone agrees.
struct TriviaBoardView: View {
    let model: AppModel
    let game: FoldedGame

    @State private var closeEnabled = false

    private var mySeat: Int? {
        guard let me = model.myPubkeyHex else { return nil }
        return game.players.firstIndex {
            $0.caseInsensitiveCompare(me) == .orderedSame
        }
    }

    var body: some View {
        if let t = game.trivia {
            VStack(alignment: .leading, spacing: 14) {
                scoreboard(t)
                if t.isOver {
                    overLine(t)
                } else if let question = t.currentQuestion {
                    questionCard(t, question: question)
                }
            }
            .task(id: t.round) {
                closeEnabled = false
                try? await Task.sleep(for: .seconds(30))
                closeEnabled = true
            }
        } else {
            Text("This trivia game did not fold — the questions are lost, but the company is still good.")
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func scoreboard(_ t: TriviaState) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Scores").font(.headline)
            ForEach(Array(game.players.indices), id: \.self) { seat in
                HStack {
                    Text(model.userName(forPubkeyHex: game.players[seat]))
                    if seat == mySeat {
                        Text("(you)").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("\(t.scores[seat])").fontWeight(.semibold)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }

    private func overLine(_ t: TriviaState) -> some View {
        Group {
            if let winner = t.winnerSeat {
                Label("\(model.userName(forPubkeyHex: game.players[winner])) wins the night!",
                      systemImage: "trophy.fill")
                    .font(.headline).foregroundStyle(.orange)
            } else {
                Label("A tie at the top — the night is shared.",
                      systemImage: "equal.circle")
                    .font(.headline)
            }
        }
    }

    @ViewBuilder
    private func questionCard(_ t: TriviaState, question: TriviaQuestion) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Question \(t.round + 1) of \(Trivia.questionCount)")
                .font(.caption).foregroundStyle(.secondary)
            Text(question.q).font(.title3).fontWeight(.semibold)
            let myAnswer = mySeat.map { t.answers[t.round][$0] } ?? -1
            ForEach(Array(question.choices.indices), id: \.self) { i in
                Button {
                    Task { await model.gameRoom.postTriviaAnswer(game: game, choice: i) }
                } label: {
                    HStack {
                        Text(question.choices[i])
                        Spacer()
                        if myAnswer == i {
                            Image(systemName: "checkmark.circle.fill")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.glass)
                .disabled(myAnswer >= 0)
            }
            HStack {
                Text("\(t.answeredCount) of \(game.players.count) answered")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Close the round") {
                    Task { await model.gameRoom.postTriviaClose(game: game) }
                }
                .font(.caption)
                .disabled(!closeEnabled)
            }
            if !closeEnabled {
                Text("The round can be closed once thirty seconds are up — or as soon as everyone has answered.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }
}
