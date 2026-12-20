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

    private let clientProvider: () -> TinyWebClient?
    private let identityProvider: () -> TinyWebIdentity?
    private var iceServerResolver: () async -> [IceServerConfig]
    private var onError: (String) -> Void
    /// Client+identity captured at join (FamilyStateManifest
    /// brief): every session submit — heartbeat, signals, leave —
    /// goes to the box that was joined, signed by the identity
    /// that joined, even when a family switch lands first. The
    /// providers above are consulted only by `join()`.
    private var joinedClient: TinyWebClient?
    private var joinedIdentity: TinyWebIdentity?

    private var engines: [String: LobbyAudioEngine] = [:]
    private var queuedCandidates: [String: [String]] = [:]
    private var processedSignalKeys: Set<String> = []
    /// Insertion order for `processedSignalKeys`, so the set can
    /// be bounded (oldest evicted) instead of growing all session.
    private var processedSignalOrder: [String] = []
    public static let maxProcessedSignalKeys = 512
    private var heartbeatTask: Task<Void, Never>?
    private var myDeviceHex = ""
    private var myMemberHex = ""
    /// Latest occupants from `poll`, used to resolve a signal
    /// recipient's member pubkey (the box requires it on 178).
    private var currentOccupants: [NodeLobbyOccupant] = []

    public init(
        client: @escaping () -> TinyWebClient?,
        identity: @escaping () -> TinyWebIdentity?,
        iceServers: @escaping () async -> [IceServerConfig],
        onError: @escaping (String) -> Void
    ) {
        clientProvider = client
        identityProvider = identity
        self.iceServerResolver = iceServers
        self.onError = onError
    }

    public func join() async throws {
        guard !isJoined else { return }
        guard let client = clientProvider(), let identity = identityProvider() else {
            throw LobbySessionError.notReady
        }
        joinedClient = client
        joinedIdentity = identity
        myDeviceHex = identity.devicePubkeyHex
        myMemberHex = identity.memberPubkeyHex
        // Claim the shared audio session once for this join,
        // before any peer engine exists; refused while a call
        // owns it, so lobby and call never fight over it.
        guard LobbyAudioEngine.claimSession() else {
            throw LobbySessionError.audioBusy
        }
        do {
            let envelope = try LobbyRecords.buildPresenceEnvelope(action: "join", identity: identity)
            try await client.submitContent(envelope)
        } catch {
            joinedClient = nil
            joinedIdentity = nil
            LobbyAudioEngine.releaseSession()
            throw error
        }
        isJoined = true
        isMuted = false
        startHeartbeatLoop()
        Self.log.info("Joined game-room lobby")
    }

    public func leave() async {
        await stepOut()?()
    }

    /// Everything on this phone ends now: voice, audio, heartbeat.
    /// What comes back tells the box, and may take as long as the
    /// network does. Nil when not in the lobby.
    public func stepOut() -> (() async -> Void)? {
        guard isJoined else { return nil }
        isJoined = false
        heartbeatTask?.cancel()
        heartbeatTask = nil
        tearDownEngines()
        // The one audio teardown for the whole lobby (H19).
        LobbyAudioEngine.releaseSession()
        let (client, identity) = (joinedClient, joinedIdentity)
        joinedClient = nil
        joinedIdentity = nil
        processedSignalKeys = []
        processedSignalOrder = []
        currentOccupants = []
        Self.log.info("Left game-room lobby")
        return { [onError = self.onError] in
            guard let client, let identity else { return }
            do {
                try await client.submitContent(
                    LobbyRecords.buildPresenceEnvelope(action: "leave", identity: identity))
            } catch {
                Self.log.error("Lobby leave record failed: \(error.localizedDescription, privacy: .public)")
                onError(FriendlyError.message(for: error))
            }
        }
    }

    public func setMuted(_ muted: Bool) {
        isMuted = muted
        for engine in engines.values { engine.setMuted(muted) }
    }

    public func toggleMute() {
        setMuted(!isMuted)
    }

    /// Pull presence for the UI, and when joined, signals + mesh sync.
    public func poll(occupants: [NodeLobbyOccupant]) async {
        guard isJoined else { return }
        currentOccupants = occupants
        let myHex = myDeviceHex.lowercased()
        let peers = occupants
            .map { $0.device_pubkey.lowercased() }
            .filter { $0 != myHex }
        for peer in peers where engines[peer] == nil {
            await connectIfNeeded(peerDeviceHex: peer)
        }
        // Snapshot first: never mutate a dictionary while
        // iterating its keys view.
        for deviceHex in Array(engines.keys) where !peers.contains(deviceHex) {
            engines[deviceHex]?.close()
            engines.removeValue(forKey: deviceHex)
            queuedCandidates.removeValue(forKey: deviceHex)
        }
        await ingestSignals()
    }

    private func startHeartbeatLoop() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isJoined else { return }
                await self.sendHeartbeat()
                try? await Task.sleep(nanoseconds: GameRoomLobby.heartbeatIntervalSeconds * 1_000_000_000)
            }
        }
    }

    private func sendHeartbeat() async {
        guard let client = joinedClient,
              let identity = joinedIdentity else { return }
        do {
            let envelope = try LobbyRecords.buildPresenceEnvelope(action: "heartbeat", identity: identity)
            try await client.submitContent(envelope)
        } catch {
            Self.log.error("Lobby heartbeat failed: \(error.localizedDescription, privacy: .public)")
            onError("Could not keep the lobby presence fresh — check your connection.")
        }
    }

    private func ingestSignals() async {
        guard let client = joinedClient else { return }
        let signals: [NodeLobbySignal]
        do {
            signals = try await client.getLobbySignals()
        } catch {
            Self.log.error("Lobby signals fetch failed: \(error.localizedDescription, privacy: .public)")
            onError(FriendlyError.message(for: error))
            return
        }
        for signal in signals {
            let key = signal.dedupeKey
            guard !processedSignalKeys.contains(key) else { continue }
            // Only mark processed after successful handling, so
            // a failed (e.g. answer) signal can be retried when
            // the box re-delivers it instead of being deduped away.
            guard await handle(signal) else { continue }
            processedSignalKeys.insert(key)
            processedSignalOrder.append(key)
            while processedSignalOrder.count > Self.maxProcessedSignalKeys {
                processedSignalKeys.remove(processedSignalOrder.removeFirst())
            }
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
            if engines[peer] == nil {
                await connectIfNeeded(peerDeviceHex: peer, asAnswerer: true)
            }
            guard let engine = engines[peer] else { return true }
            do {
                try await engine.setRemoteOffer(signal.data)
                let answer = try await engine.makeAnswer()
                await sendSignal(to: peer, kind: "answer", data: answer)
                for ice in queuedCandidates.removeValue(forKey: peer) ?? [] {
                    await engine.addCandidate(json: ice)
                }
                return true
            } catch {
                Self.log.error("Lobby answer failed: \(error.localizedDescription, privacy: .public)")
                onError("Could not answer voice from someone in the lobby.")
                return false
            }
        case "answer":
            guard !signal.data.isEmpty, let engine = engines[peer] else { return true }
            do {
                try await engine.setRemoteAnswer(signal.data)
                for ice in queuedCandidates.removeValue(forKey: peer) ?? [] {
                    await engine.addCandidate(json: ice)
                }
                return true
            } catch {
                Self.log.error("Lobby remote answer failed: \(error.localizedDescription, privacy: .public)")
                onError("Could not apply voice answer from someone in the lobby — they may be silent until it retries.")
                return false
            }
        case "ice":
            guard !signal.data.isEmpty else { return true }
            if let engine = engines[peer] {
                await engine.addCandidate(json: signal.data)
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
        guard engines[peer] == nil else { return }
        let iceServers = await iceServerResolver()
        let engine = LobbyAudioEngine()
        engine.onLocalCandidate = { [weak self] json in
            Task { @MainActor in
                await self?.sendSignal(to: peer, kind: "ice", data: json)
            }
        }
        engines[peer] = engine
        engine.prepare(iceServers: iceServers)
        engine.setMuted(isMuted)
        guard !asAnswerer,
              LobbyPairing.isOfferer(myDeviceHex: myDeviceHex, peerDeviceHex: peer) else { return }
        do {
            let offer = try await engine.makeOffer()
            await sendSignal(to: peer, kind: "offer", data: offer)
        } catch {
            Self.log.error("Lobby offer failed: \(error.localizedDescription, privacy: .public)")
            onError("Could not start voice with someone in the lobby.")
            engines[peer]?.close()
            engines.removeValue(forKey: peer)
        }
    }

    private func sendSignal(to deviceHex: String, kind: String, data: String) async {
        guard let client = joinedClient,
              let identity = joinedIdentity else { return }
        guard let toMemberHex = currentOccupants.first(where: {
            $0.device_pubkey.lowercased() == deviceHex.lowercased()
        })?.member_pubkey, !toMemberHex.isEmpty else {
            Self.log.error("Lobby signal (\(kind, privacy: .public)) skipped: unknown member for device \(deviceHex, privacy: .public)")
            return
        }
        do {
            let envelope = try LobbyRecords.buildSignalEnvelope(
                toDeviceHex: deviceHex, toMemberHex: toMemberHex,
                kind: kind, data: data, identity: identity)
            try await client.submitContent(envelope)
        } catch {
            Self.log.error("Lobby signal (\(kind, privacy: .public)) submit failed: \(error.localizedDescription, privacy: .public)")
            onError("Voice signaling to the lobby failed — you may not hear everyone.")
        }
    }

    private func tearDownEngines() {
        for engine in engines.values { engine.close() }
        engines = [:]
        queuedCandidates = [:]
    }
}

public enum LobbySessionError: Error {
    case notReady
    case lobbyFull
    /// A call owns the shared audio session; the lobby cannot join.
    case audioBusy
}