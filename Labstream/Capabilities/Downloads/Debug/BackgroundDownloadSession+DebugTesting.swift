#if DEBUG
import Foundation
import PMSKit

extension BackgroundDownloadSession {
    static func debugDownloadFaultArgument() -> DebugDownloadFaultURLProtocol.Fault? {
        let args = ProcessInfo.processInfo.arguments
        let configuredDropBytes: Int = {
            guard let idx = args.firstIndex(of: "--vp-probe-range-drop-after-bytes"),
                  args.indices.contains(idx + 1),
                  let bytes = Int(args[idx + 1]), bytes > 0 else { return 2 * 1_024 * 1_024 }
            return bytes
        }()
        if let idx = args.firstIndex(of: "--vp-probe-download-fault"),
           args.indices.contains(idx + 1) {
            switch args[idx + 1] {
            case "validator-flip": return .validatorFlip
            case "401-mid-train": return .unauthorizedMidTrain
            case "held-body-pause": return .heldBodyPause
            case "held-body-delete": return .heldBodyDelete
            case "write-failure": return .writeFailure
            case "416-restart": return .range416Restart
            case "200-replace": return .range200Replace
            case "held-body-relaunch": return .heldBodyRelaunch
            case "drain-pause": return .drainPause
            case "drain-delete": return .drainDelete
            case "double-connection-drop":
                return .repeatedConnectionDrop(afterBytes: configuredDropBytes, count: 2)
            default: break
            }
        }
        if let idx = args.firstIndex(of: "--vp-probe-range-drop-after-bytes"),
           args.indices.contains(idx + 1),
           let bytes = Int(args[idx + 1]), bytes > 0 {
            return .connectionDrop(afterBytes: bytes)
        }
        return nil
    }

    /// Break the foreground URLSession/delegate retain cycle used by deterministic transport
    /// tests. Production background-session lifetime remains OS-owned and is never invalidated.
    func invalidateInjectedSessionForTesting() {
        guard debugInjectedProtocolClasses != nil else { return }
        debugURLSession.invalidateAndCancel()
    }

    /// Invalidate an injected test URLSession and wait for pending `getAllTasks` callbacks,
    /// in-flight durable checkpoint callbacks, final `didBecomeInvalidWithError` delivery, and
    /// queued `rangeIOQueue` callbacks before test teardown deletes the store root. Bounded by a
    /// safety timeout so a failing fixture cannot hang teardown indefinitely.
    func drainInjectedSessionForTesting(timeout: TimeInterval = 5) async {
        let deadline = DownloadStoreDeadline.after(timeout)
        await debugWaitForPendingSessionQueries(deadline: deadline)
        await debugWaitForPendingCheckpoints(deadline: deadline)
        guard debugInjectedProtocolClasses != nil else {
            await drainRangeIOForTesting(deadline: deadline)
            return
        }
        debugURLSession.invalidateAndCancel()
        await debugWaitForSessionInvalidation(deadline: deadline)
        await debugWaitForPendingCheckpoints(deadline: deadline)
        await drainRangeIOForTesting(deadline: deadline)
    }

    var healthBookkeepingForTesting: (used: Int, waiting: Int, refills: Int) {
        debugLock.withLock { debugHealthBookkeepingCounts }
    }

    func healthTasksForTesting() async -> [URLSessionTask] { await debugURLSession.allTasks }

    func forgetRangeTaskForTesting(_ identifier: Int) {
        _ = debugLock.withLock { debugRangeInflight.removeValue(forKey: identifier) }
    }

    func forgetHealthProvenanceForTesting() {
        debugLock.withLock {
            for (id, entry) in debugRangeInflight {
                debugRangeInflight[id] = RangeTransfer(
                    ratingKey: entry.ratingKey, attemptID: entry.attemptID,
                    request: entry.request, destination: entry.workingURL,
                    expectedBytes: entry.expectedBytes, baseOffset: entry.baseOffset,
                    segmentLength: entry.segmentLength, responseStatus: entry.responseStatus,
                    bodyBytesWritten: entry.bodyBytesWritten, remainderReason: entry.remainderReason)
            }
        }
    }

