import Foundation
import Testing
@testable import PMSKit

// MARK: - StaticRangeContinuationPolicyTests

/// Routing tables for the three continuation functions. Precedence in every function is
/// halt > retry exhausted > request availability; the two retry functions differ only in the
/// backend-request reason (`.requestRebuildNeeded` vs `.validatorChanged`).
@Suite("Static range continuation policy")
struct StaticRangeContinuationPolicyTests {
    struct Row: Sendable, CustomTestStringConvertible {
        let note: String
        let isHalted: Bool
        let retryAttempt: StaticRangeRetryAttempt
        let hasRequest: Bool
        let expected: StaticRangeContinuationDisposition

        init(_ note: String, isHalted: Bool, isExhausted: Bool = false, hasRequest: Bool,
             expected: StaticRangeContinuationDisposition) {
            self.note = note
            self.isHalted = isHalted
            self.retryAttempt = StaticRangeRetryAttempt(attempt: isExhausted ? 4 : 1, isExhausted: isExhausted)
            self.hasRequest = hasRequest
            self.expected = expected
        }

        var testDescription: String { note }
    }

    @Test("Finished body routing", arguments: [
        Row("stops when pause or delete already owns the row",
            isHalted: true, hasRequest: true, expected: .halted),
        Row("adopted remainder requests backend auth rebuild",
            isHalted: false, hasRequest: false, expected: .requestNeeded(.requestRebuildNeeded)),
        Row("in-memory remainder continues directly",
            isHalted: false, hasRequest: true, expected: .startInSession),
    ])
    func afterFinishedBody(_ row: Row) {
        #expect(StaticRangeContinuationPolicy.afterFinishedBody(
            isHalted: row.isHalted,
            hasRequest: row.hasRequest
        ) == row.expected)
    }

    @Test("Offset mismatch routing", arguments: [
        Row("halt wins before considering retry exhaustion",
            isHalted: true, isExhausted: true, hasRequest: true, expected: .halted),
        Row("fails when retry budget is exhausted",
            isHalted: false, isExhausted: true, hasRequest: true, expected: .failExhausted),
        Row("adopted remainder routes through backend rebuild",
            isHalted: false, hasRequest: false, expected: .requestNeeded(.requestRebuildNeeded)),
        Row("retries in-session when request is available",
            isHalted: false, hasRequest: true, expected: .startInSession),
    ])
    func afterOffsetMismatch(_ row: Row) {
        #expect(StaticRangeContinuationPolicy.afterOffsetMismatch(
            isHalted: row.isHalted,
            retryAttempt: row.retryAttempt,
            hasRequest: row.hasRequest
        ) == row.expected)
    }

    @Test("Validator change routing", arguments: [
        Row("halt wins before unstable-source failure",
            isHalted: true, isExhausted: true, hasRequest: true, expected: .halted),
        Row("fails when restart budget is exhausted",
            isHalted: false, isExhausted: true, hasRequest: true, expected: .failExhausted),
        Row("adopted remainder routes through backend restart",
            isHalted: false, hasRequest: false, expected: .requestNeeded(.validatorChanged)),
        Row("restarts in-session when request is available",
            isHalted: false, hasRequest: true, expected: .startInSession),
    ])
    func afterValidatorChange(_ row: Row) {
        #expect(StaticRangeContinuationPolicy.afterValidatorChange(
            isHalted: row.isHalted,
            retryAttempt: row.retryAttempt,
            hasRequest: row.hasRequest
        ) == row.expected)
    }
}

// MARK: - StaticRangeFinishedBodyPolicyTests

@Suite("Static range finished body policy")
struct StaticRangeFinishedBodyPolicyTests {
    @Test("Cancel halt discards a finished body before stashing")
    func cancelHaltDiscards() {
        #expect(StaticRangeFinishedBodyPolicy.shouldDiscardBeforeStash(haltKind: .cancel))
        #expect(StaticRangeFinishedBodyPolicy.disposition(haltKind: .cancel) == .discardTemp)
    }

    @Test("Pause halt preserves a finished body and then stays paused (even before `.paused` is persisted)")
    func pauseHaltPreserves() {
        // The halt KIND is recorded synchronously at the halt site; the row status lands only at
        // the end of the pause chain. A body finishing inside that window must still be preserved.
        #expect(!StaticRangeFinishedBodyPolicy.shouldDiscardBeforeStash(haltKind: .pause))
        #expect(StaticRangeFinishedBodyPolicy.disposition(haltKind: .pause) == .writeThenPause)
    }

