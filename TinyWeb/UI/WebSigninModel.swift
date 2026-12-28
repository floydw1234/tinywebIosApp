import Combine
import Foundation

/// Signing in on a computer with this phone: the computer's QR
/// code is scanned, the person is shown what is asking and says
/// yes, and this phone signs a pass for that computer's key with
/// the member key. The computer can then do what its scope says for
/// thirty days, or until it is signed out here.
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
        } else if let request, !WebSignin.isForBox(
            request, familyBaseURL: signedClient?.baseURLString ?? "",
            places: signedClient?.boxPlaces) {
            refusal = "That sign-in is for \(WebSignin.boxHost(request)), which isn't this family's box. Switch to that family and scan again."
        } else if request?.scope == nil {
            refusal = WebSigninWords.unknownScope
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
            message = WebSigninWords.signedIn(request)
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

/// What the person is told a computer may do (Android and the web page
/// say the same).
enum WebSigninWords {
    static let unknownScope = "That computer is asking for something this version of TinyWeb can't give. Update TinyWeb on this phone, then scan again."
    static let onlyIfYou = "Only say yes if you just opened the sign-in page on a computer in front of you."

    static func name(_ label: String) -> String { label.isEmpty ? "A computer" : label }

    static func asks(_ request: WebSigninRequest, family: String, until day: String) -> String {
        "\(name(request.label)) wants to sign in as you to \(family) until \(day)."
    }

    static func can(_ scope: WebSigninScope) -> String {
        switch scope {
        case .household:
            "It can do what you do in the Kitchen, the Game Room, the Living Room and on the photo wall: events and answers, chores, house announcements, games and their chat, movies and shows, the TV and couch chat, family photos and their comments."
        case .livingRoomUploads:
            "It can add movies and shows to the Living Room."
        }
    }

    static func cannot(_ scope: WebSigninScope) -> String {
        switch scope {
        case .household:
            "It can't read your messages or group chats, make calls, or let anyone or any phone into the family."
        case .livingRoomUploads:
            "It can't read your messages."
        }
    }

    static func signedIn(_ request: WebSigninRequest) -> String {
        let can = request.scope == .household
            ? "use the Kitchen, the Game Room, the Living Room and the photo wall"
            : "add to the Living Room"
        return "\(name(request.label)) is signed in. It can \(can) for 30 days."
    }

    /// A row in the list of signed-in computers. An unknown scope is not
    /// guessed at.
    static func row(_ pass: WebPassRow, until day: String) -> String {
        switch pass.scope.flatMap(WebSigninScope.init(rawValue:)) {
        case .household: "Kitchen, Game Room, Living Room and Photos · signed in until \(day)"
        case .livingRoomUploads: "Living Room uploads · signed in until \(day)"
        case nil: "Signed in until \(day)"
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
