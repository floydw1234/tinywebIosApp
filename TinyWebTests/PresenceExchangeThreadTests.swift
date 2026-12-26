import Combine
import XCTest
@testable import TinyWeb

final class PresenceExchangeThreadTests: XCTestCase {
    /// The screen draws from what the scanner publishes, so an exchange
    /// started from anywhere has to publish on the main thread.
    func testAnExchangePublishesOnlyOnTheMainThread() async {
        let scanner = PresenceScanner()
        let published = expectation(description: "published")
        published.assertForOverFulfill = false
        let watching = scanner.$recentEvents.dropFirst().sink { _ in
            XCTAssertTrue(Thread.isMainThread)
            published.fulfill()
        }
        await Task.detached {
            _ = try? await scanner.runPresenceExchange(
                peripheralId: UUID(), challengeValue: Data(count: 64))
        }.value
        await fulfillment(of: [published], timeout: 2)
        watching.cancel()
    }
}
