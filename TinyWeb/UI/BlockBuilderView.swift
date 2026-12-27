import SwiftUI
import WebKit

/// Block Builder, full screen. Swipes belong to the game, so the way
/// out is the button in the corner (or the page's own).
struct BlockBuilderView: View {
    let builder: BlockBuilderModel
    let page: BlockBuilderPage
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var session = BlockBuilderSession()

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color(red: 0.62, green: 0.83, blue: 0.96).ignoresSafeArea()
            BlockBuilderWebView(session: session).ignoresSafeArea()
            if let problem = session.problem {
                VStack(spacing: 14) {
                    Text(problem).multilineTextAlignment(.center)
                    Button("Try Again") { session.load() }.buttonStyle(.borderedProminent)
                }
                .padding(20)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
                .padding(30)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.headline).foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(.black.opacity(0.5), in: Circle())
            }
            .accessibilityLabel("Leave Block Builder")
            .padding(.top, 10).padding(.trailing, 10)
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .defersSystemGestures(on: .all)
        .onAppear {
            session.onLeave = { dismiss() }
            session.start(page: page) { try await builder.ticket() }
        }
        .onDisappear { session.stop() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { session.wentAway() }
            if phase == .active { session.cameBack() }
        }
    }
}

private struct BlockBuilderWebView: UIViewRepresentable {
    let session: BlockBuilderSession
    func makeUIView(context: Context) -> WKWebView { session.webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
}

/// One visit: the web view, what it may load, and the tickets it asks for.
@MainActor
final class BlockBuilderSession: NSObject, ObservableObject {
    static let handlerName = "blockBuilderTicket"

    @Published private(set) var problem: String?
    let webView: WKWebView
    var onLeave: () -> Void = {}

    private var page: BlockBuilderPage?
    private var ticket: () async throws -> [String: Any] = { throw BoxRequestError.notConnected }
    private var left: NSKeyValueObservation?
    private var watch: Task<Void, Never>?
    private var away: Task<Void, Never>?
    private var frozen: TimeInterval = 0
    private var askedSinceAway = false
    private let patience: Duration

    /// `patience`: how long the page gets to ask for a ticket.
    init(patience: Duration = .seconds(20)) {
        self.patience = patience
        let setup = WKWebViewConfiguration()
        setup.websiteDataStore = .default() // the page remembers its mute button there
        setup.allowsInlineMediaPlayback = true
        setup.mediaTypesRequiringUserActionForPlayback = []
        setup.preferences.javaScriptCanOpenWindowsAutomatically = false
        // The whole screen, with the page told where the notch is, and no zoom.
        setup.userContentController.addUserScript(WKUserScript(
            source: """
                (() => {
                  let v = document.querySelector('meta[name=viewport]');
                  if (!v) { v = document.createElement('meta'); v.name = 'viewport'; document.head.append(v); }
                  v.content = 'width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no, viewport-fit=cover';
                })();
                """,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        webView = WKWebView(frame: .zero, configuration: setup)
        super.init()
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.navigationDelegate = self
    }

    func start(page: BlockBuilderPage, ticket: @escaping () async throws -> [String: Any]) {
        guard self.page == nil else { return }
        self.page = page
        self.ticket = ticket
        // Weakly held: the web view would otherwise keep this visit alive.
        webView.configuration.userContentController.addScriptMessageHandler(
            TicketDesk(session: self), contentWorld: .page, name: Self.handlerName)
        left = webView.observe(\.url) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.page?.hasLeft(self.webView.url) == true else { return }
                self.onLeave()
            }
        }
        load()
    }

    func load() {
        guard let page else { return }
        problem = nil
        webView.load(URLRequest(url: page.url, cachePolicy: .reloadRevalidatingCacheData))
        expectTicket { $0.problem = "Block Builder didn't start. This family's server may need an update." }
    }

    func stop() {
        watch?.cancel()
        away?.cancel()
        left = nil
        page = nil
        webView.stopLoading()
        webView.configuration.userContentController
            .removeScriptMessageHandler(forName: Self.handlerName, contentWorld: .page)
        // Ends the page: its connection, its sound and its drawing.
        webView.navigationDelegate = nil
        webView.loadHTMLString("", baseURL: nil)
    }