    @Test("Unhalted finished body continues normally")
    func unhaltedContinues() {
        #expect(!StaticRangeFinishedBodyPolicy.shouldDiscardBeforeStash(haltKind: nil))
        #expect(StaticRangeFinishedBodyPolicy.disposition(haltKind: nil) == .writeThenContinue)
    }
}

// MARK: - StaticRangeRemainderRequestPolicyTests

@Suite("Static range remainder request policy")
struct StaticRangeRemainderRequestPolicyTests {
    @Test("Remainder requests are always open-ended from the durable offset")
    func openEndedRange() {
        let policy = StaticRangeRemainderRequestPolicy()

        #expect(policy.rangeHeaderValue(offset: 0) == "bytes=0-")
        #expect(policy.rangeHeaderValue(offset: 500) == "bytes=500-")
        #expect(policy.rangeHeaderValue(offset: -10) == "bytes=0-")
    }

    @Test("Closed-range requests cover exactly [offset, offset + length - 1]")
    func closedRange() {
        let policy = StaticRangeRemainderRequestPolicy()

        #expect(policy.rangeHeaderValue(offset: 0, length: 100) == "bytes=0-99")
        #expect(policy.rangeHeaderValue(offset: 500, length: 250) == "bytes=500-749")
        #expect(policy.rangeHeaderValue(offset: -10, length: 100) == "bytes=0-99")
    }

    @Test("Remainder expected body bytes are known only with a total size")
    func expectedBodyBytes() {
        let policy = StaticRangeRemainderRequestPolicy()

        #expect(policy.expectedBodyBytes(offset: 400, expectedBytes: 1_000) == 600)
        #expect(policy.expectedBodyBytes(offset: 400, expectedBytes: nil) == nil)
        #expect(policy.expectedBodyBytes(offset: 1_200, expectedBytes: 1_000) == 0)
    }

    @Test("Closed segments expect their own length, not the whole-file remainder")
    func expectedBodyBytesForClosedSegment() {
        let policy = StaticRangeRemainderRequestPolicy()

        // Mid-file segment: its own length, never the remainder.
        #expect(policy.expectedBodyBytes(offset: 0, expectedBytes: 10_000, segmentLength: 512) == 512)
        #expect(policy.expectedBodyBytes(offset: 512, expectedBytes: 10_000, segmentLength: 512) == 512)
        // Tail segment: clamped to the remainder.
        #expect(policy.expectedBodyBytes(offset: 9_800, expectedBytes: 10_000, segmentLength: 512) == 200)
        // Unknown total: the closed segment's length is still exact.
        #expect(policy.expectedBodyBytes(offset: 512, expectedBytes: nil, segmentLength: 512) == 512)
        // nil segmentLength keeps open-ended remainder semantics.
        #expect(policy.expectedBodyBytes(offset: 400, expectedBytes: 1_000, segmentLength: nil) == 600)
        #expect(policy.expectedBodyBytes(offset: 400, expectedBytes: nil, segmentLength: nil) == nil)
    }

    @Test("Response status maps to a body write decision", arguments: [
        // 206 partial content appends the response body onto the durable partial.
        (206, StaticRangeBodyWrite.append),
        // 200 means the server ignored Range and sent the whole resource.
        (200, StaticRangeBodyWrite.replaceWhole),
        // 416 range-not-satisfiable means the durable partial already holds the whole file.
        (416, StaticRangeBodyWrite.alreadyComplete),
        // Any other status is a server failure carrying the code.
        (404, StaticRangeBodyWrite.failServer(status: 404)),
        (500, StaticRangeBodyWrite.failServer(status: 500)),
        (204, StaticRangeBodyWrite.failServer(status: 204)),
    ])
    func writeDecision(httpStatus: Int, expected: StaticRangeBodyWrite) {
        #expect(StaticRangeRemainderRequestPolicy().writeDecision(httpStatus: httpStatus) == expected)
    }

    struct NextStepRow: Sendable, CustomTestStringConvertible {
        let note: String
        let partialSize: Int
        let expectedBytes: Int?
        let bodyBytes: Int
        let expected: StaticRangeRemainderNext

        var testDescription: String { note }
    }

