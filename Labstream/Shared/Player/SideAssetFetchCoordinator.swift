import CryptoKit
import Foundation
import PMSKit

/// The only tuning surface for burst-prone optional side-asset network traffic.
///
/// The default is intentionally conservative relative to the two-events-per-second
/// CrowdSec leak rate observed during the July 2026 incident. It is an application
/// safety default, not a Plex, Jellyfin, Emby, or CrowdSec protocol constant.
struct SideAssetRequestPolicy: Sendable, Equatable {
    let maximumRequestStartsPerSecond: Double
    let maximumConcurrentRequests: Int

    static let conservativeDefault = SideAssetRequestPolicy(
        maximumRequestStartsPerSecond: 1,
        maximumConcurrentRequests: 2
    )

    init(maximumRequestStartsPerSecond: Double, maximumConcurrentRequests: Int) {
        precondition(maximumRequestStartsPerSecond > 0)
        precondition(maximumConcurrentRequests > 0)
        self.maximumRequestStartsPerSecond = maximumRequestStartsPerSecond
        self.maximumConcurrentRequests = maximumConcurrentRequests
    }

    var minimumStartIntervalNanoseconds: UInt64 {
        UInt64((1_000_000_000 / maximumRequestStartsPerSecond).rounded(.up))
    }
}

/// Stable coordinator identifiers are deliberately opaque to string interpolation, reflection,
/// and `dump`. Owners and origins can reveal server or library identity, while request keys can be
/// derived from credential-bearing requests; none belongs in diagnostics.
struct SideAssetOrigin: Hashable, Sendable, CustomStringConvertible,
                        CustomDebugStringConvertible, CustomReflectable {
    let rawValue: String
    var description: String { "SideAssetOrigin(<opaque>)" }
    var debugDescription: String { description }
    var customMirror: Mirror {
        Mirror(self, children: ["origin": "<opaque>"], displayStyle: .struct)
    }
}

struct SideAssetOwner: Hashable, Sendable, CustomStringConvertible,
                       CustomDebugStringConvertible, CustomReflectable {
    let rawValue: String
    /// Background owners (speculative prefetch) only receive an origin's admission slots when no
    /// foreground owner at that origin has queued work, and a queued background job that a
    /// foreground waiter joins moves to that waiter's queue. This changes only *which* job takes
    /// the next paced slot; `SideAssetRequestPolicy` (rate and concurrency) applies unchanged.
    var isBackground = false
    var description: String { "SideAssetOwner(<opaque>)" }
    var debugDescription: String { description }
    var customMirror: Mirror {
        Mirror(self, children: ["owner": "<opaque>"], displayStyle: .struct)
    }
}

struct SideAssetRequestKey: Hashable, Sendable, CustomStringConvertible,
                            CustomDebugStringConvertible, CustomReflectable {
    let rawValue: String

    /// Exact authenticated request material is reduced to a one-way opaque identity before
    /// entering actor state. This preserves coalescing across equal requests without retaining a
    /// readable URL, authorization header, or request body in `jobs`.
    static func authenticatedRequest(_ request: URLRequest) -> Self {
        var material = "side-asset-request-v1\u{0}\(request.httpMethod ?? "GET")\u{0}\(request.url?.absoluteString ?? "")"
        for (name, value) in request.allHTTPHeaderFields?.sorted(by: {
            if $0.key != $1.key { return $0.key < $1.key }
            return $0.value < $1.value
        }) ?? [] {
            material += "\u{0}\(name):\(value)"
        }
        if let body = request.httpBody { material += "\u{0}\(body.base64EncodedString())" }
        let digest = SHA256.hash(data: Data(material.utf8))
        return Self(rawValue: Data(digest).base64EncodedString())
    }

    var description: String { "SideAssetRequestKey(<redacted>)" }
    var debugDescription: String { description }
    var customMirror: Mirror {
        Mirror(self, children: ["request": "<redacted>"], displayStyle: .struct)
    }
}

