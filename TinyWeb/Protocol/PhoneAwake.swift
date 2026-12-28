import Foundation

/// Whether the app is on the screen of an awake phone, and since when.
///
/// iOS stops an app soon after the phone is locked. Whatever it had asked
/// the box dies on the way, and it hears of that when the phone wakes: a
/// failure that says nothing about the box. The connection may take a
/// moment more to come back. So a failure counts only when the phone was
/// awake, and had been for a moment, from the asking to the end.
public final class PhoneAwake: @unchecked Sendable {
    /// The phone the app runs on; `PhoneModel` tells it.
    public static let shared = PhoneAwake()

    /// How long a phone that just woke gets to find its connection.
    static let settling: TimeInterval = 8
    /// Between one asking and the next.
    static let between: Duration = .seconds(2)

    private let clock: @Sendable () -> Date
    private let pause: @Sendable () async throws -> Void
    private let lock = NSLock()
    /// Nil while the phone sleeps or shows something else.
    private var since: Date? = .distantPast

    init(
        clock: @escaping @Sendable () -> Date = { Date() },
        pause: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: PhoneAwake.between) }
    ) {
        self.clock = clock
        self.pause = pause
    }

    private var awakeSince: Date? { lock.lock(); defer { lock.unlock() }; return since }

    func set(_ awake: Bool) {
        let now = clock()
        lock.lock(); defer { lock.unlock() }
        if !awake { since = nil } else if since == nil { since = now }
    }

    var isAwake: Bool { awakeSince != nil }

    /// Awake for long enough that a failure now is the box's or the
    /// network's, not the sleep's.
    var hasSettled: Bool { !mayHaveCutOff(askedAt: clock()) }

    private func mayHaveCutOff(askedAt: Date) -> Bool {
        guard let since = awakeSince else { return true }
        return askedAt < since.addingTimeInterval(Self.settling)
    }

    /// A plain read, asked again for as long as its failure can be the
    /// sleep's. `isLost`: the failure is one of a lost connection; every
    /// other one is thrown at once. One begun while the app isn't on the
    /// screen, as for a push, never waits: iOS gives that little time.
    /// `ask` hears whether it is being asked again.
    func reading<T>(
        isLost: (Error) -> Bool, _ ask: (_ again: Bool) async throws -> T
    ) async throws -> T {
        let onScreen = isAwake
        var again = false
        while true {
            let asked = clock()
            do {
                return try await ask(again)
            } catch {
                guard onScreen, isLost(error), mayHaveCutOff(askedAt: asked) else { throw error }
                // Whoever asked has gone: the failure they had stands.
                guard (try? await pause()) != nil else { throw error }
                again = true
            }
        }
    }
}
