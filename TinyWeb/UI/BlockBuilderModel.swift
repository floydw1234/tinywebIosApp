import Foundation

/// Block Builder: the block world a family shares, a page its own
/// server serves. The phone signs in for the page, one single-use
/// ticket at a time; the member key never goes near it.
@MainActor
public final class BlockBuilderModel: ObservableObject, FeatureModel {
    weak var featureHost: (any FeatureHost)?

    /// Whether this family's server has the game, for its tile.
    @Published public private(set) var isAvailable = false

    /// Asks the server. A failed ask changes nothing: only the
    /// server's own answer puts the tile up or takes it away.
    public func refresh() async {
        // A neighborhood has none.
        if isClanFamily { return }
        await request(failing: { _ in }) { client in
            let has = try await client.hasBlockBuilder()
            if self.isAvailable != has { self.isAvailable = has }
        }
    }

    /// The page to open; with no server to open it from, says so.
    func openPage() async -> BlockBuilderPage? {
        var page: BlockBuilderPage?
        await request { client in page = BlockBuilderPage(configuration: client.configurationNow) }
        return page
    }

    /// A fresh ticket, as the server sent it. Every joining needs its own.
    func ticket() async throws -> [String: Any] {
        guard let client = featureHost?.signedClient else { throw BoxRequestError.notConnected }
        return try await client.blockBuilderTicket()
    }
}

/// Where the game's page lives, and what may be loaded or answered.
struct BlockBuilderPage: Equatable, Identifiable {
    let url: URL
    var id: URL { url }
    let configuration: TinyWebClientConfiguration

    /// The app talks to `<server>/api`; the page is the server's front page.
    init?(configuration: TinyWebClientConfiguration) {
        guard let base = configuration.baseURL,
              var parts = URLComponents(url: base, resolvingAgainstBaseURL: true),
              ["https", "http"].contains(parts.scheme?.lowercased() ?? ""),
              parts.host?.isEmpty == false
        else { return nil }
        parts.user = nil
        parts.password = nil
        parts.path = "/"
        parts.query = nil
        parts.fragment = "world"
        guard let url = parts.url else { return nil }
        self.url = url
        self.configuration = configuration
    }

    private static func port(_ port: Int?, scheme: String?) -> Int {
        if let port, port > 0 { return port }
        return scheme?.lowercased() == "http" ? 80 : 443
    }

    func isSameServer(scheme: String?, host: String?, port: Int?) -> Bool {
        guard let scheme, let host else { return false }
        return scheme.lowercased() == url.scheme?.lowercased()
            && host.lowercased() == url.host?.lowercased()
            && Self.port(port, scheme: scheme) == Self.port(url.port, scheme: url.scheme)
    }

    /// Only the server's front page: never another site, and never
    /// another file of the same server.
    func mayLoad(_ target: URL?, isMainFrame: Bool) -> Bool {
        guard isMainFrame, let target,
              isSameServer(scheme: target.scheme, host: target.host, port: target.port)
        else { return false }
        return ["", "/", "/index.html"].contains(target.path)
    }

    /// The page's own way out ("← House") leads away from `#world`.
    func hasLeft(_ current: URL?) -> Bool {
        guard let current else { return false }
        return current.fragment != "world"
    }
}