struct SideAssetCoordinatorClock: Sendable {
    let nowNanoseconds: @Sendable () -> UInt64
    let sleepUntilNanoseconds: @Sendable (UInt64) async throws -> Void

    static let continuous = SideAssetCoordinatorClock(
        nowNanoseconds: { DispatchTime.now().uptimeNanoseconds },
        sleepUntilNanoseconds: { deadline in
            let now = DispatchTime.now().uptimeNanoseconds
            guard deadline > now else { return }
            try await Task.sleep(nanoseconds: deadline - now)
        }
    )
}

/// Construction policy for authenticated optional side-asset transport.
///
/// Chapter and trick-play URLs can carry Plex tokens in their query while Jellyfin/Emby use
/// authorization headers. Keep that material out of URLSession's persistent cache, cookie, and
/// credential stores. Callers still own every other request semantic (method, headers, body,
/// timeout, and cellular policy); the gateway changes only the cache policy.
enum SideAssetTransportPolicy {
    static func nonpersistentConfiguration(protocolClasses: [AnyClass]? = nil)
        -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        return configuration
    }

    static let sharedSession = URLSession(configuration: nonpersistentConfiguration())

    static func nonpersistentRequest(_ request: URLRequest) -> URLRequest {
        var copy = request
        copy.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return copy
    }
}

