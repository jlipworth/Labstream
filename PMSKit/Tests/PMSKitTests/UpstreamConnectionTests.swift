import Testing
import XCTest
@testable import PMSKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class UpstreamConnectionTests: XCTestCase {
    // Wedge-class error used to simulate a poisoned socket.
    private let wedge = URLError(.timedOut)

    func testRetriesOnceAfterRotateOnWedge() async throws {
        let attempts = Counter()
        let rebuilds = Counter()
        let conn = UpstreamConnection(
            budget: SeekRestartBudget(cooldownSeconds: 0, burstLimit: 3, burstWindowSeconds: 60),
            now: { 0 },
            rebuild: { rebuilds.increment() },
            fetch: { [wedge] _ in
                let n = attempts.increment()
                if n == 1 { throw wedge }                   // first socket wedged
                return (Data("ok".utf8), Self.http(200))    // fresh socket succeeds
            })
        let (data, resp) = try await conn.send(URLRequest(url: URL(string: "https://x/")!))
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "ok")
        XCTAssertEqual(resp.statusCode, 200)
        XCTAssertEqual(attempts.value, 2)
        XCTAssertEqual(rebuilds.value, 1)
        let count = await conn.rotateCount
        XCTAssertEqual(count, 1)
    }

    func testDoesNotRotateWhenRequestSucceeds() async throws {
        let rebuilds = Counter()
        let conn = UpstreamConnection(
            budget: SeekRestartBudget(cooldownSeconds: 0, burstLimit: 3, burstWindowSeconds: 60),
            now: { 0 },
            rebuild: { rebuilds.increment() },
            fetch: { _ in (Data("ok".utf8), Self.http(200)) })
        _ = try await conn.send(URLRequest(url: URL(string: "https://x/")!))
        XCTAssertEqual(rebuilds.value, 0)
        let count = await conn.rotateCount
        XCTAssertEqual(count, 0)
    }

    func testRethrowsWhenBudgetEscalates() async {
        // burstLimit 0 → first rotate request escalates immediately, error rethrown.
        let conn = UpstreamConnection(
            budget: SeekRestartBudget(cooldownSeconds: 0, burstLimit: 0, burstWindowSeconds: 60),
            now: { 0 },
            rebuild: {},
            fetch: { [wedge] _ in throw wedge })
        do {
            _ = try await conn.send(URLRequest(url: URL(string: "https://x/")!))
            XCTFail("expected throw")
        } catch let e as URLError {
            XCTAssertEqual(e.code, .timedOut)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testStaleSiblingFailureRetriesCurrentGenerationWithoutRotatingIt() async throws {
        let attempts = TestLockedBox<[String: Int]>([:])
        let gate = ControlledAsyncCall<String, Void>()
        let rebuilds = TestLockedBox(0)
        let conn = UpstreamConnection(
            budget: SeekRestartBudget(cooldownSeconds: 0, burstLimit: 3, burstWindowSeconds: 60),
            now: { 0 },
            rebuild: { rebuilds.withValue { $0 += 1 } },
            fetch: { request in
                let id = request.url!.lastPathComponent
                let attempt = attempts.withValue { dict in
                    dict[id, default: 0] += 1
                    return dict[id]!
                }
                if attempt == 1 {
                    try? await gate.call(id)
                    throw URLError(id == "sibling" ? .cancelled : .timedOut)
                }
                return (Data(id.utf8), Self.http(200))
            })

        let first = Task {
            try await conn.send(URLRequest(url: URL(string: "https://x/first")!))
        }
        let sibling = Task {
            try await conn.send(URLRequest(url: URL(string: "https://x/sibling")!))
        }
        await gate.waitUntilStarted(count: 2)

        await gate.succeed("first", with: ())
        let firstResult = try await first.value
        XCTAssertEqual(firstResult.0, Data("first".utf8))

        // This cancellation belongs to the now-draining generation. It gets one retry on the session
        // created above, but cannot spend restart budget or rotate that healthy new generation.
        await gate.succeed("sibling", with: ())
        let siblingResult = try await sibling.value
        XCTAssertEqual(siblingResult.0, Data("sibling".utf8))
        XCTAssertEqual(rebuilds.value, 1)
        let count = await conn.rotateCount
        XCTAssertEqual(count, 1)
    }

    /// #533: a stopped proxy cancels its handlers. The fetch can still end in a wedge-class error,
    /// which must not rotate the session or start the retry.
    func testCancelledRequestNeitherRotatesNorRetries() async throws {
        let attempts = Counter()
        let rebuilds = Counter()
        let gate = ControlledAsyncCall<Int, Void>()
        let conn = UpstreamConnection(
            budget: SeekRestartBudget(cooldownSeconds: 0, burstLimit: 3, burstWindowSeconds: 60),
            now: { 0 },
            rebuild: { rebuilds.increment() },
            fetch: { [wedge] _ in
                attempts.increment()
                try? await gate.call(0)
                throw wedge
            })
        let request = Task { try await conn.send(URLRequest(url: URL(string: "https://x/")!)) }
        await gate.waitUntilStarted(count: 1)
        request.cancel()
        await gate.succeed(0, with: ())

        do {
            _ = try await request.value
            XCTFail("expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(attempts.value, 1)
        XCTAssertEqual(rebuilds.value, 0)
    }

    func testClosedTransportStartsNothingAndRefusesToRotate() async throws {
        let attempts = Counter()
        let rebuilds = Counter()
        let transport = ClosureUpstreamTransport(rebuild: { rebuilds.increment() }, fetch: { _ in
            attempts.increment()
            return (Data(), Self.http(200))
        })
        let captured = transport.makeAttempt()
        transport.close()
        for attempt in [captured, transport.makeAttempt()] {
            do {
                _ = try await attempt.fetch(URLRequest(url: URL(string: "https://x/")!))
                XCTFail("expected cancellation")
            } catch {
                XCTAssertEqual((error as? URLError)?.code, .cancelled)
            }
        }
        XCTAssertFalse(transport.rotate(ifCurrent: captured.generation))
        XCTAssertEqual(attempts.value, 0)
        XCTAssertEqual(rebuilds.value, 0)
    }

    private static func http(_ status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "https://x/")!, statusCode: status,
                        httpVersion: "HTTP/1.1", headerFields: nil)!
    }
}

/// Thread-safe call counter for the injected closures (they run off the actor).
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    @discardableResult func increment() -> Int { lock.lock(); count += 1; let n = count; lock.unlock(); return n }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
