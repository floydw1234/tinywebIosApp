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
        householdFounderHex: String,
        householdName: String
    ) async throws {
        let admittedAt = UInt64(Date().timeIntervalSince1970)
        let founderHex = identity.memberPubkeyHex
        let sig = try NeighborhoodFoundingCrypto.admitSignature(
            neighborhoodFounderHex: founderHex,
            householdFounderHex: householdFounderHex,
            householdName: householdName,
            admittedAt: admittedAt,
            signer: identity)
        let reply = try await hoodClient.admitNeighborhoodMember(
            neighborhoodFounderPubkey: founderHex,
            householdFounderPubkey: householdFounderHex,
            householdName: householdName,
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