/// Coordinates burst-prone optional side assets across downloads and online playback in the
/// process. Pacing and concurrency are isolated per server origin, while owners at an origin are
/// selected round-robin so one chapter-heavy operation cannot monopolize the queue.
actor SideAssetFetchCoordinator {
    static let shared = SideAssetFetchCoordinator()

    // Tickets are reserved synchronously at the MainActor call boundary, before any Task/hook.
    // Actor delivery accepts only the latest ticket and cancellation is terminal for this owner.
    nonisolated let downloadControlOrder = OptionalSideAssetControlOrder()
    private var downloadControlVersions: [SideAssetOwner: UInt64] = [:]
    private var cancelledDownloadOwners: Set<SideAssetOwner> = []

    func applyDownloadControl(_ command: OptionalSideAssetControl, owner: SideAssetOwner,
                              version: UInt64, registration: Bool = false) {
        guard version > downloadControlVersions[owner, default: 0] else { return }
        downloadControlVersions[owner] = version
        // A later, explicit hydration pass (for example completed-row repair) may register new
        // work. Old fetch-entry deliveries and ordinary Resume commands cannot reopen it.
        if registration { cancelledDownloadOwners.remove(owner) }
        guard !cancelledDownloadOwners.contains(owner) else { return }
        switch command {
        case .park(let parked): setParked(parked, for: owner)
        case .cancel:
            cancelledDownloadOwners.insert(owner)
            cancel(owner: owner)
        }
    }

    typealias FetchOperation = @Sendable () async throws -> Data
    typealias TransportAdmission = @Sendable () async throws -> Void

    private struct JobKey: Hashable, Sendable {
        let origin: SideAssetOrigin
        let request: SideAssetRequestKey
    }

    private struct Waiter {
        let id: UUID
        let owner: SideAssetOwner
        let admission: TransportAdmission?
        let continuation: CheckedContinuation<Data, any Error>
    }

    private enum Status { case queued, running }

    private struct Job {
        let key: JobKey
        let operation: FetchOperation
        var waiters: [UUID: Waiter]
        var status: Status
        var queueOwner: SideAssetOwner
        var task: Task<Void, Never>?
        var requeueIfCancelled = false
    }

    private struct AdmissionCandidate: Sendable {
        let waiterID: UUID
        let admission: TransportAdmission?
    }

    private struct OriginState {
        var activeCount = 0
        var lastStartNanoseconds: UInt64?
        var ownerQueues: [SideAssetOwner: [JobKey]] = [:]
        var ownerOrder: [SideAssetOwner] = []
        var nextOwnerIndex = 0
        var wakeScheduled = false
    }

    private enum Completion: Sendable {
        case success(Data)
        case failure(any Error)
    }

    private let policy: SideAssetRequestPolicy
    private let clock: SideAssetCoordinatorClock
    private var jobs: [JobKey: Job] = [:]
    /// Exact reverse ownership for waiter cancellation. Cancellation handlers may run on any
    /// executor, but all index mutation is serialized by this actor.
    private var waiterJobs: [UUID: JobKey] = [:]
    private var origins: [SideAssetOrigin: OriginState] = [:]
    private var parkedOwners: Set<SideAssetOwner> = []
#if DEBUG
    struct AdmissionForTesting: Sendable {
        let owner: SideAssetOwner
        let timeNanoseconds: UInt64
    }
    private var admissionsForTesting: [AdmissionForTesting] = []
#endif

    init(
        policy: SideAssetRequestPolicy = .conservativeDefault,
        clock: SideAssetCoordinatorClock = .continuous
    ) {
        self.policy = policy
        self.clock = clock
    }

    func fetch(
        origin: SideAssetOrigin,
        owner: SideAssetOwner,
        requestKey: SideAssetRequestKey,
        existingFile: URL? = nil,
        onTransportAdmission: TransportAdmission? = nil,
        operation: @escaping FetchOperation
    ) async throws -> Data {
        try Task.checkCancellation()
        guard !cancelledDownloadOwners.contains(owner) else { throw CancellationError() }
        if let existingFile,
           let data = try? Data(contentsOf: existingFile),
           !data.isEmpty {
            try Task.checkCancellation()
            return data
        }

        let waiterID = UUID()
        let result: Result<Data, any Error>
        do {
            result = .success(try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    enqueue(
                        waiterID: waiterID,
                        origin: origin,
                        owner: owner,
                        requestKey: requestKey,
                        admission: onTransportAdmission,
                        operation: operation,
                        isCancelled: Task.isCancelled,
                        continuation: continuation
                    )
                }
            } onCancel: {
                Task { await self.cancelWaiter(waiterID) }
            })
        } catch {
            result = .failure(error)
        }
        // Completion and the cancellation-handler hop to this actor can arrive in either order.
        // Check after either continuation outcome so cancellation remains externally deterministic
        // without attempting to resume a continuation for a second time.
        try Task.checkCancellation()
        switch result {
        case .success(let data):
            return data
        case .failure(let error):
            throw error
        }
    }

    /// Routes an authenticated optional HTTP asset through the same process-wide origin policy
    /// used by download hydration. Player chapter rails can otherwise create one URLSession task
    /// per chapter in a single render pass, which is indistinguishable from a crawler to common
    /// ingress protection. Request identity remains process-local because it can contain tokens.
    func fetch(request: URLRequest,
               owner: SideAssetOwner,
               existingFile: URL? = nil,
               session: URLSession = SideAssetTransportPolicy.sharedSession,
               onTransportAdmission: TransportAdmission? = nil) async throws -> Data {
        try await fetchRequest(
            request, owner: owner, existingFile: existingFile, session: session,
            onTransportAdmission: onTransportAdmission, injectedOperation: nil)
    }

    /// Injection overload keeps the operation as the required final closure so existing test and
    /// probe call sites cannot accidentally bind a data-producing closure as a discardable
    /// transport-admission callback and fall through to the real network.
    func fetch(request: URLRequest,
               owner: SideAssetOwner,
               existingFile: URL? = nil,
               session: URLSession = SideAssetTransportPolicy.sharedSession,
               onTransportAdmission: TransportAdmission? = nil,
               operation: @escaping FetchOperation) async throws -> Data {
        try await fetchRequest(
            request, owner: owner, existingFile: existingFile, session: session,
            onTransportAdmission: onTransportAdmission, injectedOperation: operation)
    }

    private func fetchRequest(
        _ request: URLRequest,
        owner: SideAssetOwner,
        existingFile: URL?,
        session: URLSession,
        onTransportAdmission: TransportAdmission?,
        injectedOperation: FetchOperation?
    ) async throws -> Data {
        let transportRequest = SideAssetTransportPolicy.nonpersistentRequest(request)
        guard let url = transportRequest.url,
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased() else { throw SideAssetFetchError.invalidOrigin }
        let effectivePort = url.port ?? (scheme == "https" ? 443 : 80)
        let origin = SideAssetOrigin(rawValue: "\(scheme)://\(host):\(effectivePort)")

        let requestKey = SideAssetRequestKey.authenticatedRequest(transportRequest)

        let transport: FetchOperation = injectedOperation ?? {
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.serverData(for: transportRequest)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch let error as URLError {
                throw SideAssetFetchError.transportFailure(code: error.code.rawValue)
            } catch {
                let nsError = error as NSError
                let code = nsError.domain == NSURLErrorDomain ? nsError.code : nil
                throw SideAssetFetchError.transportFailure(code: code)
            }
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                throw SideAssetFetchError.httpStatus((response as? HTTPURLResponse)?.statusCode ?? -1)
            }
            guard !data.isEmpty else { throw SideAssetFetchError.emptyResponse }
            return data
        }
        return try await fetch(origin: origin,
                               owner: owner,
                               requestKey: requestKey,
                               existingFile: existingFile,
                               onTransportAdmission: onTransportAdmission,
                               operation: transport)
    }

    /// Parked work retains its place. In-flight work is cooperatively cancelled and
    /// requeued when every interested owner is parked.
    func setParked(_ parked: Bool, for owner: SideAssetOwner) {
        if parked { parkedOwners.insert(owner) } else { parkedOwners.remove(owner) }

        for key in Array(jobs.keys) {
            guard var job = jobs[key] else { continue }
            if job.status == .queued {
                reassignQueueOwnerIfNeeded(&job)
                jobs[key] = job
            } else if allWaitersParked(job) {
                job.requeueIfCancelled = true
                job.task?.cancel()
                jobs[key] = job
            }
        }
        scheduleAllOrigins()
    }

    /// Permanently cancels one owner's interest. A shared request continues if another
    /// owner is still waiting for the identical asset.
    func cancel(owner: SideAssetOwner) {
        parkedOwners.remove(owner)
        for key in Array(jobs.keys) {
            guard var job = jobs[key] else { continue }
            let cancelled = job.waiters.values.filter { $0.owner == owner }
            for waiter in cancelled {
                job.waiters.removeValue(forKey: waiter.id)
                waiterJobs.removeValue(forKey: waiter.id)
                waiter.continuation.resume(throwing: CancellationError())
            }
            if job.waiters.isEmpty {
                if job.status == .running {
                    // Keep the cancelled shell until its task acknowledges cancellation. A new
                    // identical waiter can arrive in that window and must be requeued rather than
                    // inheriting the dying transport's CancellationError.
                    job.requeueIfCancelled = true
                    job.task?.cancel()
                    jobs[key] = job
                } else {
                    jobs.removeValue(forKey: key)
                }
            } else {
                reassignQueueOwnerIfNeeded(&job)
                jobs[key] = job
            }
        }
        compactAllOrigins()
        scheduleAllOrigins()
    }

