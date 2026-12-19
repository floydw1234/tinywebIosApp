import Foundation

/// A request that could not even be sent.
public enum BoxRequestError: Error, Equatable {
    /// This phone has no signed connection to its box yet.
    case notConnected
}

/// The one way the app does something on the box for a person.
///
/// A missing connection is a failure like any other: it reaches the
/// same place on screen, in plain words, as a refusal or a timeout.
/// Never `guard let client = signedClient else { return }` in an
/// action: that made a tap do nothing and say nothing (Dec 17, 2026).
extension AppModel {
    /// Runs `work` with the signed client. Any failure goes to
    /// `show`, the screen's own error spot. True when it succeeded.
    @discardableResult
    func request(
        failing show: @MainActor (Error) -> Void,
        _ work: @MainActor (TinyWebClient) async throws -> Void
    ) async -> Bool {
        do {
            guard let client = signedClient else { throw BoxRequestError.notConnected }
            try await work(client)
            return true
        } catch {
            show(error)
            return false
        }
    }

    /// The same, failing into the app-wide error banner.
    @discardableResult
    func request(
        _ work: @MainActor (TinyWebClient) async throws -> Void
    ) async -> Bool {
        await request(failing: { surface($0) }, work)
    }
}
