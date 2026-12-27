import WebKit
import XCTest
@testable import TinyWeb

/// Block Builder: the tile shows only where the server has the game,
/// and only the server's own front page is ever handed a ticket.
@MainActor
final class BlockBuilderTests: XCTestCase {
    private func page(_ base: String) -> BlockBuilderPage? {
        BlockBuilderPage(configuration: TinyWebClientConfiguration(baseURL: URL(string: base)))
    }

    func testThePageIsTheServersFrontPage() {
        XCTAssertEqual(page("https://home.test/api")?.url.absoluteString, "https://home.test/#world")
        XCTAssertEqual(page("https://192.168.1.5:8000/")?.url.absoluteString, "https://192.168.1.5:8000/#world")
        XCTAssertNil(page("ftp://home.test/api"))
        XCTAssertNil(BlockBuilderPage(configuration: TinyWebClientConfiguration(baseURL: nil)))
    }

    func testOnlyTheServersFrontPageLoads() throws {
        let page = try XCTUnwrap(page("https://home.test/api"))
        for good in ["https://home.test/", "https://home.test/#world", "https://HOME.test:443/index.html"] {
            XCTAssertTrue(page.mayLoad(URL(string: good), isMainFrame: true), good)
            XCTAssertFalse(page.mayLoad(URL(string: good), isMainFrame: false), "in a frame: \(good)")
        }
        for bad in ["http://home.test/", "https://home.test:8443/", "https://home.test.evil.example/",
                    "https://other.test/", "https://home.test/blobs/ab", "about:blank", "tinyweb://join"] {
            XCTAssertFalse(page.mayLoad(URL(string: bad), isMainFrame: true), bad)
        }
        XCTAssertFalse(page.hasLeft(page.url))
        XCTAssertTrue(page.hasLeft(URL(string: "https://home.test/#games")))
    }

    func testTheTileFollowsTheServersAnswer() async throws {
        let box = PretendBox()
        let model = try await box.phone().model
        await model.blockBuilder.refresh()
        XCTAssertFalse(model.blockBuilder.isAvailable, "404: no such game here")
        box.reply(to: "GET /world/ticket", 405, #"{"error":"Method Not Allowed"}"#)
        await model.blockBuilder.refresh()
        XCTAssertTrue(model.blockBuilder.isAvailable)
        box.broken = ["/world/ticket"]
        await model.blockBuilder.refresh()
        XCTAssertTrue(model.blockBuilder.isAvailable, "a hiccup takes nothing away")
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(box.sent.contains { $0.what.contains("/world/ticket") }, "looking makes no ticket")
        let page = await model.blockBuilder.openPage()
        XCTAssertEqual(page?.url.absoluteString, "https://home.test/#world")
        model.retire()
        let none = await model.blockBuilder.openPage()
        XCTAssertNil(none)
        XCTAssertNotNil(model.errorMessage, "a tap with no connection says so")
    }

    func testAWrongMethodAnswerMeansTheGameIsThere() async throws {
        for (status, has) in [(405, true), (404, false), (200, false)] {
            let found = try await client(status, #"{"error":"x"}"#).hasBlockBuilder()
            XCTAssertEqual(found, has)
        }
        do {
            _ = try await client(401, #"{"error":"x"}"#).hasBlockBuilder()
            XCTFail("401 is no answer")
        } catch {}
    }

    private func client(_ status: Int, _ json: String) throws -> TinyWebClient {
        SodiumKit.initialize()
        return TinyWebClient(
            configuration: TinyWebClientConfiguration(baseURL: URL(string: "https://home.test/api")),
            identity: TinyWebIdentity(
                member: try SodiumKit.generateSignKeyPair(), device: try SodiumKit.generateSignKeyPair()),
            transport: { request in
                XCTAssertNotNil(request.value(forHTTPHeaderField: "X-Signature"))
                return (Data(json.utf8), HTTPURLResponse(
                    url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            })
    }

    // MARK: The real web view

    private let ask = """
        try { return JSON.stringify(await window.webkit.messageHandlers.blockBuilderTicket.postMessage({})) }
        catch (e) { return 'refused: ' + (e.message || e) }
        """

    private func open(
        _ html: String, at address: String, ticket: @escaping () async throws -> [String: Any]
    ) async throws -> BlockBuilderSession {
        let session = BlockBuilderSession()
        session.start(page: try XCTUnwrap(page("https://home.test/api")), ticket: ticket)
        session.webView.stopLoading()
        // Past the loading rule, to see that the ticket rule stands alone.
        session.webView.navigationDelegate = nil
        session.webView.loadHTMLString(html, baseURL: URL(string: address))
        // The first page also waits for the web engine to start, which
        // took GitHub's machine 8 seconds.
        let deadline = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            let here = try? await session.webView.callAsyncJavaScript(
                "return document.title + location.host", contentWorld: .page) as? String
            if here?.hasPrefix("ready") == true, !session.webView.isLoading { return session }
        }
        XCTFail("the page never loaded")
        return session
    }

    func testThePageGetsAFreshTicketEachTime() async throws {
        var asked = 0
        let session = try await open("<title>ready</title>", at: "https://home.test/#world") {
            asked += 1
            return ["ticket": "t\(asked)", "name": "Bea", "expires_in": 30]
        }
        for turn in 1...2 {
            let said = try await session.webView.callAsyncJavaScript(ask, contentWorld: .page) as? String
            let reply = try XCTUnwrap(JSONSerialization.jsonObject(
                with: Data(try XCTUnwrap(said).utf8)) as? [String: Any], said ?? "")
            XCTAssertEqual(reply["ticket"] as? String, "t\(turn)")
            XCTAssertEqual(reply["name"] as? String, "Bea")
            XCTAssertEqual(reply["expires_in"] as? Int, 30)
        }
        session.stop()
    }

    func testARefusalReachesThePageWithItsStatus() async throws {
        let session = try await open("<title>ready</title>", at: "https://home.test/") {
            throw TinyWebClientError.node(status: 403, message: "Not enrolled")
        }
        let said = try await session.webView.callAsyncJavaScript(ask, contentWorld: .page) as? String
        XCTAssertEqual(said, "refused: 403 Not enrolled")
        session.stop()
    }

    func testAnotherSiteAFileAndAFrameGetNoTicket() async throws {
        var asked = 0
        let give: () async throws -> [String: Any] = { asked += 1; return ["ticket": "t"] }
        for address in ["https://other.test/", "https://home.test/blobs/ab"] {
            let session = try await open("<title>ready</title>", at: address, ticket: give)
            let said = try await session.webView.callAsyncJavaScript(ask, contentWorld: .page) as? String
            XCTAssertEqual(said, "refused: Not allowed", address)
            session.stop()
        }
        let framed = try await open(
            "<title>ready</title><iframe srcdoc='<p>in</p>'></iframe>", at: "https://home.test/", ticket: give)
        let said = try await framed.webView.callAsyncJavaScript("""
            const inside = document.querySelector('iframe').contentWindow;
            try { return JSON.stringify(await inside.webkit.messageHandlers.blockBuilderTicket.postMessage({})) }
            catch (e) { return 'refused: ' + (e.message || e) }
            """, contentWorld: .page) as? String
        XCTAssertEqual(said, "refused: Not allowed")
        framed.stop()
        XCTAssertEqual(asked, 0)
    }

    func testAPageThatNeverAsksSaysSo() async throws {
        let session = BlockBuilderSession(patience: .milliseconds(50))
        session.start(page: try XCTUnwrap(page("https://home.test/api"))) { [:] }
        for _ in 0..<100 where session.problem == nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNotNil(session.problem)
        session.stop()
    }
}