    /// Who owns the publication of the body at `key`'s capture path.
    func opaquePublicationOwnerForTesting(_ key: DownloadAttemptKey) -> FinishedBodyPublicationOwner? {
        debugStore.forwardOnlyCapturedBodyURL(for: key)
            .flatMap { debugOpaquePublicationOwner(of: $0.standardizedFileURL) }
    }

    /// Queue one more publication of the body at `key`'s capture path, beside whatever owns it:
    /// the second publisher the claim now prevents. Publication must still be idempotent.
    func queueCompetingOpaquePublicationForTesting(_ key: DownloadAttemptKey) {
        guard let captured = debugStore.forwardOnlyCapturedBodyURL(for: key),
              let destination = debugStore.attemptWorkingFileURL(for: key) else { return }
        let currency = debugCheckpointCurrency(for: key)
        let entry = OpaqueTransfer(attemptKey: key, destination: destination)
        debugRangeIOQueue.async { [self] in
            debugFinishOpaqueBody(entry: entry, response: nil, requestURL: nil, stash: captured, currency: currency)
        }
    }

    func sweepRangeBodiesForTesting(durable: Bool) {
        if durable { debugSweepOrphanedDurableHeldRangeSegments() }
        else { debugSweepOrphanedRangeBodyStashes(liveTaskIdentifiers: []) }
    }

    func claimRangeBodyForTesting(_ url: URL, for key: DownloadAttemptKey, bytes: Int, offset: Int? = nil) {
        debugClaimRangeBody(url, for: key, bytes: bytes, offset: offset)
    }

    func releaseRangeBodyForTesting(_ url: URL) { debugReleaseRangeBodyClaim(url) }

    /// P6 scheduling seam invokes the same physical append primitive; no fixture copy algorithm.
    func appendFileForP6Testing(at source: URL, onto destination: URL) throws -> Int {
        guard let record = debugStore.records.first(where: { record in
            guard let id = record.attemptID else { return false }
            return debugStore.attemptWorkingFileURL(for: .init(ratingKey: record.ratingKey, attemptID: id))?
                .standardizedFileURL == destination.standardizedFileURL
        }), let id = record.attemptID else { throw CancellationError() }
        return try debugAppendFile(at: source, onto: destination,
                                   for: .init(ratingKey: record.ratingKey, attemptID: id))
    }

    func mutateWorkingPathForP6Testing(_ key: DownloadAttemptKey, stash: URL?,
                                         completion: @escaping @Sendable () -> Void) {
        guard let destination = debugStore.attemptWorkingFileURL(for: key) else { completion(); return }
        let entry = RangeTransfer(ratingKey: key.ratingKey, attemptID: key.attemptID,
            request: nil, destination: destination, expectedBytes: 4, baseOffset: debugFileSize(at: destination) ?? 0,
            segmentLength: nil, responseStatus: nil, bodyBytesWritten: 0, remainderReason: nil)
        if let stash { debugClaimRangeBody(stash, for: key, bytes: 4) }
        debugRangeIOQueue.async { [self] in
            if let stash {
                debugApplyFinishedRangeBody(entry: entry, write: .replaceWhole, stash: stash,
                    validator: nil, contentRangeStart: nil, contentRangeTotal: nil,
                    responseContentLength: 4, bodyTrainEpoch: 0)
            } else { debugRestartRangeFromChangedResource(entry: entry) }
            completion()
        }
    }