    @Test("Durable partial progress maps to the next remainder step", arguments: [
        NextStepRow(note: "known size: complete once the partial reaches the expected size",
                    partialSize: 130, expectedBytes: 130, bodyBytes: 30, expected: .complete),
        NextStepRow(note: "known size: complete once the partial passes the expected size",
                    partialSize: 131, expectedBytes: 130, bodyBytes: 31, expected: .complete),
        NextStepRow(note: "known size: continue from the new durable offset while bytes remain",
                    partialSize: 100, expectedBytes: 130, bodyBytes: 100, expected: .continueFrom(offset: 100)),
        NextStepRow(note: "known size: a body that added zero bytes but is not complete is a stall",
                    partialSize: 50, expectedBytes: 130, bodyBytes: 0, expected: .stalled),
        NextStepRow(note: "unknown size: a successful open-ended remainder is final",
                    partialSize: 9_999, expectedBytes: nil, bodyBytes: 9_999, expected: .complete),
        NextStepRow(note: "unknown size: an empty successful open-ended remainder is final",
                    partialSize: 0, expectedBytes: nil, bodyBytes: 0, expected: .complete),
    ])
    func nextStep(_ row: NextStepRow) {
        #expect(StaticRangeRemainderRequestPolicy().nextStep(
            partialSize: row.partialSize,
            expectedBytes: row.expectedBytes,
            bodyBytes: row.bodyBytes
        ) == row.expected)
    }
}

// MARK: - StaticRangeSegmentMarkerTests

@Suite("Static range segment marker")
struct StaticRangeSegmentMarkerTests {
    @Test("Current marker round-trips offset and exact attempt")
    func currentRoundTrips() {
        let attemptID = DownloadAttemptID(rawValue: "attempt-A")!
        let marker = StaticRangeSegmentMarker.value(offset: 512, attemptID: attemptID)
        #expect(marker == "lbs-segment:v3:512:attempt-A")
        #expect(StaticRangeSegmentMarker.parse(marker) == 512)
        #expect(StaticRangeSegmentMarker.attemptIdentity(marker) == attemptID)
        #expect(StaticRangeSegmentMarker.version(marker) == .currentV3)
        #expect(BackgroundDownloadTaskIdentity.markerVersion(taskDescription: marker)
                == .currentSegmentV3)
    }

    @Test("Combined description round-trips row offset and attempt")
    func combinedDescriptionRoundTrips() {
        let description = StaticRangeSegmentMarker.taskDescription(
            ratingKey: "movie-123", offset: 536_870_912, attemptID: DownloadAttemptID(rawValue: "attempt-A")!)
        #expect(StaticRangeSegmentMarker.parse(description) == 536_870_912)
        #expect(StaticRangeSegmentMarker.attemptIdentity(description) ==
            DownloadAttemptID(rawValue: "attempt-A"))
        #expect(StaticRangeSegmentMarker.ratingKey(fromTaskDescription: description) == "movie-123")
    }

    @Test("v1 v2 and malformed segment markers are not parsed")
    func legacyAndMalformedAreRejected() {
        for marker in [
            "lbs-segment:v1:512", "lbs-segment:v2:512:attempt-A",
            "lbs-segment:v3:", "lbs-segment:v3:abc:attempt-A",
            "lbs-segment:v3:-1:attempt-A", "lbs-segment:v3:512:",
        ] {
            #expect(StaticRangeSegmentMarker.parse(marker) == nil)
            #expect(StaticRangeSegmentMarker.attemptIdentity(marker) == nil)
            #expect(StaticRangeSegmentMarker.version(marker) == nil)
        }
    }

    @Test("Plain rating keys remain unchanged")
    func plainRatingKey() {
        #expect(StaticRangeSegmentMarker.ratingKey(fromTaskDescription: "movie-123") == "movie-123")
        #expect(StaticRangeSegmentMarker.parse("movie-123") == nil)
    }
}

@Suite("Download attempt marker")
struct DownloadAttemptMarkerTests {
    @Test("Current marker round-trips key and exact attempt")
    func roundTrips() {
        let attemptID = DownloadAttemptID(rawValue: "attempt-A")!
        let description = DownloadAttemptMarker.taskDescription(
            ratingKey: "movie-123", attemptID: attemptID)
        #expect(description.contains("lbs-attempt:v2:attempt-A"))
        #expect(DownloadAttemptMarker.attemptIdentity(fromTaskDescription: description) == attemptID)
        #expect(DownloadAttemptMarker.ratingKey(fromTaskDescription: description) == "movie-123")
        #expect(DownloadAttemptMarker.version(fromTaskDescription: description) == .currentV2)
    }

