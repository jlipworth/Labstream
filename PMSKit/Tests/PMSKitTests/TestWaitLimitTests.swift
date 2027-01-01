import Foundation
import Testing

/// The waits in PMSKitTestSupport must end when what they wait for never happens.
@Suite("Test waits end", .timeLimit(.minutes(1)))
struct TestWaitLimitTests {
    private static let short = Duration.milliseconds(50)

    @Test("A call that never starts, or is never cancelled, fails the test at the limit")
    func missingCallsAreReported() async {
        let call = ControlledAsyncCall<String, Void>()
        await withKnownIssue { await call.waitUntilStarted(count: 1, limit: Self.short) }
        await withKnownIssue { await call.waitUntilStarted("a", limit: Self.short) }
        await withKnownIssue { await call.waitUntilCancelled(count: 1, limit: Self.short) }
        await withKnownIssue { await yieldUntil("it happens", limit: Self.short) { false } }
    }

    @Test("A cancelled wait ends without waiting for the limit")
    func cancelledWaitsEnd() async {
        let call = ControlledAsyncCall<String, Void>()
        let waits = [Task { await call.waitUntilStarted(count: 1) }, Task { await call.waitUntilStarted("a") },
                     Task { await call.waitUntilCancelled(count: 1) }, Task { await yieldUntil("it happens") { false } }]
        let elapsed = await ContinuousClock().measure {
            try? await Task.sleep(for: Self.short)
            for wait in waits { wait.cancel() }
            for wait in waits { await wait.value }
        }
        #expect(elapsed < .seconds(20))
    }

    @Test("Every wait sees its own call, whatever the order")
    func waitsSeeTheirCall() async throws {
        for _ in 0..<200 {
            let call = ControlledAsyncCall<String, Void>(cancellationBehavior: .throwCancellation)
            async let second: Void = call.waitUntilStarted(count: 2)
            async let byKey: Void = call.waitUntilStarted("b")
            async let cancelled: Void = call.waitUntilCancelled(count: 2)
            let calls = ["a", "b"].map { key in Task { try await call.call(key) } }
            _ = await (second, byKey)
            for task in calls { task.cancel() }
            await cancelled
            for task in calls { await #expect(throws: CancellationError.self) { try await task.value } }
        }
    }
}
