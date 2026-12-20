import Foundation
import os

/// The game-room voice lobby: presence on 177, signaling on
/// 178, audio mesh via `LobbyAudioEngine`. Never touches
/// CallKit, call signals, missed-call notes, or wake pushes.
@MainActor
public final class LobbySession {
    public static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "Lobby")

    public private(set) var isJoined = false
    public private(set) var isMuted = false
    /// Counts each time this phone steps in or out. An occupant list
    /// asked for during an earlier visit says nothing about this one.
    private(set) var visit = 0

    private let clientProvider: () -> TinyWebClient?
    private let identityProvider: () -> TinyWebIdentity?
    private let iceServerResolver: () async -> [IceServerConfig]
    private let onError: (String) -> Void
    /// No longer in the lobby, though nobody asked to leave.
    private let onDropped: (String) -> Void
    private let audio: LobbyAudio
    private let makeVoice: () -> any LobbyVoice
    private let now: () -> Date
    private let retryDelay: Duration
    /// Client+identity captured at join (FamilyStateManifest
    /// brief): every session submit — heartbeat, signals, leave —
    /// goes to the box that was joined, signed by the identity
    /// that joined, even when a family switch lands first. The
    /// providers above are consulted only by `join()`.
    private var joinedClient: TinyWebClient?
    private var joinedIdentity: TinyWebIdentity?

    private var voices: [String: any LobbyVoice] = [:]
    /// When each person last stepped in, as their join record says.
    private var joinTimes: [String: UInt64] = [:]
    private var queuedCandidates: [String: [String]] = [:]
    /// Signals dealt with that the box still hands out.
    private var processedSignalKeys: Set<String> = []
    private var heartbeatTask: Task<Void, Never>?
    private var isJoining = false
    private var isPolling = false
    /// The box had dropped us and we have asked to be let back in.
    private var isComingBack = false
    /// When the box last took a presence record from us.
    private var lastHeard = Date.distantPast
    private var myDeviceHex = ""
    /// Latest occupants from `poll`, used to resolve a signal
    /// recipient's member pubkey (the box requires it on 178).
    private var currentOccupants: [NodeLobbyOccupant] = []

    init(
        client: @escaping () -> TinyWebClient?,
        identity: @escaping () -> TinyWebIdentity?,
        iceServers: @escaping () async -> [IceServerConfig],
        onError: @escaping (String) -> Void,
        onDropped: @escaping (String) -> Void,
        audio: LobbyAudio = .phone,
        makeVoice: @escaping () -> any LobbyVoice = { LobbyAudioEngine() },
        now: @escaping () -> Date = Date.init,
        retryDelay: Duration = .seconds(1)
    ) {
        clientProvider = client
        identityProvider = identity
        iceServerResolver = iceServers
        self.onError = onError
        self.onDropped = onDropped
        self.audio = audio
        self.makeVoice = makeVoice
        self.now = now
        self.retryDelay = retryDelay
    }

    public func join() async throws {
        guard !isJoined, !isJoining else { return }
        guard let client = clientProvider(), let identity = identityProvider() else {
            throw LobbySessionError.notReady
        }
        // Claim the shared audio session once for this join,
        // before any peer engine exists; refused while a call
        // owns it, so lobby and call never fight over it.
        try audio.claim()
        isJoining = true
        visit += 1
        let mine = visit
        do {
            try await enter(client: client, identity: identity)
        } catch {
            if visit == mine {
                isJoining = false
                audio.release()
            }
            throw error
        }
        guard visit == mine else {
            // A call took the audio while the box was answering.
            await Self.sayGoodbye(client: client, identity: identity, onError: onError)
            throw CancellationError()
        }
        isJoining = false
        isJoined = true
        isMuted = false
        joinedClient = client
        joinedIdentity = identity
        myDeviceHex = identity.devicePubkeyHex.lowercased()
        startHeartbeatLoop()
        Self.log.info("Joined game-room lobby")
    }

    /// Tells the box we are stepping in. Whatever it was still holding
    /// for this phone belongs to an earlier visit, perhaps before the
    /// app was closed: answering it would connect to nobody.
    private func enter(client: TinyWebClient, identity: TinyWebIdentity) async throws {
        let old = try await retrying { try await client.getLobbySignals() }
        try await retrying {
            try await client.submitContent(
                LobbyRecords.buildPresenceEnvelope(action: "join", identity: identity))
        }
        processedSignalKeys = Set(old.map(\.dedupeKey))
        lastHeard = now()
    }

    /// A connection that died while the app was away fails the first
    /// request sent on it; the second one opens a new connection.
    @discardableResult
    private func retrying<T>(_ ask: () async throws -> T) async throws -> T {
        do {
            return try await ask()
        } catch where TransportRetry.isRetryable(error) {
            Self.log.error("Lobby request failed, trying again: \(FriendlyError.detail(for: error), privacy: .public)")
            try await Task.sleep(for: retryDelay)
            return try await ask()
        }
    }

    public func leave() async {
        await stepOut()?()
    }

    /// Everything on this phone ends now: voice, audio, heartbeat.
    /// What comes back tells the box, and may take as long as the
    /// network does. Nil when not in the lobby or on the way in.
    public func stepOut() -> (() async -> Void)? {
        guard isJoined || isJoining else { return nil }
        isJoined = false
        isJoining = false
        isComingBack = false
        visit += 1
        heartbeatTask?.cancel()
        heartbeatTask = nil
        hangUpOnEveryone()
        // The one audio teardown for the whole lobby (H19).
        audio.release()
        let (client, identity) = (joinedClient, joinedIdentity)
        joinedClient = nil
        joinedIdentity = nil
        processedSignalKeys = []
        currentOccupants = []
        Self.log.info("Left game-room lobby")
        return { [onError = self.onError] in
            // Nil on the way in: `join` says goodbye once it lands.
            guard let client, let identity else { return }
            await Self.sayGoodbye(client: client, identity: identity, onError: onError)
        }
    }

    private static func sayGoodbye(
        client: TinyWebClient, identity: TinyWebIdentity, onError: (String) -> Void
    ) async {
        do {
            try await client.submitContent(
                LobbyRecords.buildPresenceEnvelope(action: "leave", identity: identity))
        } catch {
            log.error("Lobby leave record failed: \(error.localizedDescription, privacy: .public)")
            onError(FriendlyError.message(for: error))
        }
    }

    /// Out, and the person is told: the lobby never shows someone as
    /// in it when the others can't hear them.
    private func drop(_ message: String) {
        guard let goodbye = stepOut() else { return }
        Self.log.error("Dropped from the game-room lobby")
        onDropped(message)
        Task { await goodbye() }
    }

    public func setMuted(_ muted: Bool) {
        isMuted = muted
        for voice in voices.values { voice.setMuted(muted) }
    }

    public func toggleMute() {
        setMuted(!isMuted)
    }

    /// The box's latest list of who is here, asked for during `visit`:
    /// connect to whoever came, hang up on whoever left, and deal with
    /// what they sent.
    public func poll(occupants: [NodeLobbyOccupant], visit asked: Int) async {
        guard isJoined, asked == visit, !isPolling else { return }
        isPolling = true
        defer { isPolling = false }
        guard occupants.contains(where: { $0.device_pubkey.lowercased() == myDeviceHex }) else {
            await comeBack()
            return
        }
        isComingBack = false
        currentOccupants = occupants
        let others = occupants.filter { $0.device_pubkey.lowercased() != myDeviceHex }
        for other in others {
            let peer = other.device_pubkey.lowercased()
            if other.action == "join" {
                // They stepped in again since we connected: their app
                // restarted, and the voice we hold reaches nobody. The
                // one who offers starts over; the other waits for it.
                if voices[peer] != nil, joinTimes[peer] != other.last_seen,
                   LobbyPairing.isOfferer(myDeviceHex: myDeviceHex, peerDeviceHex: peer) {
                    hangUp(on: peer)
                }
                joinTimes[peer] = other.last_seen
            }
            await connectIfNeeded(peerDeviceHex: peer)
            guard isJoined, asked == visit else { return }
        }
        let here = Set(others.map { $0.device_pubkey.lowercased() })
        // Snapshot first: never mutate a dictionary while
        // iterating its keys view.
        for peer in Array(voices.keys) where !here.contains(peer) {
            hangUp(on: peer)
            joinTimes.removeValue(forKey: peer)
        }
        await ingestSignals(during: asked)
    }

    /// The box no longer lists us (the phone slept, or the box lost
    /// touch), so everyone here has hung up on us. Step in once more;
    /// if that doesn't take, say so.
    private func comeBack() async {
        guard let client = joinedClient, let identity = joinedIdentity else { return }
        hangUpOnEveryone()
        guard !isComingBack else {
            drop(Self.droppedMessage)
            return
        }
        isComingBack = true
        visit += 1
        let mine = visit
        do {
            try await enter(client: client, identity: identity)
        } catch {
            Self.log.error("Could not step back into the lobby: \(error.localizedDescription, privacy: .public)")
            if visit == mine { drop(Self.droppedMessage) }
            return
        }
        guard visit == mine else {
            // Left while the box was answering.
            await Self.sayGoodbye(client: client, identity: identity, onError: onError)
            return
        }
        Self.log.info("Stepped back into the game-room lobby")
    }

    static let droppedMessage = "You dropped out of the voice lobby. Tap Join to go back in."

    private func startHeartbeatLoop() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            // The join record stands until the first beat, so the
            // others have time to see that this is a new visit.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: GameRoomLobby.heartbeatIntervalSeconds * 1_000_000_000)
                guard !Task.isCancelled, let self, self.isJoined else { return }
                await self.sendHeartbeat()
            }
        }
    }

    func sendHeartbeat() async {
        guard let client = joinedClient,
              let identity = joinedIdentity else { return }
        let mine = visit
        do {
            let envelope = try LobbyRecords.buildPresenceEnvelope(action: "heartbeat", identity: identity)
            try await client.submitContent(envelope)
            if visit == mine { lastHeard = now() }
        } catch {
            Self.log.error("Lobby heartbeat failed: \(error.localizedDescription, privacy: .public)")
            guard visit == mine else { return }
            if now().timeIntervalSince(lastHeard) >= GameRoomLobby.presenceLifetimeSeconds {
                drop(Self.droppedMessage)
            } else {
                onError("Could not keep the lobby presence fresh — check your connection.")
            }
        }
    }

    private func ingestSignals(during asked: Int) async {
        guard let client = joinedClient else { return }
        let signals: [NodeLobbySignal]
        do {
            signals = try await client.getLobbySignals()
        } catch {
            Self.log.error("Lobby signals fetch failed: \(error.localizedDescription, privacy: .public)")
            onError(FriendlyError.message(for: error))
            return
        }
        guard isJoined, asked == visit else { return }
        processedSignalKeys.formIntersection(signals.map(\.dedupeKey))
        let new = signals.filter { !processedSignalKeys.contains($0.dedupeKey) }
        // Offers and answers first: the box orders one second's signals
        // by chance, and a candidate belongs to the offer beside it.
        for signal in new.filter({ $0.kind != "ice" }) + new.filter({ $0.kind == "ice" }) {
            // Only someone's latest offer is still waiting for them.
            let replaced = signal.kind == "offer" && new.last {
                $0.kind == "offer"
                    && $0.from_device_pubkey.lowercased() == signal.from_device_pubkey.lowercased()
            }?.dedupeKey != signal.dedupeKey
            // Only mark processed after successful handling, so
            // a failed (e.g. answer) signal can be retried when
            // the box re-delivers it instead of being deduped away.
            let done = replaced ? true : await handle(signal)
            guard isJoined, asked == visit else { return }
            if done { processedSignalKeys.insert(signal.dedupeKey) }
        }
    }

    /// Returns true when the signal is done with (mark it
    /// processed); false when handling failed and a re-delivery
    /// should be allowed to retry it.
    private func handle(_ signal: NodeLobbySignal) async -> Bool {
        let peer = signal.from_device_pubkey.lowercased()
        switch signal.kind {
        case "offer":
            guard !signal.data.isEmpty else { return true }
            // One offer per voice: another means they started over.
            if voices[peer]?.hasRemoteDescription == true { hangUp(on: peer) }
            await connectIfNeeded(peerDeviceHex: peer, asAnswerer: true)
            guard let voice = voices[peer] else { return true }
            do {
                try await voice.setRemoteOffer(signal.data)
                let answer = try await voice.makeAnswer()
                guard await sendSignal(to: peer, kind: "answer", data: answer) else { return false }
                for ice in queuedCandidates.removeValue(forKey: peer) ?? [] {
                    await voice.addCandidate(json: ice)
                }
                return true
            } catch {
                Self.log.error("Lobby answer failed: \(error.localizedDescription, privacy: .public)")
                onError("Could not answer voice from someone in the lobby.")
                return false
            }
        case "answer":
            guard !signal.data.isEmpty, let voice = voices[peer] else { return true }
            guard !voice.hasRemoteDescription else {
                // Already answered: they started over. So do we, and
                // the next poll makes them a new offer.
                hangUp(on: peer)
                return true
            }
            do {
                try await voice.setRemoteAnswer(signal.data)
                for ice in queuedCandidates.removeValue(forKey: peer) ?? [] {
                    await voice.addCandidate(json: ice)
                }
            } catch {
                Self.log.error("Lobby remote answer failed: \(error.localizedDescription, privacy: .public)")
                onError("Could not apply voice answer from someone in the lobby — they may be silent until it retries.")
                hangUp(on: peer)
            }
            return true
        case "ice":
            guard !signal.data.isEmpty else { return true }
            if let voice = voices[peer] {
                await voice.addCandidate(json: signal.data)
            } else {
                queuedCandidates[peer, default: []].append(signal.data)
            }
            return true
        default:
            return true
        }
    }

    private func connectIfNeeded(peerDeviceHex: String, asAnswerer: Bool = false) async {
        let peer = peerDeviceHex.lowercased()
        guard voices[peer] == nil else { return }
        let mine = visit
        let iceServers = await iceServerResolver()
        guard isJoined, visit == mine, voices[peer] == nil else { return }
        let voice = makeVoice()
        voice.onLocalCandidate = { [weak self] json in
            Task { @MainActor in
                await self?.sendSignal(to: peer, kind: "ice", data: json)
            }
        }
        voice.onConnectionState = { [weak self, weak voice] state in
            guard state == .failed else { return }
            Task { @MainActor in
                guard let self, let voice, self.voices[peer] === voice else { return }
                // Dead for good: the next poll connects afresh.
                Self.log.error("Lobby voice failed; connecting again")
                self.onError("Lobby voice hit a problem — you may not hear everyone.")
                self.hangUp(on: peer)
            }
        }
        voices[peer] = voice
        voice.prepare(iceServers: iceServers)
        voice.setMuted(isMuted)
        guard !asAnswerer,
              LobbyPairing.isOfferer(myDeviceHex: myDeviceHex, peerDeviceHex: peer) else { return }
        do {
            let offer = try await voice.makeOffer()
            // An offer that never left is never answered.
            if await !sendSignal(to: peer, kind: "offer", data: offer), voices[peer] === voice {
                hangUp(on: peer)
            }
        } catch {
            Self.log.error("Lobby offer failed: \(error.localizedDescription, privacy: .public)")
            guard voices[peer] === voice else { return }
            onError("Could not start voice with someone in the lobby.")
            hangUp(on: peer)
        }
    }

    @discardableResult
    private func sendSignal(to deviceHex: String, kind: String, data: String) async -> Bool {
        guard let client = joinedClient,
              let identity = joinedIdentity else { return false }
        guard let toMemberHex = currentOccupants.first(where: {
            $0.device_pubkey.lowercased() == deviceHex.lowercased()
        })?.member_pubkey, !toMemberHex.isEmpty else {
            Self.log.error("Lobby signal (\(kind, privacy: .public)) skipped: unknown member for device \(deviceHex, privacy: .public)")
            return false
        }
        do {
            let envelope = try LobbyRecords.buildSignalEnvelope(
                toDeviceHex: deviceHex, toMemberHex: toMemberHex,
                kind: kind, data: data, identity: identity)
            try await client.submitContent(envelope)
            return true
        } catch {
            Self.log.error("Lobby signal (\(kind, privacy: .public)) submit failed: \(error.localizedDescription, privacy: .public)")
            onError("Voice signaling to the lobby failed — you may not hear everyone.")
            return false
        }
    }

    private func hangUp(on peer: String) {
        voices.removeValue(forKey: peer)?.close()
        queuedCandidates.removeValue(forKey: peer)
    }

    private func hangUpOnEveryone() {
        for voice in voices.values { voice.close() }
        voices = [:]
        queuedCandidates = [:]
        joinTimes = [:]
    }
}

public enum LobbySessionError: Error {
    case notReady
    case lobbyFull
    /// A call owns the shared audio session; the lobby cannot join.
    case audioBusy
    /// The phone's sound would not start.
    case audioFailed
}