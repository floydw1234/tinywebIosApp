import Foundation

/// What signing for the family towards neighborhoods needs. A family's
/// front door, its roster push and a neighborhood all sign with the
/// family's keys, to the family's box or a neighborhood on it.
@MainActor
protocol NeighborhoodSigningHost: FeatureHost {
    func currentEnrollmentManager() -> EnrollmentManager
    func primarySignedClient() throws -> TinyWebClient
    func signedClient(baseURLString: String) throws -> TinyWebClient
    func askAgainIfRefused(_ error: Error)
}

@MainActor
protocol NeighborhoodSigning: FeatureModel {
    var signingHost: (any NeighborhoodSigningHost)? { get }
}

extension NeighborhoodSigning {
    var featureHost: (any FeatureHost)? { signingHost }

    /// This phone's own keys in the family, whichever model asks.
    func familyIdentity() throws -> TinyWebIdentity {
        guard let signingHost else { throw BoxRequestError.notConnected }
        return try signingHost.currentEnrollmentManager().identity()
    }

    func primarySignedClient() throws -> TinyWebClient {
        guard let signingHost else { throw BoxRequestError.notConnected }
        return try signingHost.primarySignedClient()
    }

    func signedClient(baseURLString: String) throws -> TinyWebClient {
        guard let signingHost else { throw BoxRequestError.notConnected }
        return try signingHost.signedClient(baseURLString: baseURLString)
    }

    func askAgainIfRefused(_ error: Error) { signingHost?.askAgainIfRefused(error) }

    /// The founder-approval half of the join, owned by this
    /// phone (the only holder of the neighborhood founder's
    /// member key): sign the admit digest and POST it to the hood
    /// dataset's `/neighborhood/admit`, the only writer of the
    /// pending admission row. Re-issuing is safe: the endpoint
    /// refreshes a still-pending row.
    func admitHousehold(
        hoodClient: TinyWebClient,
        identity: TinyWebIdentity,
        neighborhoodIdHex: String,
        householdFounderHex: String,
        familyIdHex: String
    ) async throws {
        let admittedAt = UInt64(Date().timeIntervalSince1970)
        let founderHex = identity.memberPubkeyHex
        let sig = try NeighborhoodFoundingCrypto.admitSignature(
            neighborhoodFounderHex: founderHex,
            neighborhoodIdHex: neighborhoodIdHex,
            householdFounderHex: householdFounderHex,
            familyIdHex: familyIdHex,
            admittedAt: admittedAt,
            signer: identity)
        let reply = try await hoodClient.admitNeighborhoodMember(
            neighborhoodFounderPubkey: founderHex,
            householdFounderPubkey: householdFounderHex,
            familyId: familyIdHex,
            admittedAt: admittedAt,
            admitSignature: sig)
        if let err = reply.error { throw TinyWebClientError.node(status: 200, message: err) }
    }
}

extension AppModel {
    func primarySignedClient() throws -> TinyWebClient {
        guard let record = activeFamily else {
            throw EnrollmentError.noIdentity
        }
        let primary = NeighborhoodFoundingURLs.primaryBase(from: record.nodeURLString)
        return try signedClient(baseURLString: primary)
    }

    func signedClient(baseURLString: String) throws -> TinyWebClient {
        guard let url = URL(string: baseURLString) else {
            throw TinyWebClientError.invalidBaseURL(baseURLString)
        }
        var config = configuration
        config.baseURL = url
        return try currentEnrollmentManager().signedClient(configuration: config)
    }
}

extension FriendlyError {
    @MainActor
    static func foundingBoxMessage(for error: Error) -> String {
        if let clientError = error as? TinyWebClientError {
            return RemoteInvitesModel.remoteBoxMessage(for: clientError)
        }
        return message(for: error)
    }
}

@MainActor
enum FamilyIds {
    /// This family's id, from its own box. A family with none yet gets
    /// one now, made and signed by its founder's phone: only the founder
    /// may give it, once, and the box keeps the first it is given.
    static func ensure(client: TinyWebClient, founder: TinyWebIdentity) async throws -> String {
        if let id = try await client.familyId() { return id }
        let createdAt = UInt64(Date().timeIntervalSince1970)
        let record = try NeighborhoodFoundingCrypto.familyIdRecord(identity: founder, createdAt: createdAt)
        guard let kept = try await client.setFamilyId(
            familyId: record.familyIdHex, createdAt: createdAt, signature: record.signature) else {
            throw TinyWebClientError.node(status: 200, message: "Your box did not keep your family's id. Try again.")
        }
        return kept
    }
}
