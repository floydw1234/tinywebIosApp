import Foundation

/// The one rule for a read that failed because the box could not be
/// reached, when the app asked by itself or for a screen. What a person
/// does by hand goes through `surface` instead and always says so.
///
/// - Asleep, or only just awake: nothing is said (`PhoneAwake`).
/// - A read that asks again by itself every few seconds says nothing the
///   first time in a row.
/// - Otherwise the message is `boxAway`, apart from `errorMessage`: it goes
///   by itself with the next answer from the box, and what is missing on
///   the screen is read again then.
///
/// Any other failure (the box said no, its certificate is not the one this
/// phone knows) is shown at once, as ever.
extension AppModel {
    /// The read called `read` failed. `warning` begins what is said about a
    /// failure that isn't the box's absence; without one that is an error.
    /// `again` reads it once more when the box is back; nil for what asks
    /// again by itself.
    func couldNotLoad(
        _ error: Error, _ read: String, warning: String?, again: (@MainActor () async -> Void)?
    ) {
        if error is FamilyStoreOpenException { surface(error); return }
        // The person left the screen that was loading.
        if Task.isCancelled {
            RefreshStepContext.record(error: error, message: nil)
            return
        }
        let isAway = FriendlyError.boxIsAway(error)
        // A whole refresh tries again, and says at its end what is missing.
        if RefreshStepContext.capture != nil, isAway || BoxAway.isAskingAgain {
            RefreshStepContext.record(error: error, message: FriendlyError.message(for: error))
            return
        }
        // Asked again because the box had just answered something else:
        // then only this read fails, and asking on would never end.
        if isAway, !BoxAway.isAskingAgain {
            boxWasAway(error, read, again: again)
        } else if let warning {
            warningMessage = "\(warning) \(FriendlyError.message(for: error))"
            RefreshStepContext.record(error: error, message: warningMessage)
        } else {
            surface(error)
        }
    }

    func boxWasAway(_ error: Error, _ read: String, again: (@MainActor () async -> Void)?) {
        if let again { readWhenBoxAnswers[read] = again }
        guard phoneAwake.hasSettled else { return }
        boxMisses += 1
        guard again != nil || boxMisses > 1 else { return }
        boxAway = FriendlyError.message(for: error)
    }

    var phoneAwake: PhoneAwake { signedClient?.awake ?? .shared }

    /// The box answered a request of this family's.
    func boxAnswered() {
        boxAnswers += 1
        boxMisses = 0
        if boxAway != nil { boxAway = nil }
        neighborhoodsOnSameBox.forEach { $0.boxAnswered() }
        guard !readWhenBoxAnswers.isEmpty else { return }
        let reads = readWhenBoxAnswers.values
        readWhenBoxAnswers = [:]
        Task {
            await BoxAway.$isAskingAgain.withValue(true) {
                for read in reads { await read() }
            }
        }
    }
}

enum BoxAway {
    /// This read was asked before, and is asked again because the box is
    /// back. Nobody pressed anything.
    @TaskLocal static var isAskingAgain = false
}