#if DEBUG
    func isParkedForP7Testing(_ owner: SideAssetOwner) -> Bool { parkedOwners.contains(owner) }

    func activeCountForTesting(origin: SideAssetOrigin) -> Int {
        origins[origin]?.activeCount ?? 0
    }

    func waiterCountForTesting(origin: SideAssetOrigin,
                               requestKey: SideAssetRequestKey) -> Int {
        jobs[JobKey(origin: origin, request: requestKey)]?.waiters.count ?? 0
    }

    func waiterJobIndexCountForTesting() -> Int {
        waiterJobs.count
    }

    func recordedAdmissionsForTesting() -> [AdmissionForTesting] {
        admissionsForTesting
    }
#endif

    private func enqueue(
        waiterID: UUID,
        origin: SideAssetOrigin,
        owner: SideAssetOwner,
        requestKey: SideAssetRequestKey,
        admission: TransportAdmission?,
        operation: @escaping FetchOperation,
        isCancelled: Bool,
        continuation: CheckedContinuation<Data, any Error>
    ) {
        // The cancellation handler is installed before this closure executes. Its actor hop can
        // legitimately arrive before enqueue; checking the originating task here closes that
        // registration gap without retaining cancellation tombstones or risking a second resume.
        guard !isCancelled else {
            continuation.resume(throwing: CancellationError())
            return
        }

        let key = JobKey(origin: origin, request: requestKey)
        let waiter = Waiter(
            id: waiterID, owner: owner, admission: admission, continuation: continuation)
        waiterJobs[waiterID] = key
        if var job = jobs[key] {
            job.waiters[waiterID] = waiter
            reassignQueueOwnerIfNeeded(&job)
            jobs[key] = job
        } else {
            jobs[key] = Job(
                key: key,
                operation: operation,
                waiters: [waiterID: waiter],
                status: .queued,
                queueOwner: owner
            )
            append(key, to: owner, at: origin)
        }
        schedule(origin)
    }

    private func append(_ key: JobKey, to owner: SideAssetOwner, at origin: SideAssetOrigin) {
        var state = origins[origin] ?? OriginState()
        if state.ownerQueues[owner] == nil {
            state.ownerQueues[owner] = []
            state.ownerOrder.append(owner)
        }
        state.ownerQueues[owner, default: []].append(key)
        origins[origin] = state
    }

    private func schedule(_ origin: SideAssetOrigin) {
        guard var state = origins[origin],
              state.activeCount < policy.maximumConcurrentRequests else { return }

        let now = clock.nowNanoseconds()
        if let lastStart = state.lastStartNanoseconds {
            let deadline = lastStart &+ policy.minimumStartIntervalNanoseconds
            if now < deadline {
                if !state.wakeScheduled {
                    state.wakeScheduled = true
                    origins[origin] = state
                    let clock = self.clock
                    Task {
                        try? await clock.sleepUntilNanoseconds(deadline)
                        self.wake(origin)
                    }
                }
                return
            }
        }

        guard let key = dequeueNext(from: &state), var job = jobs[key] else {
            origins[origin] = state
            return
        }
        state.activeCount += 1
        state.lastStartNanoseconds = now
        origins[origin] = state
        job.status = .running
#if DEBUG
        admissionsForTesting.append(.init(owner: job.queueOwner, timeNanoseconds: now))
#endif
        let operation = job.operation
        job.task = Task {
            let completion: Completion
            do {
                guard await self.admitEligibleWaiter(for: key) else {
                    // Rejected admissions already resume their own waiters with the exact error.
                    // No eligible waiter is job cancellation, allowing a waiter that joins this
                    // dying job before completion to be requeued rather than failed spuriously.
                    throw CancellationError()
                }
                completion = .success(try await operation())
            }
            catch { completion = .failure(error) }
            self.complete(key, with: completion)
        }
        jobs[key] = job

        // A zero-duration test policy can fill the cap synchronously; production pacing
        // normally schedules the next admission through the clock wake-up above.
        schedule(origin)
    }

    /// Admission belongs to a waiter, not the coalesced request job. A stale-source or exhausted
    /// waiter is failed independently; another exact owner can then fund the one shared transport.
    /// Only the admission that succeeds is followed by `operation`, so handoff never double-starts.
    private func admitEligibleWaiter(for key: JobKey) async -> Bool {
        while let candidate = nextAdmissionCandidate(for: key) {
            do {
                try await candidate.admission?()
                // Admission funds this one request transport, not only the waiter whose
                // closure performed the check. That waiter can be cancelled while its async
                // admission is suspended; if a coalesced waiter still exists, starting the
                // shared transport avoids charging a second exact owner for the same request.
                return jobs[key]?.waiters.isEmpty == false
            } catch {
                rejectAdmission(candidate, for: key, error: error)
            }
        }
        return false
    }

    private func nextAdmissionCandidate(for key: JobKey) -> AdmissionCandidate? {
        guard let job = jobs[key], !job.waiters.isEmpty else { return nil }
        let waiter = job.waiters.values.first(where: { $0.owner == job.queueOwner })
            ?? job.waiters.values.first(where: { !parkedOwners.contains($0.owner) })
            ?? job.waiters.values.first
        return waiter.map { AdmissionCandidate(waiterID: $0.id, admission: $0.admission) }
    }

    private func rejectAdmission(_ candidate: AdmissionCandidate,
                                 for key: JobKey,
                                 error: any Error) {
        guard var job = jobs[key],
              let waiter = job.waiters.removeValue(forKey: candidate.waiterID) else { return }
        waiterJobs.removeValue(forKey: candidate.waiterID)
        waiter.continuation.resume(throwing: error)
        if let next = job.waiters.values.first(where: { !parkedOwners.contains($0.owner) })
            ?? job.waiters.values.first {
            job.queueOwner = next.owner
        }
        jobs[key] = job
    }

    private func wake(_ origin: SideAssetOrigin) {
        guard var state = origins[origin] else { return }
        state.wakeScheduled = false
        origins[origin] = state
        schedule(origin)
    }

    /// Foreground owners are served round-robin first; background owners are considered only
    /// when no foreground owner has an admissible queued job at this origin.
    private func dequeueNext(from state: inout OriginState) -> JobKey? {
        dequeueNext(from: &state, background: false) ?? dequeueNext(from: &state, background: true)
    }

    private func dequeueNext(from state: inout OriginState, background: Bool) -> JobKey? {
        guard !state.ownerOrder.isEmpty else { return nil }
        let attempts = state.ownerOrder.count
        for _ in 0..<attempts {
            if state.nextOwnerIndex >= state.ownerOrder.count { state.nextOwnerIndex = 0 }
            let owner = state.ownerOrder[state.nextOwnerIndex]
            state.nextOwnerIndex = (state.nextOwnerIndex + 1) % state.ownerOrder.count
            guard owner.isBackground == background, !parkedOwners.contains(owner) else { continue }
            while var queue = state.ownerQueues[owner], !queue.isEmpty {
                let key = queue.removeFirst()
                state.ownerQueues[owner] = queue
                if let job = jobs[key], job.status == .queued, job.queueOwner == owner {
                    return key
                }
            }
        }
        return nil
    }

    private func complete(_ key: JobKey, with completion: Completion) {
        guard var job = jobs[key], var state = origins[key.origin] else { return }
        state.activeCount = max(0, state.activeCount - 1)
        origins[key.origin] = state

        if job.requeueIfCancelled,
           case .failure(let error) = completion,
           error is CancellationError,
           !job.waiters.isEmpty {
            job.status = .queued
            job.task = nil
            job.requeueIfCancelled = false
            reassignQueueOwnerIfNeeded(&job)
            jobs[key] = job
            append(key, to: job.queueOwner, at: key.origin)
        } else {
            jobs.removeValue(forKey: key)
            for waiter in job.waiters.values {
                waiterJobs.removeValue(forKey: waiter.id)
                switch completion {
                case .success(let data): waiter.continuation.resume(returning: data)
                case .failure(let error): waiter.continuation.resume(throwing: error)
                }
            }
        }
        compact(key.origin)
        schedule(key.origin)
    }

    private func cancelWaiter(_ waiterID: UUID) {
        guard let key = waiterJobs.removeValue(forKey: waiterID),
              var job = jobs[key],
              let waiter = job.waiters.removeValue(forKey: waiterID) else { return }

        waiter.continuation.resume(throwing: CancellationError())
        if job.waiters.isEmpty {
            if job.status == .running {
                job.requeueIfCancelled = true
                job.task?.cancel()
                jobs[key] = job
            } else {
                jobs.removeValue(forKey: key)
            }
        } else {
            reassignQueueOwnerIfNeeded(&job)
            jobs[key] = job
        }
        compact(key.origin)
        schedule(key.origin)
    }

    private func allWaitersParked(_ job: Job) -> Bool {
        !job.waiters.isEmpty && job.waiters.values.allSatisfy { parkedOwners.contains($0.owner) }
    }

    private func reassignQueueOwnerIfNeeded(_ job: inout Job) {
        guard job.status == .queued else { return }
        // A foreground waiter that coalesces onto a queued background (prefetch) job promotes it
        // into its own queue, so on-demand UI never waits behind speculative work it shares.
        if job.queueOwner.isBackground,
           let foreground = job.waiters.values.first(where: {
               !$0.owner.isBackground && !parkedOwners.contains($0.owner)
           })?.owner {
            job.queueOwner = foreground
            append(job.key, to: foreground, at: job.key.origin)
            return
        }
        let ownerHasWaiter = job.waiters.values.contains { $0.owner == job.queueOwner }
        guard !ownerHasWaiter || parkedOwners.contains(job.queueOwner),
              let activeOwner = job.waiters.values.first(where: { !parkedOwners.contains($0.owner) })?.owner else { return }
        job.queueOwner = activeOwner
        append(job.key, to: activeOwner, at: job.key.origin)
    }

    private func scheduleAllOrigins() {
        for origin in Array(origins.keys) { schedule(origin) }
    }

    /// Queue-owner reassignment deliberately leaves the old array entry inert so mutation stays
    /// simple. Compact at completion/cancellation boundaries to prevent those stale entries (and
    /// owner order slots) accumulating across long download sessions.
    private func compact(_ origin: SideAssetOrigin) {
        guard var state = origins[origin] else { return }
        for owner in state.ownerOrder {
            let live = (state.ownerQueues[owner] ?? []).filter { key in
                guard let job = jobs[key] else { return false }
                return job.status == .queued && job.queueOwner == owner
            }
            if live.isEmpty {
                state.ownerQueues.removeValue(forKey: owner)
            } else {
                state.ownerQueues[owner] = live
            }
        }
        state.ownerOrder.removeAll { state.ownerQueues[$0] == nil }
        state.nextOwnerIndex = state.ownerOrder.isEmpty
            ? 0
            : state.nextOwnerIndex % state.ownerOrder.count
        let hasJobs = jobs.keys.contains { $0.origin == origin }
        if !hasJobs && state.activeCount == 0 {
            origins.removeValue(forKey: origin)
        } else {
            origins[origin] = state
        }
    }

    private func compactAllOrigins() {
        for origin in Array(origins.keys) { compact(origin) }
    }
}

