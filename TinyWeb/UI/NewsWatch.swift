import Foundation

/// Looks for news while the app is open, because a push can be late or
/// never come. One look at a time, and none while the app is not on
/// the screen.
///
/// Every 20 seconds, as on Android, each family is asked whether
/// anything happened, one small request; for the one on screen the
/// photo list too, which has no notices. Every third look reads what
/// the dots show without asking first: a kind of news this person
/// turned off has a dot but no notice, and an older box has none.
@MainActor
final class NewsWatch {
    static let interval: Duration = .seconds(20)
    static let readAllEvery = 3

    private weak var phone: PhoneModel?
    private var task: Task<Void, Never>?
    private var looks = 0
    /// Injectable for tests.
    var pause: @MainActor () async throws -> Void = { try await Task.sleep(for: NewsWatch.interval) }

    init(phone: PhoneModel) { self.phone = phone }
    deinit { task?.cancel() }

    func start() {
        guard task == nil else { return }
        task = Task { [weak self, pause] in
            while !Task.isCancelled {
                do { try await pause() } catch { return }
                guard !Task.isCancelled, let self else { return }
                await self.look()
            }
        }
    }

    func stop() { task?.cancel(); task = nil }

    func look() async {
        guard let phone else { return }
        looks += 1
        await phone.checkFamilyOnScreen(readAll: looks % Self.readAllEvery == 0)
        await phone.checkOtherFamilies()
    }
}
