import Combine
import Foundation

/// Signing in on a computer with this phone: the computer's QR
/// code is scanned, the person is shown what is asking and says
/// yes, and this phone signs a pass for that computer's key with
/// the member key. The computer can then add movies to the Living
/// Room for thirty days, or until it is signed out here.
@MainActor
public final class WebSigninModel: ObservableObject, FeatureModel {
    weak var host: (any FeatureHost)?
    var featureHost: (any FeatureHost)? { host }
    /// Seconds since 1970; tests pin it.
    var now: () -> UInt64 = { UInt64(Date().timeIntervalSince1970) }

    /// A scanned code waiting for the person's yes.
    @Published public private(set) var pending: WebSigninRequest?
    /// Plain words about the last scan, approval or sign out.
    @Published public private(set) var message: String?
    /// Computers signed in by this member.
    @Published public private(set) var passes: [WebPassRow] = []

    /// A scanned sign-in code: kept for the person to confirm, or
    /// refused with the reason.
    public func handleScanned(_ raw: String) {
        let request = WebSignin.parse(raw)
        let refusal: String?
        if request == nil {
            refusal = "That isn't a complete sign-in code. Show a new one on the computer and scan it again."
        } else if signedClient == nil || myPubkeyHex == nil {
            refusal = "Join a family on this phone before signing in on a computer."
        } else if let request, !WebSignin.isForBox(request, familyBaseURL: signedClient?.baseURLString ?? "") {
            refusal = "That sign-in is for \(WebSignin.boxHost(request)), which isn't this family's box. Switch to that family and scan again."
        } else {
            refusal = nil
        }
        pending = refusal == nil ? request : nil
        message = refusal
    }

    public func cancel() { pending = nil }

    /// The person said yes to this request: sign the pass and give it
    /// to the box. The question hands its own request over, because
    /// closing it empties `pending` before this runs.
    public func approve(_ request: WebSigninRequest) async {
        pending = nil
        message = nil
        await self.request(failing: { error in
            message = "The computer was not signed in. \(FriendlyError.message(for: error))"
        }) { client in
            let body = try WebSignin.approveBody(
                identity: try activeIdentity(), request: request, issuedAt: now())
            try await client.approveWebSignin(body)
            message = "\(request.label) is signed in. It can add to the Living Room for 30 days."
            try await reload(client)
        }
    }

    public func load() async {
        // A phone not yet in this family has no passes to show.
        guard myPubkeyHex != nil else { return }
        await request(failing: { error in
            message = "The signed-in computers couldn't load. \(FriendlyError.message(for: error))"
        }) { client in try await reload(client) }
    }

    private func reload(_ client: TinyWebClient) async throws {
        let fetched = try await client.webPasses()
        guard client === signedClient else { return }
        passes = fetched
    }

    public func signOut(_ pass: WebPassRow) async {
        await request(failing: { error in
            message = "That computer was not signed out. \(FriendlyError.message(for: error))"
        }) { client in
            try await client.revokeWebPass(browserPubkeyHex: pass.browser_pubkey)
            try await reload(client)
        }
    }
}

extension AppModel {
    /// Every scanner in Settings: a computer's sign-in code goes to
    /// web sign-in, anything else to setting up or joining.
    public func handleSettingsScan(_ raw: String) {
        if WebSignin.isSigninCode(raw) {
            webSignin.handleScanned(raw)
        } else {
            joining.handleSettingsScannedCode(raw)
        }
    }
}