enum SideAssetFetchError: Error, Equatable, Sendable {
    case invalidOrigin
    case httpStatus(Int)
    case emptyResponse
    case retryBudgetExhausted
    /// Token-free Foundation transport category. The original error is intentionally discarded
    /// because its userInfo can retain a credential-bearing request URL.
    case transportFailure(code: Int?)
}

enum OptionalSideAssetControl: Equatable, Sendable { case park(Bool), cancel }

/// Lightweight order authority stored by the coordinator, with no manager-global registry.
@MainActor
final class OptionalSideAssetControlOrder: Sendable {
    private var nextVersion: UInt64 = 0
    nonisolated init() {}
    func reserve() -> UInt64 { nextVersion += 1; return nextVersion }
}

#if !os(tvOS)
extension DownloadManager {
    nonisolated static func sideAssetOwner(for key: DownloadAttemptKey) -> SideAssetOwner {
        SideAssetOwner(rawValue: "\(key.ratingKey)\u{0}\(key.attemptID.rawValue)")
    }

    /// The poster's own owner (see `fetchOptionalSideAsset`): never parked by a pause.
    nonisolated static func posterSideAssetOwner(for key: DownloadAttemptKey) -> SideAssetOwner {
        SideAssetOwner(rawValue: "\(key.ratingKey)\u{0}\(key.attemptID.rawValue)\u{0}poster")
    }