    func deliverSystemCancellationForP6Testing(heartbeat: @escaping @Sendable () -> Void) async {
        guard let task = await debugURLSession.allTasks.first else { return }
        let session = debugURLSession
        session.delegateQueue.addOperation { [self] in
            urlSession(session, task: task, didCompleteWithError: NSError(
                domain: NSURLErrorDomain, code: NSURLErrorCancelled, userInfo: [
                    NSURLErrorBackgroundTaskCancelledReasonKey: NSURLErrorCancelledReasonBackgroundUpdatesDisabled]))
            session.delegateQueue.addOperation(heartbeat)
        }
    }

    func holdRangeIOForTesting() { debugRangeIOQueue.suspend() }
    func releaseRangeIOForTesting() { debugRangeIOQueue.resume() }

    /// Join callbacks already enqueued on the serialized range queue without a settling poll.
    func drainRangeIOForTesting(timeout: TimeInterval = 5) async {
        await drainRangeIOForTesting(deadline: .after(timeout))
    }

    func drainRangeIOForTesting(deadline: DownloadStoreDeadline) async {
        guard deadline.remaining > 0, !Task.isCancelled else { return }
        let waiter = DownloadBoundedWaiter<Void>()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !waiter.isAlreadyResolved else {
                    waiter.install(continuation)
                    return
                }
                waiter.armTimer(deadline: deadline) { () }
                debugRangeIOQueue.async {
                    waiter.resolve((), runCleanup: false)
                }
                waiter.install(continuation)
            }
        } onCancel: {
            waiter.resolve((), runCleanup: false)
        }
    }

    func claimedRangeBodiesForTesting() -> Set<URL> { debugLock.withLock { Set(debugClaimedRangeBodyURLs.keys) } }

    func transportRetryCountForTesting(_ key: DownloadAttemptKey) -> Int {
        debugLock.withLock { debugRetryCounts[key] ?? 0 }
    }

    func installHeldBodyForTesting(_ url: URL, for key: DownloadAttemptKey, offset: Int, length: Int) {
        debugLock.withLock {
            debugClaimedRangeBodyURLs[url.standardizedFileURL] = (key, length, offset, debugRangeTrainEpochs[key] ?? 0)
            debugHeldRangeSegments[key, default: [:]][offset] = (url, length, nil)
        }
    }

    func drainHeldBodiesForTesting(_ key: DownloadAttemptKey) -> Int {
        guard let destination = debugStore.attemptWorkingFileURL(for: key) else { return -1 }
        return debugDrainHeldRangeSegments(for: key, destination: destination,
                                           expectedBytes: debugStore.sourceExactBytes(for: key))
    }

    func reportRangeProgressForTesting(bytes: Int) async {
        let tasks = await debugURLSession.allTasks
        guard let task = tasks.compactMap({ $0 as? URLSessionDownloadTask }).first else { return }
        urlSession(debugURLSession, downloadTask: task, didWriteData: Int64(bytes),
                   totalBytesWritten: Int64(bytes), totalBytesExpectedToWrite: task.countOfBytesExpectedToReceive)
    }

    func recoverMissingRangeBodyForTesting(_ key: DownloadAttemptKey, hasRequest: Bool) -> Bool {
        guard let destination = debugStore.attemptWorkingFileURL(for: key) else { return false }
        let entry = RangeTransfer(ratingKey: key.ratingKey, attemptID: key.attemptID,
                                  request: hasRequest ? URLRequest(url: URL(string: "https://example.invalid/body")!) : nil,
                                  destination: destination, expectedBytes: debugStore.sourceExactBytes(for: key),
                                  baseOffset: 0, segmentLength: nil, responseStatus: nil,
                                  bodyBytesWritten: 0, remainderReason: nil)
        // This legacy DEBUG-only fixture exposes a synchronous acknowledgement. Production
        // callbacks use the nonblocking helper; bound this fixture's wait independently.
        let settled = DispatchSemaphore(value: 0)
        let admitted = debugRecoverRangeMoveFailure(entry: entry, error: CocoaError(.fileNoSuchFile),
            stage: "test", settled: { settled.signal() })
        guard admitted, settled.wait(timeout: .now() + 2) == .success else { return false }
        // `settled()` fires inside `withDurableStaticCheckpoint`'s completion on `rangeIOQueue`
        // before its enclosing `defer` releases the checkpoint's background-completion operation;
        // join the serial queue so callers observe the settled count deterministically.
        debugRangeIOQueue.sync {}
        return true
    }

    func continueRangeAfterBodyForTesting(_ key: DownloadAttemptKey, partialSize: Int) {
        guard let destination = debugStore.attemptWorkingFileURL(for: key) else { return }
        debugContinueRangeAfterBody(entry: RangeTransfer(ratingKey: key.ratingKey, attemptID: key.attemptID,
            request: nil, destination: destination, expectedBytes: 100, baseOffset: 0,
            segmentLength: nil, responseStatus: 206, bodyBytesWritten: partialSize,
            remainderReason: nil), partialSize: partialSize)
    }

    func beginBackgroundCompletionOperationForTesting() {
        let operation = debugBeginPendingBackgroundCompletionOperation(kind: .append)
        debugLock.withLock { testingBackgroundOperations.append(operation) }
    }

    func endBackgroundCompletionOperationForTesting() {
        guard let operation = debugLock.withLock({ testingBackgroundOperations.popLast() }) else { return }
        debugEndPendingBackgroundCompletionOperation(operation)
    }

    func finishBackgroundEventsForTesting(identifier: String) {
        debugFireBackgroundCompletionWhenFinalizationIsSafe(identifier: identifier)
    }

    var startupAdmissionIsActiveForTesting: Bool { debugIsStartupAdmissionActive }

    func backgroundDeferredRevalidationKeysForTesting() -> Set<DownloadAttemptKey> {
        debugBackgroundWakeCoordinator.deferredRevalidationKeysForTesting
    }

    /// D6 regression seam: the consecutive-truncation budget is only mutated inside
    /// `finalizeTransferredFile` (an AVPlayer-validated finalize that is impractical to drive from a
    /// unit test), so expose read/seed access — guarded by the same `finalizationStateQueue` — to
    /// prove `halt()` clears the count when the row is cancelled/deleted.
    func truncationFailureCountForTesting(ratingKey: String) -> Int {
        guard let attemptID = debugCurrentAttemptIdentity(ratingKey: ratingKey) else { return 0 }
        return debugStore.truncationStrikes(
            for: DownloadAttemptKey(ratingKey: ratingKey, attemptID: attemptID))
    }

    func seedTruncationFailureCountForTesting(_ count: Int, ratingKey: String) {
        guard let attemptID = debugCurrentAttemptIdentity(ratingKey: ratingKey) else { return }
        let key = DownloadAttemptKey(ratingKey: ratingKey, attemptID: attemptID)
        for index in 0..<count {
            _ = debugStore.recordTruncationStrike(for: key, outcomeID: "seed-\(index)")
        }
    }

    /// #212 regression seam: run the production off-head finished-body flow — the caller's
    /// background-completion gate operation wrapping `applyFinishedRangeBody` on `rangeIOQueue`,
    /// exactly as `finishRangeRemainder`'s `.append` dispatch does — for a synthesized held
    /// segment (durable bytes < `baseOffset`, closed `segmentLength`). Tests use it to prove the
    /// gate cannot hit zero between this call returning and the held-lifecycle completion
    /// re-establishing the train slot / rebuild-grace hold.
    func applyFinishedHeldRangeBodyForTesting(
        attemptKey: DownloadAttemptKey,
        workingURL: URL,
        expectedBytes: Int?,
        baseOffset: Int,
        segmentLength: Int,
        stash: URL,
        contentRangeStart: Int?,
        adopted: Bool = false, validator: String? = nil, contentRangeTotal: Int? = nil,
        onApplied: (@Sendable () -> Void)? = nil
    ) {
        let entry = RangeTransfer(
            ratingKey: attemptKey.ratingKey, attemptID: attemptKey.attemptID, request: nil,
            destination: workingURL, expectedBytes: expectedBytes, baseOffset: baseOffset,
            segmentLength: segmentLength, responseStatus: 206, bodyBytesWritten: 0,
            remainderReason: adopted ? StaticRangeTrainIntegrityPolicy.deadFinishAdoptedReason : nil)
        let backgroundOperation = debugBeginPendingBackgroundCompletionOperation(kind: .append)
        debugBeginPendingStaticRangeWork(ratingKey: entry.ratingKey)
        debugRangeIOQueue.async { [self] in
            debugApplyFinishedRangeBody(entry: entry, write: .append, stash: stash,
                                        validator: validator, contentRangeStart: contentRangeStart,
                                        contentRangeTotal: contentRangeTotal,
                                        responseContentLength: segmentLength,
                                        bodyTrainEpoch: 0)
            debugEndPendingStaticRangeWork(ratingKey: entry.ratingKey)
            debugEndPendingBackgroundCompletionOperation(backgroundOperation)
            onApplied?()
        }
    }
}

