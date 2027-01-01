import Testing
import XCTest
@testable import Labstream

final class TestSupportTests: XCTestCase {
    func testHostedAppUsesInertUnitTestLaunchMode() {
        XCTAssertTrue(AppLaunchMode.isUnitTestHost)
    }

    func testLockedBoxAndManualClockAreDeterministic() {
        let box = TestLockedBox([1])
        box.withValue { $0.append(2) }
        XCTAssertEqual(box.value, [1, 2])

        let clock = ManualTestClock(nowNanoseconds: 10)
        clock.advance(toNanoseconds: 8)
        XCTAssertEqual(clock.nowNanoseconds, 10)
        clock.advance(byNanoseconds: 5)
        XCTAssertEqual(clock.nowNanoseconds, 15)
    }

    func testGateReleasesAllCurrentAndFutureWaiters() async {
        let gate = TestGate()
        let arrivals = TestLockedBox(0)
        let tasks = (0..<3).map { _ in
            Task {
                await gate.wait()
                arrivals.withValue { $0 += 1 }
            }
        }

        await gate.open()
        for task in tasks { await task.value }
        await gate.wait()
        XCTAssertEqual(arrivals.value, 3)
    }

    func testURLProtocolRoutesHandlersPerSession() async throws {
        let first = makeStub(body: "first")
        let second = makeStub(body: "second")
        let firstSession = URLSession(configuration: first.configuration)
        let secondSession = URLSession(configuration: second.configuration)
        defer {
            firstSession.invalidateAndCancel()
            secondSession.invalidateAndCancel()
        }
        let request = URLRequest(url: URL(string: "https://fixture.invalid/value")!)

        async let firstResult = firstSession.data(for: request)
        async let secondResult = secondSession.data(for: request)

        let (firstData, _) = try await firstResult
        let (secondData, _) = try await secondResult
        let values = [String(decoding: firstData, as: UTF8.self),
                      String(decoding: secondData, as: UTF8.self)]
        XCTAssertEqual(values, ["first", "second"])
    }

    private func makeStub(body: String) -> TestURLProtocolStub {
        TestURLProtocolStub { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil
            )!
            return (response, Data(body.utf8))
        }
    }
}

/// A test must not hang the whole run when what it waits for never happens.
@Suite struct TestWaitLimitTests {
    private static let short = Duration.milliseconds(50)

    @Test func waitsInVainFailTheTestAtTheLimit() async {
        let call = ControlledAsyncCall<String, Void>(), gate = TestGate()
        await withKnownIssue { await call.waitUntilStarted(count: 1, limit: Self.short) }
        await withKnownIssue { await call.waitUntilStarted("a", limit: Self.short) }
        await withKnownIssue { await call.waitUntilCancelled(count: 1, limit: Self.short) }
        await withKnownIssue { await gate.waitUntilOpen(limit: Self.short) }
        await withKnownIssue { await yieldUntil("it happens", limit: Self.short) { false } }
    }

    @Test func missingCallbacksFailTheTestAtTheLimit() async {
        await withKnownIssue {
            let _: Int = try await completion(of: "a callback", limit: Self.short) { _ in }
        }
        let (stream, continuation) = AsyncStream.makeStream(of: Int.self)
        await withKnownIssue {
            let limit = endAtLimit(continuation, waitingFor: "a value", limit: Self.short)
            for await _ in stream {}
            await limit.value
        }
    }

    @Test func callbacksReturnTheirValue() async throws {
        #expect(try await completion(of: "a callback") { $0(7) } == 7)
        #expect(try await completion(of: "a callback") { done in DispatchQueue.global().async { done(8) } } == 8)
    }

    @Test func cancelledWaitsEnd() async {
        let call = ControlledAsyncCall<String, Void>(), gate = TestGate()
        let waits = [Task { await call.waitUntilStarted(count: 1) }, Task { await call.waitUntilCancelled(count: 1) },
                     Task { await gate.waitUntilOpen() }]
        for wait in waits { wait.cancel() }
        for wait in waits { await wait.value }
    }

    @Test func openingAGateEndsTheTestsWait() async {
        let gate = TestGate()
        let opening = Task { await gate.open() }
        await gate.waitUntilOpen()
        await opening.value
    }
}