    /// The one app-layer gateway for optional hydration payloads. Request identity is exact and
    /// process-local (method + URL + headers + body), so coalescing never crosses auth contexts.
    /// It is deliberately never logged or persisted because Plex URLs and MediaBrowser headers can
    /// carry credentials.
    func fetchOptionalSideAsset(_ request: URLRequest,
                                for key: DownloadAttemptKey,
                                source: OfflineSideAssetSourceIdentity,
                                kind: DownloadSideAssetKind,
                                resource: String? = nil) async throws -> Data {
        // The poster is what a paused or waiting row shows, so it is fetched under its own owner
        // that Pause and Pause All never park. Every other payload stays parked with the attempt.
        let owner: SideAssetOwner
        if kind == .poster {
            owner = Self.posterSideAssetOwner(for: key)
            // #482 (TLA+ S1): the poster's fetch entry registers too, never parked. A cancel that
            // kept the row and attempt (`releaseInFlight`'s default mode) closed this owner, and
            // only a registration reopens it; without one every later poster fetch would throw
            // before it is charged, for the rest of the launch.
            let version = sideAssetFetchCoordinator.downloadControlOrder.reserve()
            await deliverOptionalSideAssetControl(.park(false), owner: owner,
                                                  fetchEntry: true, version: version)
        } else {
            owner = Self.sideAssetOwner(for: key)
            let version = sideAssetFetchCoordinator.downloadControlOrder.reserve()
            let parked = store.record(for: key)?.lifecycle == .paused
                || (isQueuePaused && !admission.isExempt(key.ratingKey))
            await deliverOptionalSideAssetControl(.park(parked), owner: owner,
                                                  fetchEntry: true, version: version)
        }

        let policyRequest = Self.sideAssetRequest(applyingCellularPolicy: request)
        #if DEBUG
        let transport = optionalSideAssetSessionForTesting ?? SideAssetTransportPolicy.sharedSession
        #else
        let transport = SideAssetTransportPolicy.sharedSession
        #endif
        return try await sideAssetFetchCoordinator.fetch(
            request: policyRequest,
            owner: owner,
            session: transport,
            onTransportAdmission: { [weak self] in
                guard let self else { throw SideAssetFetchError.retryBudgetExhausted }
                let admitted = await MainActor.run {
                    self.store.sideAssetSourceIdentity(for: key) == source
                        && self.chargeOptionalSideAssetDispatch(
                            for: key, source: source, kind: kind, resource: resource)
                }
                guard admitted else {
                    throw SideAssetFetchError.retryBudgetExhausted
                }
            })
    }