/// Test-only URLProtocol used by the download probe to inject faults into real static-range tasks
/// without mutating host networking. Healthy requests are proxied through a URLSession whose
/// protocol list excludes this class; scenarios can alter validators, synthesize one 401, or fail
/// one streamed body with `NSURLErrorNetworkConnectionLost`.
final class DebugDownloadFaultURLProtocol: URLProtocol, URLSessionDataDelegate, @unchecked Sendable {
    enum Fault: Sendable {
        case connectionDrop(afterBytes: Int)
        case repeatedConnectionDrop(afterBytes: Int, count: Int)
        case validatorFlip
        case unauthorizedMidTrain
        case heldBodyPause
        case heldBodyDelete
        case writeFailure
        case range416Restart
        case range200Replace
        case heldBodyRelaunch
        case drainPause
        case drainDelete

        var label: String {
            switch self {
            case .connectionDrop: "connection-drop"
            case .repeatedConnectionDrop: "double-connection-drop"
            case .validatorFlip: "validator-flip"
            case .unauthorizedMidTrain: "401-mid-train"
            case .heldBodyPause: "held-body-pause"
            case .heldBodyDelete: "held-body-delete"
            case .writeFailure: "write-failure"
            case .range416Restart: "416-restart"
            case .range200Replace: "200-replace"
            case .heldBodyRelaunch: "held-body-relaunch"
            case .drainPause: "drain-pause"
            case .drainDelete: "drain-delete"
            }
        }
    }