    /// Notes how long iOS freezes the app while it is away.
    func wentAway() {
        watch?.cancel()
        askedSinceAway = false
        frozen = 0
        away?.cancel()
        away = Task { [weak self] in
            var last = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                let now = Date()
                guard let self else { return }
                self.frozen = max(self.frozen, now.timeIntervalSince(last))
                last = now
            }
        }
    }

    /// The page rejoins by itself. Frozen this long, the server has let
    /// its old connection go, so a page that asks for no new ticket is
    /// stuck: open it afresh. One that was never frozen is still joined.
    func cameBack() {
        guard away != nil else { return }
        watch?.cancel()
        watch = Task { [weak self, patience] in
            // A moment for the count above to see the freeze.
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            self.away?.cancel()
            self.away = nil
            guard self.frozen > 90, !self.askedSinceAway else { return }
            try? await Task.sleep(for: patience)
            guard !Task.isCancelled else { return }
            self.load()
        }
    }

    private func expectTicket(otherwise act: @escaping @MainActor (BlockBuilderSession) -> Void) {
        watch?.cancel()
        watch = Task { [weak self, patience] in
            try? await Task.sleep(for: patience)
            guard !Task.isCancelled, let self else { return }
            act(self)
        }
    }

    /// Answers only the server's own front page, never a frame inside it.
    fileprivate func answer(_ message: WKScriptMessage) async -> (Any?, String?) {
        let frame = message.frameInfo
        let origin = frame.securityOrigin
        guard let page, message.name == Self.handlerName, message.webView === webView,
              page.isSameServer(scheme: origin.protocol, host: origin.host, port: origin.port),
              page.mayLoad(frame.request.url, isMainFrame: frame.isMainFrame)
        else { return (nil, "Not allowed") }
        watch?.cancel()
        askedSinceAway = true
        problem = nil
        do {
            return (try await ticket(), nil)
        } catch let error as TinyWebClientError {
            // The page tells "not let in" from "try again" by the status.
            return (nil, [error.status.map(String.init), error.message].compactMap { $0 }.joined(separator: " "))
        } catch {
            return (nil, "Could not reach the family's server.")
        }
    }

    private final class TicketDesk: NSObject, WKScriptMessageHandlerWithReply {
        weak var session: BlockBuilderSession?
        init(session: BlockBuilderSession) { self.session = session }

        func userContentController(
            _ controller: WKUserContentController, didReceive message: WKScriptMessage
        ) async -> (Any?, String?) {
            guard let session else { return (nil, "Closed") }
            return await session.answer(message)
        }
    }
}

extension BlockBuilderSession: WKNavigationDelegate {
    func webView(
        _ webView: WKWebView, decidePolicyFor action: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        guard let page, !action.shouldPerformDownload,
              page.mayLoad(action.request.url, isMainFrame: action.targetFrame?.isMainFrame ?? false)
        else { return .cancel }
        return .allow
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor response: WKNavigationResponse
    ) async -> WKNavigationResponsePolicy {
        if let http = response.response as? HTTPURLResponse, !(200..<400).contains(http.statusCode) {
            failed("The family's server couldn't open Block Builder (\(http.statusCode)).")
            return .cancel
        }
        return response.canShowMIMEType ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard (error as? URLError)?.code != .cancelled, problem == nil else { return }
        failed("Couldn't reach the family's server.")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { load() }

    private func failed(_ words: String) {
        watch?.cancel()
        problem = words
    }

    /// The same rule as the app's own requests: a certificate the
    /// system trusts, or the one this family's server is known by.
    func webView(
        _ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust, let configuration = page?.configuration,
              let base = configuration.baseURL,
              let pin = TlsPinning.normalizeFingerprint(configuration.tlsCertSha256)
        else { return (.performDefaultHandling, nil) }
        switch TlsPinning.evaluatePin(
            requestHost: space.host, baseURL: base, expectedFingerprint: pin, serverTrust: trust,
            systemTrustPassed: TlsPinning.systemTrustPasses(serverTrust: trust, host: space.host)
        ) {
        case .notApplicable: return (.performDefaultHandling, nil)
        case .accept: return (.useCredential, URLCredential(trust: trust))
        case .rejectMismatch, .rejectUnparseable: return (.cancelAuthenticationChallenge, nil)
        }
    }
}
