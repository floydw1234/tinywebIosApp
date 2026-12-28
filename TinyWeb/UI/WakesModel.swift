import Foundation
import os

/// What a wake needs from the family it may be a call for.
@MainActor
protocol WakesHost: CallHost {
    var storeFatalMessage: String? { get }
    var configuration: TinyWebClientConfiguration { get }
    var users: [NodeUser] { get }
    var calls: CallsModel { get }
    func buildSignedClient()
    func tookUsers(_ fetched: [NodeUser])
}

extension AppModel: WakesHost {}

/// Waking the phone for one family: the push tokens its box holds,
/// and what a wake turns out to be.
@MainActor
final class WakesModel: CallFeature {
    weak var host: (any WakesHost)?
    var callHost: (any CallHost)? { host }
    private var storeFatalMessage: String? { host?.storeFatalMessage }

    /// Tokens that arrived before enrollment existed; registered
    /// as soon as a signed client is built.
    private var pendingPushTokens: [PushPlatform: String] = [:]

    /// A token arrived or rotated. Kept until enrollment
    /// exists, then registered with the box; before that there is
    /// nobody to register as.
    func pushTokenUpdated(_ hex: String, for platform: PushPlatform = .calls) {
        pendingPushTokens[platform] = hex
        VoIPPushManager.log.info("Push token pending registration, prefix \(PushWake.tokenPrefix(hex), privacy: .public)")
        registerPendingPushToken()
    }