    private static let handledKey = "LabstreamDebugDownloadFaultHandled"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var configuredFault: Fault?
    nonisolated(unsafe) private static var injectedDropCount = 0
    nonisolated(unsafe) private static var didInjectUnauthorized = false
    nonisolated(unsafe) private static var didAssignInitialZeroValidator = false
    nonisolated(unsafe) private static var didInjectWriteFailure = false
    nonisolated(unsafe) private static var didInject416 = false
    nonisolated(unsafe) private static var didInject200 = false
    nonisolated(unsafe) private static var drainDelayCount = 0

    private var upstreamTask: URLSessionDataTask?
    private var session: URLSession?
    private var delivered = 0
    private var responseValidator: String?
    private var finishedInjectedBody = false

    static func configure(_ fault: Fault) {
        lock.lock()
        configuredFault = fault
        injectedDropCount = 0
        didInjectUnauthorized = false
        didAssignInitialZeroValidator = false
        didInjectWriteFailure = false
        didInject416 = false
        didInject200 = false
        drainDelayCount = 0
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard URLProtocol.property(forKey: handledKey, in: request) == nil,
              request.value(forHTTPHeaderField: "Range") != nil,
              request.url?.scheme == "http" || request.url?.scheme == "https" else { return false }
        lock.lock()
        let fault = configuredFault
        lock.unlock()
        guard let fault else { return false }
        if case .repeatedConnectionDrop = fault {
            // Repeated-reset coverage is specifically the segment-zero resume chain. Sibling
            // segments start concurrently; faulting any two of them would prove only parallel
            // failures, not reset→blob adoption→second reset on the same logical segment.
            // Derive the boundary from the live regime (it honors the DEBUG segment-size
            // override): a hardcoded 512 MiB survived the shrink to 64 MiB segments and let the
            // two drops land on two different concurrent siblings.
            let firstSegmentEnd = StaticRangeTransferConfiguration.segmentBytes - 1
            return rangeEnd(request.value(forHTTPHeaderField: "Range")).map { $0 <= firstSegmentEnd } ?? false
        }
        return true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let rangeStart = Self.rangeStart(request.value(forHTTPHeaderField: "Range")) ?? 0
        Self.lock.lock()
        let fault = Self.configuredFault
        var injectUnauthorized = false
        var inject416 = false
        var inject200 = false
        switch fault {
        case .validatorFlip:
            if rangeStart == 0, !Self.didAssignInitialZeroValidator {
                Self.didAssignInitialZeroValidator = true
                responseValidator = "\"labstream-fault-validator-v1\""
            } else {
                responseValidator = "\"labstream-fault-validator-v2\""
            }
        case .unauthorizedMidTrain:
            if rangeStart > 0, !Self.didInjectUnauthorized {
                Self.didInjectUnauthorized = true
                injectUnauthorized = true
            }
        case .range416Restart:
            if rangeStart > 0, !Self.didInject416 {
                Self.didInject416 = true
                inject416 = true
            }
        case .range200Replace:
            if rangeStart > 0, !Self.didInject200 {
                Self.didInject200 = true
                inject200 = true
            } else {
                responseValidator = "\"labstream-fault-200-v1\""
            }
        default:
            break
        }
        Self.lock.unlock()

        if injectUnauthorized {
            let response = HTTPURLResponse(url: request.url!, statusCode: 401,
                                           httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Length": "0"])!
            AppDiagnostics.record(.downloads, "downloads.fault_injected", fields: [
                "scenario": .label("401-mid-train"),
                "range_start": .int(rangeStart),
            ])
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        if inject416 {
            // Give the bounded head response and at least one sibling apply enough time to land so
            // the 416 observes durableBytes > its synthetic total while stale train work exists.
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self else { return }
                let response = HTTPURLResponse(url: self.request.url!, statusCode: 416,
                                               httpVersion: "HTTP/1.1",
                                               headerFields: [
                                                "Content-Length": "0",
                                                "Content-Range": "bytes */1",
                                               ])!
                self.finishedInjectedBody = true
                AppDiagnostics.record(.downloads, "downloads.fault_injected", fields: [
                    "scenario": .label("416-restart"),
                    "range_start": .int(rangeStart),
                    "server_total": .int(1),
                ])
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocolDidFinishLoading(self)
            }
            return
        }

        if inject200 {
            // Let the v1 head append and v1 sibling bodies enter held/apply state first. The tiny
            // v2 200 is nevertheless adoptable through the production changed-validator rule,
            // driving the real replaceWhole + sibling teardown path without a multi-GB body.
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self else { return }
                let response = HTTPURLResponse(url: self.request.url!, statusCode: 200,
                                               httpVersion: "HTTP/1.1",
                                               headerFields: [
                                                "Content-Length": "1",
                                                "ETag": "\"labstream-fault-200-v2\"",
                                               ])!
                self.finishedInjectedBody = true
                AppDiagnostics.record(.downloads, "downloads.fault_injected", fields: [
                    "scenario": .label("200-replace"),
                    "range_start": .int(rangeStart),
                    "body_bytes": .int(1),
                ])
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: Data([0]))
                self.client?.urlProtocolDidFinishLoading(self)
            }
            return
        }

