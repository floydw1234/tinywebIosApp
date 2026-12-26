import Network
import XCTest
@testable import TinyWeb

/// A request to the box closes its own connection, however it ends.
/// Left open, they piled up until iOS opened no more and nothing the
/// phone sent left it: no event, no message (Dec 25, 2026).
final class PinnedConnectionTests: XCTestCase {
    private var listener: NWListener!
    private let accepted = Accepted()

    private final class Accepted: @unchecked Sendable {
        private let lock = NSLock()
        private var held: [NWConnection] = []
        func keep(_ connection: NWConnection) { lock.lock(); held.append(connection); lock.unlock() }
        func drop() { lock.lock(); held.forEach { $0.cancel() }; held = []; lock.unlock() }
    }

    override func tearDown() {
        listener?.cancel()
        accepted.drop()
    }

    /// A box on this machine that sends `reply` and ends it, or, with
    /// none, never answers.
    private func box(replying reply: String?) async throws -> NWEndpoint.Port {
        listener = try NWListener(using: .tcp, on: .any)
        let accepted = accepted
        listener.newConnectionHandler = { connection in
            accepted.keep(connection)
            connection.start(queue: .global())
            guard let reply else { return }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, _ in
                connection.send(
                    content: Data(reply.utf8), contentContext: .finalMessage, isComplete: true,
                    completion: .contentProcessed { _ in })
            }
        }
        let ready = AsyncStream<Void>.makeStream()
        listener.stateUpdateHandler = { if case .ready = $0 { ready.continuation.yield() } }
        listener.start(queue: .global())
        for await _ in ready.stream { break }
        return try XCTUnwrap(listener.port)
    }

    private func connection(to port: NWEndpoint.Port) -> NWConnection {
        NWConnection(host: "127.0.0.1", port: port, using: .tcp)
    }

    private func assertCloses(_ connection: NWConnection, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(5)
        while connection.state != .cancelled, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(connection.state, .cancelled, line: line)
    }

    func testAnAnsweredRequestClosesItsConnection() async throws {
        let connection = connection(to: try await box(replying: "HTTP/1.1 200 OK\r\n\r\nhi"))
        let raw = try await PinnedNWTransport.reply(to: Data("GET".utf8), over: connection)
        XCTAssertEqual(String(decoding: raw, as: UTF8.self), "HTTP/1.1 200 OK\r\n\r\nhi")
        await assertCloses(connection)
    }

    func testARequestThatTimesOutClosesItsConnection() async throws {
        let connection = connection(to: try await box(replying: nil))
        do {
            _ = try await PinnedNWTransport.reply(
                to: Data("GET".utf8), over: connection, timeout: .milliseconds(200))
            XCTFail("nothing answered")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }
        await assertCloses(connection)
    }

    /// Leaving a screen cancels its loads; one must not wait for a
    /// silent box, nor keep its connection.
    func testACancelledRequestEndsAtOnceAndClosesItsConnection() async throws {
        let connection = connection(to: try await box(replying: nil))
        let request = Task { try await PinnedNWTransport.reply(to: Data("GET".utf8), over: connection) }
        try await Task.sleep(for: .milliseconds(200))
        let asked = Date()
        request.cancel()
        let result = await request.result
        XCTAssertThrowsError(try result.get())
        XCTAssertLessThan(Date().timeIntervalSince(asked), 5)
        await assertCloses(connection)
    }
}