    /// Hooks can delay delivery, but cannot reorder authority. A newer owner command wins even
    /// while an older hook is suspended; network fetch lifetime is never part of this sequence.
    func deliverOptionalSideAssetControl(_ command: OptionalSideAssetControl, owner: SideAssetOwner,
                                         fetchEntry: Bool, version: UInt64) async {
        await optionalSideAssetControlWillDeliver?(command, owner, fetchEntry)
        await sideAssetFetchCoordinator.applyDownloadControl(
            command, owner: owner, version: version, registration: fetchEntry)
        optionalSideAssetControlDidDeliver?(command, owner, fetchEntry)
    }

    func setOptionalSideAssetHydrationParked(_ parked: Bool, for key: DownloadAttemptKey) {
        let owner = Self.sideAssetOwner(for: key)
        let version = sideAssetFetchCoordinator.downloadControlOrder.reserve()
        Task { await self.deliverOptionalSideAssetControl(.park(parked), owner: owner,
                                                         fetchEntry: false, version: version) }
    }

    func cancelOptionalSideAssetHydration(for key: DownloadAttemptKey) {
        // The poster has its own owner so a pause cannot park it; a cancel still ends both.
        for owner in [Self.sideAssetOwner(for: key), Self.posterSideAssetOwner(for: key)] {
            let version = sideAssetFetchCoordinator.downloadControlOrder.reserve()
            Task { await self.deliverOptionalSideAssetControl(.cancel, owner: owner,
                                                             fetchEntry: false, version: version) }
        }
    }

}
#endif