        let mutable = (request as NSURLRequest).mutableCopy() as! NSMutableURLRequest
        URLProtocol.setProperty(true, forKey: Self.handledKey, in: mutable)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = []
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        self.session = session
        let task = session.dataTask(with: mutable as URLRequest)
        self.upstreamTask = task
        task.resume()
    }

    override func stopLoading() {
        upstreamTask?.cancel()
        upstreamTask = nil
        session?.invalidateAndCancel()
        session = nil
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let deliveredResponse: URLResponse
        if let responseValidator, let http = response as? HTTPURLResponse {
            var headers = http.allHeaderFields.reduce(into: [String: String]()) { result, pair in
                let key = String(describing: pair.key)
                if key.caseInsensitiveCompare("ETag") != .orderedSame {
                    result[key] = String(describing: pair.value)
                }
            }
            headers["ETag"] = responseValidator
            deliveredResponse = HTTPURLResponse(url: http.url ?? request.url!,
                                                statusCode: http.statusCode,
                                                httpVersion: "HTTP/1.1",
                                                headerFields: headers) ?? response
            Self.lock.lock()
            let supportingScenario: String
            if case .range200Replace? = Self.configuredFault {
                supportingScenario = "200-replace-support"
            } else {
                supportingScenario = "validator-flip"
            }
            Self.lock.unlock()
            AppDiagnostics.record(.downloads, "downloads.fault_injected", fields: [
                "scenario": .label(supportingScenario),
                "range_start": .int(Self.rangeStart(request.value(forHTTPHeaderField: "Range")) ?? 0),
                "validator_generation": .label(responseValidator.hasSuffix("v1\"") ? "v1" : "v2"),
            ])
        } else {
            deliveredResponse = response
        }
        client?.urlProtocol(self, didReceive: deliveredResponse, cacheStoragePolicy: .notAllowed)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        Self.lock.lock()
        let threshold: Int
        let dropLimit: Int
        switch Self.configuredFault {
        case .connectionDrop(let afterBytes):
            threshold = afterBytes
            dropLimit = 1
        case .repeatedConnectionDrop(let afterBytes, let count):
            threshold = afterBytes
            dropLimit = count
        default:
            threshold = 0
            dropLimit = 0
        }
        let mayInjectDrop = Self.injectedDropCount < dropLimit
        let fault = Self.configuredFault
        Self.lock.unlock()

        // Validator comparison happens when the download body finishes, not when URLSession
        // delivers response headers. Letting every real full-size segment complete makes this
        // deterministic fault take minutes and several gigabytes. End each mutated response after
        // a small body: the real delegate/stash/apply path still runs, and validator integrity is
        // deliberately checked before body-length/alignment handling.
        let rangeStart = Self.rangeStart(request.value(forHTTPHeaderField: "Range")) ?? 0
        let shouldFinishSmallBody: Bool
        switch fault {
        case .validatorFlip:
            shouldFinishSmallBody = true
        case .heldBodyPause, .heldBodyDelete, .heldBodyRelaunch:
            shouldFinishSmallBody = rangeStart > 0
        case .writeFailure:
            shouldFinishSmallBody = rangeStart == 0
        case .range416Restart:
            shouldFinishSmallBody = true
        case .range200Replace:
            shouldFinishSmallBody = true
        default:
            shouldFinishSmallBody = false
        }
        if shouldFinishSmallBody {
            let finishAfterBytes = 64 * 1_024
            let remaining = max(0, finishAfterBytes - delivered)
            let emitCount = min(remaining, data.count)
            if emitCount > 0 {
                client?.urlProtocol(self, didLoad: data.prefix(emitCount))
                delivered += emitCount
            }
            if delivered >= finishAfterBytes, !finishedInjectedBody {
                finishedInjectedBody = true
                if case .heldBodyPause? = fault {
                    AppDiagnostics.record(.downloads, "downloads.fault_injected", fields: [
                        "scenario": .label("held-body-pause"),
                        "range_start": .int(rangeStart),
                        "after_bytes": .int(delivered),
                    ])
                } else if case .heldBodyDelete? = fault {
                    AppDiagnostics.record(.downloads, "downloads.fault_injected", fields: [
                        "scenario": .label("held-body-delete"),
                        "range_start": .int(rangeStart),
                        "after_bytes": .int(delivered),
                    ])
                } else if case .heldBodyRelaunch? = fault {
                    AppDiagnostics.record(.downloads, "downloads.fault_injected", fields: [
                        "scenario": .label("held-body-relaunch"),
                        "range_start": .int(rangeStart),
                        "after_bytes": .int(delivered),
                    ])
                }
                dataTask.cancel()
                client?.urlProtocolDidFinishLoading(self)
            }
            return
        }

        guard threshold > 0, mayInjectDrop else {
            client?.urlProtocol(self, didLoad: data)
            return
        }

        let remaining = threshold - delivered
        if remaining <= 0 {
            failOnce(dataTask)
            return
        }

        let emitCount = min(remaining, data.count)
        if emitCount > 0 {
            client?.urlProtocol(self, didLoad: data.prefix(emitCount))
            delivered += emitCount
        }
        if delivered >= threshold {
            failOnce(dataTask)
        }
    }

    private func failOnce(_ dataTask: URLSessionDataTask) {
        Self.lock.lock()
        let fault = Self.configuredFault
        let dropLimit: Int
        switch fault {
        case .connectionDrop:
            dropLimit = 1
        case .repeatedConnectionDrop(_, let count):
            dropLimit = count
        default:
            dropLimit = 0
        }
        let shouldInject = Self.injectedDropCount < dropLimit
        if shouldInject {
            Self.injectedDropCount += 1
        }
        let attempt = Self.injectedDropCount
        Self.lock.unlock()
        guard shouldInject else { return }
        let scenario = fault?.label ?? "connection-drop"
        AppDiagnostics.record(.downloads, "downloads.fault_injected", fields: [
            "scenario": .label(scenario),
            "attempt": .int(attempt),
            "after_bytes": .int(delivered),
        ])
        dataTask.cancel()
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost, userInfo: nil)
        client?.urlProtocol(self, didFailWithError: error)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if finishedInjectedBody { return }
        if let error {
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled { return }
            client?.urlProtocol(self, didFailWithError: error)
        } else {
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private static func rangeStart(_ header: String?) -> Int? {
        guard let header, header.hasPrefix("bytes=") else { return nil }
        return Int(header.dropFirst("bytes=".count).split(separator: "-", maxSplits: 1)[0])
    }

    private static func rangeEnd(_ header: String?) -> Int? {
        guard let header, header.hasPrefix("bytes=") else { return nil }
        let pieces = header.dropFirst("bytes=".count).split(separator: "-", maxSplits: 1,
                                                               omittingEmptySubsequences: false)
        guard pieces.count == 2, !pieces[1].isEmpty else { return nil }
        return Int(pieces[1])
    }

    static func consumeInjectedWriteFailure() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard case .writeFailure? = configuredFault, !didInjectWriteFailure else { return false }
        didInjectWriteFailure = true
        return true
    }

    static func delayHeldDrainIfConfigured() -> (scenario: String, step: Int)? {
        lock.lock()
        let scenario: String
        switch configuredFault {
        case .drainPause?: scenario = "drain-pause"
        case .drainDelete?: scenario = "drain-delete"
        default:
            lock.unlock()
            return nil
        }
        drainDelayCount += 1
        let step = drainDelayCount
        lock.unlock()
        Thread.sleep(forTimeInterval: 0.5)
        return (scenario, step)
    }
}
#endif
