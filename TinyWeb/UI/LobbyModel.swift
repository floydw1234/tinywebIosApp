import AVFoundation
import Combine
import Foundation
import os

/// The voice lobby beside the games (177/178 + LobbySession): a room
/// people step into, not a call.
@MainActor
public final class LobbyModel: ObservableObject, CallFeature {
    weak var host: (any CallHost)?
    var callHost: (any CallHost)? { host }

    @Published public private(set) var gameRoomLobbyOccupants: [NodeLobbyOccupant] = []
    @Published public private(set) var isInGameRoomLobby = false
    @Published public private(set) var gameRoomLobbyMuted = false
    private var gameRoomLobbySession: LobbySession!
    private static let lobbyLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "TinyWeb", category: "Lobby")

    public init() {
        gameRoomLobbySession = LobbySession(
            client: { [weak self] in self?.signedClient },
            identity: { [weak self] in
                guard let self else { return nil }
                return try? self.activeIdentity()
            },
            iceServers: { [weak self] in
                await self?.relayIceServers() ?? CallIceConfiguration.servers(relay: [])
            },
            onError: { [weak self] message in
                // A leave that fails after the lobby was left is
                // nothing the person can act on. Nor is a beat missed
                // while the phone slept: the lobby steps back in by
                // itself, or says that it couldn't.
                guard let self, self.isInGameRoomLobby, self.host?.phoneAwake.hasSettled == true else { return }
                self.errorMessage = message
            },
            onDropped: { [weak self] message in
                self?.isInGameRoomLobby = false
                self?.gameRoomLobbyMuted = false
                self?.errorMessage = message
            }
        )
    }

    /// Who is in the game-room voice lobby right now.
    public func refreshGameRoomLobbyPresence() async {
        guard let client = signedClient else { return }
        let visit = gameRoomLobbySession.visit
        do {
            let occupants = try await client.getLobbyPresence()
            // The box lists this phone for a minute after the app was
            // closed in the lobby. That isn't being in it.
            let me = gameRoomLobbySession.isJoined
                ? nil : (try? activeIdentity())?.devicePubkeyHex.lowercased()
            gameRoomLobbyOccupants = occupants.filter { $0.device_pubkey.lowercased() != me }
            await gameRoomLobbySession.poll(occupants: occupants, visit: visit)
        } catch {
            Self.lobbyLog.error("Lobby presence fetch failed: \(error.localizedDescription, privacy: .public)")
            // The game room asks again every few seconds.
            featureHost?.couldNotLoad(error, "Lobby", again: nil)
        }
    }

    public var isGameRoomLobbyLive: Bool { !gameRoomLobbyOccupants.isEmpty }

    /// Step into the standing voice lobby — not a call.
    public func joinGameRoomLobby() async {
        guard host?.isInAnyCall != true else {
            errorMessage = "Finish your call before joining the game-room lobby."
            return
        }
        if isInGameRoomLobby { return }
        if gameRoomLobbyOccupants.count >= GameRoomLobby.maxOccupants {
            errorMessage = "The voice lobby is full — it holds up to \(GameRoomLobby.maxOccupants) people."
            return
        }
        guard await requestMediaPermission(.audio) else {
            errorMessage = "Microphone permission is needed for the voice lobby."
            return
        }
        do {
            try await gameRoomLobbySession.join()
            guard gameRoomLobbySession.isJoined else { return }
            isInGameRoomLobby = true
            gameRoomLobbyMuted = false
            await refreshGameRoomLobbyPresence()
        } catch is CancellationError {
            // A call began first.
        } catch LobbySessionError.audioBusy {
            errorMessage = "Finish your call before joining the game-room lobby."
        } catch LobbySessionError.audioFailed {
            errorMessage = "Your phone's sound didn't start, so you're not in the voice lobby. Try again."
        } catch {
            Self.lobbyLog.error("Lobby join failed: \(error.localizedDescription, privacy: .public)")
            surface(error)
        }
    }

    public func leaveGameRoomLobby() async {
        await gameRoomLobbySession.leave()
        isInGameRoomLobby = false
        gameRoomLobbyMuted = false
        await refreshGameRoomLobbyPresence()
    }

    /// A call takes the audio: out of the lobby at once,
    /// without asking. Telling the box never holds the call up.
    func leaveForCall() {
        guard let goodbye = gameRoomLobbySession.stepOut() else { return }
        isInGameRoomLobby = false
        gameRoomLobbyMuted = false
        Self.lobbyLog.info("Left the game-room lobby for a call")
        Task { await goodbye() }
    }

    public func toggleGameRoomLobbyMute() {
        gameRoomLobbyMuted.toggle()
        gameRoomLobbySession.setMuted(gameRoomLobbyMuted)
    }

    /// The family left: `LobbySession` says goodbye with the client it
    /// joined with.
    func familyLeft() {
        if gameRoomLobbySession.isJoined {
            Task { await gameRoomLobbySession.leave() }
        }
    }
}