    func pushTokenInvalidated() {
        pendingPushTokens[.calls] = nil
        guard let client = signedClient else { return }
        Task {
            do {
                try await client.unregisterPushToken()
                VoIPPushManager.log.info("Push registration removed after token invalidation")
            } catch {
                VoIPPushManager.log.error("Push unregister failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// This family is connected: its box gets the phone's tokens.
    func registerCurrentPushToken() {
        if let hex = voIPPushManager?.currentTokenHex { pendingPushTokens[.calls] = hex }
        if let hex = voIPPushManager?.noticeTokenHex { pendingPushTokens[.notices] = hex }
        guard !pendingPushTokens.isEmpty else { return }
        registerPendingPushToken()
    }

    /// Registers the pending tokens when a signed client exists;
    /// a no-op before enrollment. Failures are logged, never
    /// shown — the next launch or token change retries.
    private func registerPendingPushToken() {
        guard storeFatalMessage == nil else {
            VoIPPushManager.log.error("Push registration refused: family store could not be opened")
            return
        }
        guard let client = signedClient else { return }
        for (platform, hex) in pendingPushTokens {
            Task {
                do {
                    try await client.registerPushToken(tokenHex: hex, platform: platform)
                    VoIPPushManager.log.info("Push token registered for \(platform.rawValue, privacy: .public), prefix \(PushWake.tokenPrefix(hex), privacy: .public)")
                } catch {
                    VoIPPushManager.log.error("Push register failed for \(platform.rawValue, privacy: .public): \(FriendlyError.detail(for: error), privacy: .public)")
                }
            }
        }
    }

    /// Runs one wake-window operation with a hard timeout:
    /// whichever finishes first wins, and a timeout throws so
    /// the caller falls back to a placeholder report in time.
    private func withWakeTimeout<T>(
        _ operation: @escaping () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(
                    nanoseconds: UInt64(PushWake.wakeFetchTimeoutSeconds * 1_000_000_000))
                throw TinyWebClientError.transport("wake fetch timed out")
            }
            guard let first = try await group.next() else {
                throw TinyWebClientError.transport("wake fetch timed out")
            }
            group.cancelAll()
            return first
        }
    }

    /// One VoIP wake as this family alone sees it. `PhoneModel`
    /// runs the same two halves across every family.
    func handleVoIPWake() async -> WakeDecision {
        guard let signals = await fetchWakeSignals() else { return .reportPlaceholder }
        return await ringFromWake(signals)
    }

    /// First half of a wake: the call signals waiting at this
    /// family's box, or nil when it could not be asked.
    func fetchWakeSignals() async -> [NodeCallSignal]? {
        Logger.calls.info("Wake received in the app at \(Date().timeIntervalSince1970, privacy: .public)")
        // Unreadable store: refuse before any identity read or wire
        // fetch. CallKit still requires a report inside the wake
        // window, so the refusal takes the placeholder form.
        guard storeFatalMessage == nil else {
            VoIPPushManager.log.error("Wake refused: family store could not be opened; reporting a placeholder call")
            Logger.calls.error("Wake refused on family-store fatal; reporting a placeholder call")
            return nil
        }
        // Can this woken process read its own identity? The
        // Keychain class is after-first-unlock, so a normally
        // locked phone can; log the answer either way and never
        // let a failure here decline anything.
        let keysReadable: Bool
        do {
            _ = try activeIdentity()
            keysReadable = true
        } catch {
            keysReadable = false
            Logger.calls.error("Identity keys not readable on wake: \(error.localizedDescription, privacy: .public)")
        }
        Logger.calls.info("Identity keys readable on wake: \(keysReadable, privacy: .public)")
        // A VoIP cold launch can reach the wake before
        // bootstrap built the signed client; build it here
        // instead of reporting a placeholder over a real invite.
        if signedClient == nil {
            host?.buildSignedClient()
        }
        guard let client = signedClient else {
            let why = host?.configuration.baseURL == nil
                ? "with no family box URL configured"
                : "before enrollment"
            VoIPPushManager.log.info("Wake arrived \(why, privacy: .public); fetched 0 signals, 0 invites; reporting a placeholder call")
            Logger.calls.info("Wake found no signed connection; reporting a placeholder call")
            return nil
        }
        // Pending list from the ring window, never the poll
        // cursor (the launch/foreground poll may already have
        // advanced past the invite that caused this wake) and
        // never since 0: unbounded history work inside the VoIP
        // window grows with the box's signal history. The fetch
        // is also time-bounded; on expiry the wake reports a
        // placeholder instead of arriving late at CallKit.
        let wakeSince = Calls.coldStartPollCursor(
            now: UInt64(Date().timeIntervalSince1970))
        let signals: [NodeCallSignal]
        do {
            signals = genuine(try await withWakeTimeout {
                try await client.getCallSignals(since: wakeSince)
            })
        } catch {
            VoIPPushManager.log.error("Wake signal fetch failed: fetched 0 signals, 0 invites; \(error.localizedDescription, privacy: .public)")
            Logger.calls.error("Wake signal fetch failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        if host?.users.isEmpty == true,
           let fetched = try? await withWakeTimeout({ try await client.getUsers() }) {
            host?.tookUsers(fetched)
        }
        return signals
    }

    /// Second half: feeds a live invite to the call engine so a
    /// CallKit answer can accept it, and decides what CallKit shows.
    func ringFromWake(_ signals: [NodeCallSignal]) async -> WakeDecision {
        // Any active phase counts as "this call is already
        // ours": a wake that re-delivers its invite while it
        // rings, connects, or is live must attach, never feed
        // the invite again as a new (busy) call.
        let ringingCallId: String? = host?.calls.ongoingCallIdHex
        // Judge freshness when the list is in hand, not when
        // the wake arrived: cold-start network time must not
        // eat the ring window.
        let now = UInt64(Date().timeIntervalSince1970)
        let evaluation = PushWake.evaluate(
            signals: signals, users: host?.users ?? [], now: now,
            ringingCallId: ringingCallId, myMemberHex: myPubkeyHex)
        VoIPPushManager.log.info("Wake decision: \(evaluation.logSummary, privacy: .public)")
        let decision = evaluation.decision
        switch decision {
        case .suppressDuplicate(let callId):
            // Already ringing in-app is ringable by definition:
            // that call is the wake's call, so leave the engine
            // and its ring exactly as they are.
            VoIPPushManager.log.info("Wake duplicates the in-app ring for call \(String(callId.prefix(8)), privacy: .public); attaching to the ringing call")
            Logger.calls.info("Wake duplicates active call \(String(callId.prefix(8)), privacy: .public); leaving it alone, no new ring and no decline")
            return decision
        case .reportPlaceholder:
            VoIPPushManager.log.info("Wake found no live call waiting; reporting a placeholder call")
            return decision
        case .reportInvite(let callId, _, _):
            // Only a call the engine actually rings may go to
            // CallKit with the caller's name on it.
            if await host?.calls.ring(callId: callId, from: signals) == true { return decision }
            let phaseName = host.map { String(describing: $0.calls.callPhase) } ?? "gone"
            VoIPPushManager.log.info("Wake invite was not ringable; reporting a placeholder call (call \(String(callId.prefix(8)), privacy: .public), phase \(phaseName, privacy: .public))")
            return .reportPlaceholder
        }
    }

    /// Foreground/background transitions from the scene. In the
    /// foreground the in-app screen is the one ring; leaving the
    /// foreground with a call still ringing presents the bound
    /// CallKit call so the lock screen rings the same call.
    func setAppActive(_ active: Bool) {
        voIPPushManager?.isAppActive = active
        if active {
            // Retry a push registration that failed earlier
            // (logged in registerPendingPushToken, never shown).
            registerPendingPushToken()
        } else {
            voIPPushManager?.appDidEnterBackground()
        }
    }

    /// What happened for this person since `after`, from this family's
    /// box, or nil when it could not be asked. Like a call wake, it can
    /// come before bootstrap has built the signed client.
    func fetchNotices(after: Int64?) async -> NoticesResponse? {
        guard storeFatalMessage == nil else { return nil }
        if signedClient == nil { host?.buildSignedClient() }
        do {
            guard let client = signedClient else { throw BoxRequestError.notConnected }
            return try await withWakeTimeout { try await client.takeNotices(after: after) }
        } catch {
            VoIPPushManager.log.error("Asking the family box what is new failed: \(FriendlyError.detail(for: error), privacy: .public)")
            return nil
        }
    }
}