    @Test("v1 attempt markers are rejected")
    func legacyV1AttemptMarkerRejected() {
        let legacy = "movie-123\u{1F}lbs-attempt:v1:attempt-A"
        #expect(DownloadAttemptMarker.attemptIdentity(fromTaskDescription: legacy) == nil)
        #expect(DownloadAttemptMarker.version(fromTaskDescription: legacy) == nil)
    }

    @Test("Unified identity accessor reads both current lanes")
    func unifiedAttemptAccessor() {
        let segment = StaticRangeSegmentMarker.taskDescription(
            ratingKey: "movie-123", offset: 512, attemptID: DownloadAttemptID(rawValue: "attempt-A")!)
        let opaque = DownloadAttemptMarker.taskDescription(
            ratingKey: "movie-123", attemptID: DownloadAttemptID(rawValue: "attempt-B")!)
        #expect(BackgroundDownloadTaskIdentity.attemptIdentity(taskDescription: segment) ==
            DownloadAttemptID(rawValue: "attempt-A"))
        #expect(BackgroundDownloadTaskIdentity.attemptIdentity(taskDescription: opaque) ==
            DownloadAttemptID(rawValue: "attempt-B"))
        #expect(BackgroundDownloadTaskIdentity.attemptIdentity(
            taskDescription: "movie-123") == nil)
    }
}

// MARK: - StaticRangeTaskHealthPolicyTests

@Suite("Foreground static range health policy")
struct StaticRangeTaskHealthPolicyTests {
    private let policy = StaticRangeTaskHealthPolicy()
    private let length = 512 * 1_024 * 1_024

    private func verdict(active: Double = 70, duration: Double = 60,
                         baseline: Int = 0, bytes: Int = 60 * 60 * 1_024,
                         length: Int? = nil, context: String = "background_wake",
                         used: Bool = false) -> StaticRangeTaskHealthPolicy.Decision {
        policy.decide(activeSeconds: active, sampleSeconds: duration,
                      baselineBytes: baseline, currentBytes: bytes,
                      rangeLength: length ?? self.length,
                      creationContext: context, recoveryUsed: used)
    }

    @Test func settleAndWindow() {
        #expect(policy.settleSeconds == 10)
        #expect(policy.windowSeconds == 60)
        #expect(verdict(active: 69) == .insufficientWindow)
        #expect(verdict(duration: 59) == .insufficientWindow)
        #expect(verdict() == .reissue)
    }

    @Test func rateBoundary() {
        #expect(verdict(bytes: 128 * 1_024 * 60 - 1) == .reissue)
        #expect(verdict(bytes: 128 * 1_024 * 60) == .rateAboveGate)
        #expect(verdict(bytes: 0) == .reissue)
    }

    @Test func remainingTimeAndNearFinish() {
        let bytes = 60 * 60 * 1_024
        #expect(verdict(bytes: bytes, length: bytes + 60 * 1_024 * 600) == .nearFinish)
        #expect(verdict(bytes: bytes, length: bytes + 60 * 1_024 * 600 + 1) == .reissue)
        #expect(verdict(bytes: length, length: length) == .nearFinish)
        #expect(verdict(bytes: 0, length: 0) == .nearFinish)
    }

    @Test func discardCapIncludingExactBoundaryAndFreshCounter() {
        let cap = 256 * 1_024 * 1_024
        #expect(policy.maximumDiscardBytes == cap)
        #expect(verdict(baseline: cap - 60, bytes: cap) == .reissue)
        #expect(verdict(baseline: cap - 60, bytes: cap + 1) == .discardCap)
        #expect(!policy.canDiscard(cap + 1))
        #expect(policy.canDiscard(cap))
    }

    @Test func provenanceAndOneShot() {
        for context in ["unknown", "foreground", "inactive"] {
            #expect(verdict(context: context) == .provenance)
        }
        #expect(verdict(used: true) == .alreadyUsed)
    }

    @Test func counterReset() {
        #expect(verdict(baseline: 100, bytes: 99) == .counterReset)
    }

    @Test func injectableGates() {
        let custom = StaticRangeTaskHealthPolicy(settleSeconds: 1, windowSeconds: 2,
            maximumRate: 10, minimumRemainingSeconds: 3, maximumDiscardBytes: 20)
        #expect(custom.decide(activeSeconds: 3, sampleSeconds: 2, baselineBytes: 0,
            currentBytes: 10, rangeLength: 100, creationContext: "background_wake",
            recoveryUsed: false) == .reissue)
        #expect(custom.resultSeconds == 30)
    }
}
