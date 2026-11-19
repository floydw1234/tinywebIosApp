import XCTest
@testable import TinyWeb

/// Plain-words error cleanup: raw HTML, raw JSON, status codes
/// and Swift error descriptions must never reach the screen.
/// Every case asserts the shown text is plain: no HTML and no
/// status-code digits.
final class FriendlyErrorTests: XCTestCase {

    private func assertPlain(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(text.contains("<"), "shown text contains HTML: \(text)", file: file, line: line)
        XCTAssertFalse(text.contains(">"), "shown text contains HTML: \(text)", file: file, line: line)
        XCTAssertNil(
            text.range(of: "[0-9]", options: .regularExpression),
            "shown text contains digits: \(text)", file: file, line: line)
    }

    private struct WeirdError: Error {}

    // MARK: Required kinds

    func testHTMLErrorPageBodyNeverReachesTheScreen() {
        let cloudflarePage = """
        <!DOCTYPE html><html><head><title>502 Bad Gateway</title></head>
        <body><h1>Bad Gateway</h1><p>cloudflare: the origin is unreachable</p></body></html>
        """
        let fromResponse = FriendlyError.message(status: 502, body: cloudflarePage)
        XCTAssertEqual(fromResponse, FriendlyError.boxNotAnswering)
        assertPlain(fromResponse)

        let fromError = FriendlyError.message(for: TinyWebClientError.http(status: 502, body: cloudflarePage))
        XCTAssertEqual(fromError, FriendlyError.boxNotAnswering)
        assertPlain(fromError)
    }

    func testJSONErrorBodyShowsOnlyThePlainReason() {
        let body = #"{"error":"That code has expired. Ask for a fresh one."}"#
        let fromResponse = FriendlyError.message(status: 400, body: body)
        XCTAssertEqual(fromResponse, "That code has expired. Ask for a fresh one.")
        assertPlain(fromResponse)

        let fromError = FriendlyError.message(for: TinyWebClientError.http(status: 400, body: body))
        XCTAssertEqual(fromError, "That code has expired. Ask for a fresh one.")
        assertPlain(fromError)
    }

    func test502And503MeanTheBoxIsntAnswering() {
        for status in [502, 503] {
            let plain = FriendlyError.message(status: status, body: "")
            XCTAssertEqual(plain, FriendlyError.boxNotAnswering)
            assertPlain(plain)
        }
        let nodeGateway = FriendlyError.message(for: TinyWebClientError.node(status: 502, message: "Bad Gateway"))
        XCTAssertEqual(nodeGateway, FriendlyError.boxNotAnswering)
        assertPlain(nodeGateway)
    }

    func test403MeansThisPhoneIsntPartOfTheFamilyYet() {
        let bare = FriendlyError.message(status: 403, body: "")
        XCTAssertEqual(bare, FriendlyError.notPartOfFamily)
        assertPlain(bare)

        let forbidden = FriendlyError.message(for: TinyWebClientError.node(status: 403, message: "Forbidden"))
        XCTAssertEqual(forbidden, FriendlyError.notPartOfFamily)
        assertPlain(forbidden)

        let unauthorized = FriendlyError.message(for: TinyWebClientError.node(status: 401, message: "Unauthorized"))
        XCTAssertEqual(unauthorized, FriendlyError.notPartOfFamily)
        assertPlain(unauthorized)
    }

    func testSpecificPlainRefusalFromTheBoxIsKept() {
        let refusal = FriendlyError.message(for: TinyWebClientError.node(status: 403, message: "not the remote holder"))
        XCTAssertEqual(refusal, "not the remote holder")
        assertPlain(refusal)
    }

    func testConnectionFailureMeansCantReachTheBox() {
        let transport = FriendlyError.message(
            for: TinyWebClientError.transport("The Internet connection appears to be offline."))
        XCTAssertEqual(transport, FriendlyError.cantReachBox)
        assertPlain(transport)

        let offline = FriendlyError.message(for: URLError(.notConnectedToInternet))
        XCTAssertEqual(offline, FriendlyError.cantReachBox)
        assertPlain(offline)

        let noHost = FriendlyError.message(for: URLError(.cannotFindHost))
        XCTAssertEqual(noHost, FriendlyError.cantReachBox)
        assertPlain(noHost)
    }

    func testUnknownErrorIsPlainAndGeneric() {
        let weird = FriendlyError.message(for: WeirdError())
        XCTAssertEqual(weird, FriendlyError.somethingWentWrong)
        assertPlain(weird)

        let decoding = FriendlyError.message(
            for: TinyWebClientError.decoding("Expected NodeUser: keyNotFound(CodingKeys(stringValue: \"x\"))"))
        XCTAssertEqual(decoding, FriendlyError.somethingWentWrong)
        assertPlain(decoding)
    }

    // MARK: Server's own plain words

    func testShortPlainServerReasonIsShownAsSent() {
        let unavailable = FriendlyError.message(for: TinyWebClientError.node(status: 500, message: "node unavailable"))
        XCTAssertEqual(unavailable, "node unavailable")
        assertPlain(unavailable)

        let conflict = FriendlyError.message(for: TinyWebClientError.node(status: 409, message: "Household already set up"))
        XCTAssertEqual(conflict, "Household already set up")
        assertPlain(conflict)
    }

    func testTechnicalServerTextNeverReachesTheScreen() {
        let htmlReason = FriendlyError.message(
            for: TinyWebClientError.node(status: 500, message: "<html><body>boom</body></html>"))
        assertPlain(htmlReason)

        let statusReason = FriendlyError.message(
            for: TinyWebClientError.node(status: 500, message: "HTTP 500"))
        assertPlain(statusReason)
    }

    func testSanitizedKeepsAuthoredCopyAndDropsRawText() {
        let authored = "TinyWeb needs the camera to scan codes. Allow camera use in Settings, then try again."
        XCTAssertEqual(FriendlyError.sanitized(authored), authored)
        assertPlain(FriendlyError.sanitized("<html><body>502</body></html>"))
        XCTAssertEqual(
            FriendlyError.sanitized("<html><body>502</body></html>"),
            FriendlyError.somethingWentWrong)
    }
}
