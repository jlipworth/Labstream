import Testing
@testable import Labstream

struct BoundedAsyncMapTests {
    @Test func failFastValuesAreBoundedAndPreserveInputOrder() async throws {
        let operation = ControlledAsyncCall<Int, Int>(cancellationBehavior: .throwCancellation)
        let task = Task {
            try await BoundedAsyncMap.values(Array(0..<6), maximumConcurrentTasks: 3) {
                try await operation.call($0)
            }
        }

        await operation.waitUntilStarted(count: 3)
        await operation.succeed(2, with: 20)
        await operation.waitUntilStarted(count: 4)
        await operation.succeed(0, with: 0)
        await operation.waitUntilStarted(count: 5)
        await operation.succeed(4, with: 40)
        await operation.waitUntilStarted(count: 6)
        await operation.succeed(5, with: 50)
        await operation.succeed(3, with: 30)
        await operation.succeed(1, with: 10)

        #expect(try await task.value == [0, 10, 20, 30, 40, 50])
        #expect(await operation.maximumActiveCount == 3)
    }

    @Test func failFastValuesCancelInFlightAndNeverSubmitQueuedInputs() async {
        let operation = ControlledAsyncCall<Int, Int>(cancellationBehavior: .throwCancellation)
        let task = Task {
            try await BoundedAsyncMap.values(Array(0..<8), maximumConcurrentTasks: 3) {
                try await operation.call($0)
            }
        }

        await operation.waitUntilStarted(count: 3)
        await operation.fail(1)

        do {
            _ = try await task.value
            Issue.record("Expected operation failure")
        } catch is CancellationError {
            Issue.record("Expected the original operation failure, not cancellation")
        } catch {
            // Expected.
        }

        #expect(await operation.startedKeys.count == 3)
        #expect(Set(await operation.startedKeys) == Set([0, 1, 2]))
    }

    @Test func resultsAreBoundedAndPreserveInputOrder() async throws {
        let operation = ControlledAsyncCall<Int, Int>(cancellationBehavior: .throwCancellation)
        let task = Task {
            try await BoundedAsyncMap.results(Array(0..<5), maximumConcurrentTasks: 3) {
                try await operation.call($0)
            }
        }

        await operation.waitUntilStarted(count: 3)
        #expect(await operation.maximumActiveCount == 3)
        await operation.succeed(2, with: 20)
        await operation.waitUntilStarted(count: 4)
        await operation.succeed(1, with: 10)
        await operation.waitUntilStarted(count: 5)
        await operation.succeed(4, with: 40)
        await operation.succeed(3, with: 30)
        await operation.succeed(0, with: 0)

        let results = try await task.value
        #expect(try results.map { try $0.get() } == [0, 10, 20, 30, 40])
        #expect(await operation.maximumActiveCount == 3)
    }

    @Test func partialFailureDoesNotDiscardSiblingResults() async throws {
        let operation = ControlledAsyncCall<Int, Int>(cancellationBehavior: .throwCancellation)
        let task = Task {
            try await BoundedAsyncMap.results(Array(0..<3), maximumConcurrentTasks: 2) {
                try await operation.call($0)
            }
        }

        await operation.waitUntilStarted(count: 2)
        await operation.succeed(0, with: 100)
        await operation.waitUntilStarted(count: 3)
        await operation.fail(1)
        await operation.succeed(2, with: 300)

        let results = try await task.value
        #expect(try results[0].get() == 100)
        if case .success = results[1] {
            Issue.record("Expected the middle operation to fail")
        }
        #expect(try results[2].get() == 300)
    }

    @Test func cancellationStopsSubmittingQueuedOperations() async {
        let operation = ControlledAsyncCall<Int, Int>(cancellationBehavior: .throwCancellation)
        let task = Task {
            try await BoundedAsyncMap.results(Array(0..<6), maximumConcurrentTasks: 2) {
                try await operation.call($0)
            }
        }

        await operation.waitUntilStarted(count: 2)
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("Expected cancellation")
        } catch is CancellationError {
            // Expected.
        } catch {
            Issue.record("Expected CancellationError, got \(error)")
        }

        let startedIDs = await operation.startedKeys
        #expect(Set(startedIDs) == Set([0, 1]))
        #expect(startedIDs.count == 2)
    }
}

struct AlphabetCountFanoutTests {
    @Test func boundsPeakPreservesLetterOrderAndDegradesFailuresToZero() async throws {
        let letters = Array("ABCDEFG").map(String.init)
        let indexByLetter = Dictionary(uniqueKeysWithValues: letters.enumerated().map { ($0.element, $0.offset) })
        let operation = ControlledAsyncCall<Int, Int>(cancellationBehavior: .throwCancellation)
        let task = Task {
            try await AlphabetCountFanout.counts(letters: letters) { letter in
                try await operation.call(indexByLetter[letter]!)
            }
        }

        await operation.waitUntilStarted(count: 4)
        await operation.succeed(3, with: 40)
        await operation.waitUntilStarted(count: 5)
        await operation.fail(1)
        await operation.waitUntilStarted(count: 6)
        await operation.succeed(5, with: 60)
        await operation.waitUntilStarted(count: 7)
        await operation.succeed(6, with: 70)
        await operation.succeed(4, with: 0)
        await operation.succeed(2, with: 30)
        await operation.succeed(0, with: 10)

        let counts = try await task.value
        #expect(counts.map(\.display) == ["A", "C", "D", "F", "G"])
        #expect(counts.map(\.count) == [10, 30, 40, 60, 70])
        #expect(await operation.maximumActiveCount == AlphabetCountFanout.maximumConcurrentTasks)
    }
}
