import Foundation
import Observation
import Testing

/// Lock-backed test state that can safely be captured by `@Sendable` closures.
final class TestLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value
    private let didChange: @Sendable () -> Void

    init(_ value: Value, didChange: @escaping @Sendable () -> Void = {}) {
        storage = value
        self.didChange = didChange
    }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    @discardableResult
    func withValue<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock(); didChange() }
        return try body(&storage)
    }
}

/// How long a test waits for something that normally happens at once. It is long because a busy Mac can
/// start a thousand tests together, and short enough to end before a suite's or a run's own time limit.
let testWaitLimit = Duration.seconds(30)

/// Lets a test wait for a state change in the object that owns this. A change that never comes fails the
/// test at the limit instead of hanging the whole run. A cancelled wait just ends.
final class TestWaiters: @unchecked Sendable {
    private let lock = NSLock()
    private var changes = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// The owner calls this after every change.
    func notify() {
        let ready = lock.withLock {
            changes += 1
            defer { waiting = [] }
            return waiting
        }
        for continuation in ready { continuation.resume() }
    }

    func wait(for what: String, limit: Duration = testWaitLimit, sourceLocation: SourceLocation,
              isolation: isolated (any Actor)? = #isolation, until isReady: () -> Bool) async {
        if isReady() { return }
        let deadline = ContinuousClock.now.advanced(by: limit)
        let timer = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            self.notify()
        }
        defer { timer.cancel() }
        while true {
            let seen = lock.withLock { changes }
            if isReady() || Task.isCancelled { return }
            if ContinuousClock.now >= deadline {
                Issue.record("Waited \(limit) in vain for \(what)", sourceLocation: sourceLocation)
                return
            }
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let hasChanged = lock.withLock {
                        // A change or a cancellation since the check above must not be missed.
                        if changes != seen || Task.isCancelled { return true }
                        waiting.append(continuation)
                        return false
                    }
                    if hasChanged { continuation.resume() }
                }
            } onCancel: {
                self.notify()
            }
        }
    }
}

/// Yields until `condition` holds. For state that announces no change. Fails the test at the limit.
func yieldUntil(_ what: String, limit: Duration = testWaitLimit, isolation: isolated (any Actor)? = #isolation,
                sourceLocation: SourceLocation = #_sourceLocation, _ condition: () async -> Bool) async {
    let deadline = ContinuousClock.now.advanced(by: limit)
    while await !condition() {
        if Task.isCancelled { return }
        if ContinuousClock.now >= deadline {
            Issue.record("Waited \(limit) in vain until \(what)", sourceLocation: sourceLocation)
            return
        }
        await Task.yield()
    }
}

/// Ends `stream` at the limit, so a loop over it can't wait for ever, and fails the test. Cancel it once the
/// stream has delivered.
func endAtLimit<Element: Sendable>(_ stream: AsyncStream<Element>.Continuation, waitingFor what: String,
                                   limit: Duration = testWaitLimit,
                                   sourceLocation: SourceLocation = #_sourceLocation) -> Task<Void, Never> {
    Task {
        do { try await Task.sleep(for: limit) } catch { return }
        Issue.record("Waited \(limit) in vain for \(what)", sourceLocation: sourceLocation)
        stream.finish()
    }
}

/// Starts work that reports to a completion handler, and returns what it reported. Fails the test and throws
/// at the limit when the handler is never called.
@discardableResult
func completion<Value: Sendable>(of what: String, limit: Duration = testWaitLimit,
                                 isolation: isolated (any Actor)? = #isolation,
                                 sourceLocation: SourceLocation = #_sourceLocation,
                                 _ start: (@escaping @Sendable (Value) -> Void) -> Void) async throws -> Value {
    let result = TestLockedBox<Value?>(nil), waiters = TestWaiters()
    start { value in
        result.withValue { $0 = value }
        waiters.notify()
    }
    await waiters.wait(for: what, limit: limit, sourceLocation: sourceLocation) { result.value != nil }
    return try #require(result.value, sourceLocation: sourceLocation)
}

/// Deterministic continuation gate for coordinating races without wall-clock sleeps.
actor TestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private let tests = TestWaiters()

    /// Holds the code under test for as long as the test wants, even when that code is cancelled.
    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// For the test itself, when the code under test opens the gate. Fails the test if it never does.
    func waitUntilOpen(limit: Duration = testWaitLimit, sourceLocation: SourceLocation = #_sourceLocation) async {
        await tests.wait(for: "the gate to open", limit: limit, sourceLocation: sourceLocation) { isOpen }
    }

    func open() {
        isOpen = true
        tests.notify()
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

/// Minimal async counter for observing how many times a closure ran.
actor TestCounter {
    private(set) var value = 0
    func increment() { value += 1 }
}

/// Observe actual transitions on the caller's actor; timeout only bounds a broken test.
@MainActor
func waitForObservedState(_ condition: @escaping @MainActor () -> Bool) async throws {
    let events = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let timeout = Task {
        do { try await Task.sleep(for: .seconds(30)) } catch { return }
        events.continuation.finish()
    }
    defer {
        timeout.cancel()
        events.continuation.finish()
    }
    var iterator = events.stream.makeAsyncIterator()
    while !Task.isCancelled {
        let ready = withObservationTracking { condition() } onChange: {
            events.continuation.yield(())
        }
        if ready { return }
        guard await iterator.next() != nil else { break }
    }
    try #require(condition(), "Observed controller state did not transition before outer test guard")
}

/// Per-test event source. Subscribe before checking state so a completion cannot be lost
/// between the check and suspension. The outer guard bounds a missing acknowledgement;
/// it is not a throughput assertion or a poll interval.
final class TestEvents: @unchecked Sendable {
    private let streams = TestLockedBox<[UUID: AsyncStream<Void>.Continuation]>([:])

    func signal() {
        for stream in streams.value.values { stream.yield(()) }
    }

    @MainActor
    func wait(until condition: () -> Bool) async -> Bool {
        let id = UUID()
        let events = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        streams.withValue { $0[id] = events.continuation }
        let guardTask = Task {
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            events.continuation.finish()
        }
        defer {
            guardTask.cancel()
            streams.withValue { $0.removeValue(forKey: id) }
            events.continuation.finish()
        }
        func ready() -> Bool {
            withObservationTracking { condition() } onChange: { events.continuation.yield(()) }
        }
        if ready() { return true }
        for await _ in events.stream {
            if ready() { return true }
        }
        return condition()
    }
}

/// Tests own their preference domain across awaits, including persistence assertions.
final class TestUserDefaults: @unchecked Sendable {
    let defaults: UserDefaults
    private let suite = "test-preferences-\(UUID().uuidString)"
    init() { defaults = UserDefaults(suiteName: suite)! }
    deinit { defaults.removePersistentDomain(forName: suite) }
}

/// RAII temporary directory for non-Download tests (including tvOS) that removes itself on `deinit`.
final class TestTemporaryDirectory: Sendable {
    let url: URL

    init(prefix: String = "labstream-test") throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

/// Monotonic manual nanosecond clock suitable for dependency closures.
final class ManualTestClock: @unchecked Sendable {
    private let state: TestLockedBox<UInt64>

    init(nowNanoseconds: UInt64 = 0) {
        state = TestLockedBox(nowNanoseconds)
    }

    var nowNanoseconds: UInt64 { state.value }

    func advance(byNanoseconds delta: UInt64) {
        state.withValue { value in
            let (next, overflow) = value.addingReportingOverflow(delta)
            precondition(!overflow, "manual test clock overflow")
            value = next
        }
    }

    func advance(toNanoseconds deadline: UInt64) {
        state.withValue { $0 = max($0, deadline) }
    }
}

/// Routing strategy for a `TestURLProtocolStub`.
enum TestURLProtocolRoute: Sendable {
    /// Route by a unique per-stub HTTP header injected on `stub.configuration` (parallel-safe).
    case header
    /// Route requests sent to a specific URL host (parallel-safe when the host is unique per test).
    case host(String)
    /// Fallback route for `URLSession`s that inject `[TestURLProtocol.self]` without custom headers.
    case fallback
}

/// A request held open at the `URLProtocol` boundary until the test responds, completes, fails,
/// or cancels it. Client callbacks are marshaled back onto the loading thread's run loop and
/// guarded against double-completion.
final class TestHeldURLRequest: @unchecked Sendable {
    let id = UUID()
    let request: URLRequest
    var url: URL? { request.url }
    var range: String? { request.value(forHTTPHeaderField: "Range") }

    private struct LoadingContext: @unchecked Sendable {
        let runLoop: CFRunLoop
        let thread: Thread
    }

    private weak var owner: URLProtocol?
    private let loading: LoadingContext
    private let finished = TestLockedBox(false)
    var isFinished: Bool { finished.value }

    init(owner: URLProtocol, request: URLRequest) {
        self.owner = owner
        self.request = request
        self.loading = LoadingContext(runLoop: CFRunLoopGetCurrent(), thread: Thread.current)
    }

    private func onLoadingThread(_ work: @escaping @Sendable () -> Void) {
        if Thread.current == loading.thread {
            work()
        } else {
            CFRunLoopPerformBlock(loading.runLoop, CFRunLoopMode.commonModes.rawValue, work)
            CFRunLoopWakeUp(loading.runLoop)
        }
    }

    /// Deliver response headers and a body chunk without finishing the transfer.
    func respond(status: Int, body: Data, headers: [String: String] = [:]) {
        onLoadingThread { [weak self] in
            guard let self, !self.finished.value,
                  let owner = self.owner, let url = self.request.url, let client = owner.client,
                  let response = HTTPURLResponse(
                    url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
            else { return }
            client.urlProtocol(owner, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(owner, didLoad: body)
        }
    }

    /// Finish a transfer after one or more partial `respond(...)` deliveries.
    func complete() {
        onLoadingThread { [weak self] in
            guard let self, self.markFinished(), let owner = self.owner else { return }
            owner.client?.urlProtocolDidFinishLoading(owner)
        }
    }

    /// Deliver a complete HTTP response and finish loading.
    func finish(status: Int, body: Data = Data(), headers: [String: String] = [:]) {
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
        else { return }
        finish(response: response, data: body)
    }

    func finish(response: HTTPURLResponse, data: Data) {
        onLoadingThread { [weak self] in
            guard let self, self.markFinished(),
                  let owner = self.owner, let client = owner.client
            else { return }
            client.urlProtocol(owner, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(owner, didLoad: data)
            client.urlProtocolDidFinishLoading(owner)
        }
    }

    func fail(_ error: Error) {
        onLoadingThread { [weak self] in
            guard let self, self.markFinished(), let owner = self.owner else { return }
            owner.client?.urlProtocol(owner, didFailWithError: error)
        }
    }

    fileprivate func markFinished() -> Bool {
        finished.withValue { done in
            guard !done else { return false }
            done = true
            return true
        }
    }
}

/// Collects held `URLProtocol` requests and deterministically awaits arrival counts or
/// `stopLoading()` cancellations via continuations (no sleep-polling).
final class TestHeldURLRequests: @unchecked Sendable {
    private struct State {
        var started: [TestHeldURLRequest] = []
        var stopped: Set<UUID> = []
        var waiters: [UUID: CheckedContinuation<State?, Never>] = [:]
    }

    private let state = TestLockedBox(State())
    private let onStart: (@Sendable (TestHeldURLRequest) -> Void)?
    private let onStop: (@Sendable (TestHeldURLRequest) -> Void)?

    init(
        onStart: (@Sendable (TestHeldURLRequest) -> Void)? = nil,
        onStop: (@Sendable (TestHeldURLRequest) -> Void)? = nil
    ) {
        self.onStart = onStart
        self.onStop = onStop
    }

    var count: Int { state.value.started.count }
    var all: [TestHeldURLRequest] { state.value.started }

    fileprivate func record(_ request: TestHeldURLRequest) {
        let waiters = state.withValue { s -> [CheckedContinuation<State?, Never>] in
            s.started.append(request)
            let pending = Array(s.waiters.values)
            s.waiters.removeAll()
            return pending
        }
        for waiter in waiters { waiter.resume(returning: nil) }
        onStart?(request)
    }

    fileprivate func recordStop(_ request: TestHeldURLRequest) {
        let waiters = state.withValue { s -> [CheckedContinuation<State?, Never>] in
            s.stopped.insert(request.id)
            let pending = Array(s.waiters.values)
            s.waiters.removeAll()
            return pending
        }
        for waiter in waiters { waiter.resume(returning: nil) }
        onStop?(request)
    }

    func waitForCount(_ count: Int, timeout: TimeInterval = 10) async -> [TestHeldURLRequest] {
        await waitUntilState(timeout: timeout) { $0.started.count >= count }.started
    }

    func waitForFirst(timeout: TimeInterval = 10) async -> TestHeldURLRequest? {
        await waitForCount(1, timeout: timeout).first
    }

    func waitUntilStopped(_ request: TestHeldURLRequest, timeout: TimeInterval = 10) async -> Bool {
        await waitUntilState(timeout: timeout) { $0.stopped.contains(request.id) }
            .stopped.contains(request.id)
    }

    private func waitUntilState(
        timeout: TimeInterval,
        _ predicate: @escaping @Sendable (State) -> Bool
    ) async -> State {
        let deadline = DispatchTime.now() + timeout
        while true {
            let id = UUID()
            let satisfied: State? = await withCheckedContinuation { continuation in
                let current: State? = state.withValue { s in
                    if predicate(s) { return s }
                    s.waiters[id] = continuation
                    return nil
                }
                if let current {
                    continuation.resume(returning: current)
                    return
                }
                if DispatchTime.now().uptimeNanoseconds >= deadline.uptimeNanoseconds {
                    let waiter = state.withValue { $0.waiters.removeValue(forKey: id) }
                    waiter?.resume(returning: nil)
                    return
                }
                DispatchQueue.global().asyncAfter(deadline: deadline) { [weak self] in
                    let waiter = self?.state.withValue { $0.waiters.removeValue(forKey: id) }
                    waiter?.resume(returning: nil)
                }
            }
            if let satisfied { return satisfied }
            if DispatchTime.now().uptimeNanoseconds >= deadline.uptimeNanoseconds {
                return state.value
            }
        }
    }
}

/// Per-test owner for a `URLProtocol` route. Retain this owner (or call `invalidate()` in `defer`)
/// for the life of the URL session; teardown removes only this route, so parallel tests cannot
/// replace one global handler.
final class TestURLProtocolStub: @unchecked Sendable {
    static func uniqueHost(_ label: String = "test") -> String {
        "\(label)-\(UUID().uuidString.lowercased()).test.invalid"
    }

    let configuration: URLSessionConfiguration
    private let route: TestURLProtocolRoute
    private let identifier: String
    private let invalidated = TestLockedBox(false)

    init(
        route: TestURLProtocolRoute = .header,
        dispatchAsync: Bool = false,
        handler: @escaping TestURLProtocol.Handler
    ) {
        self.route = route
        self.identifier = UUID().uuidString
        TestURLProtocol.register(
            route: route,
            identifier: identifier,
            entry: .sync(dispatchAsync: dispatchAsync, handler: handler)
        )
        configuration = .ephemeral
        configuration.protocolClasses = [TestURLProtocol.self]
        if case .header = route {
            configuration.httpAdditionalHeaders = [TestURLProtocol.routeHeader: identifier]
        }
    }

    init(
        route: TestURLProtocolRoute = .header,
        onStart: @escaping @Sendable (TestHeldURLRequest) -> Void,
        onStop: (@Sendable (TestHeldURLRequest) -> Void)? = nil
    ) {
        self.route = route
        self.identifier = UUID().uuidString
        TestURLProtocol.register(
            route: route,
            identifier: identifier,
            entry: .held(onStart: onStart, onStop: onStop)
        )
        configuration = .ephemeral
        configuration.protocolClasses = [TestURLProtocol.self]
        if case .header = route {
            configuration.httpAdditionalHeaders = [TestURLProtocol.routeHeader: identifier]
        }
    }

    convenience init(
        route: TestURLProtocolRoute = .fallback,
        holding requests: TestHeldURLRequests
    ) {
        self.init(
            route: route,
            onStart: { requests.record($0) },
            onStop: { requests.recordStop($0) }
        )
    }

    func invalidate() {
        let shouldUnregister = invalidated.withValue { done in
            guard !done else { return false }
            done = true
            return true
        }
        guard shouldUnregister else { return }
        TestURLProtocol.unregister(route: route, identifier: identifier)
    }

    deinit {
        invalidate()
    }
}

/// Session-scoped `URLProtocol`; use `TestURLProtocolStub` rather than globally
/// registering this class or mutating process-wide protocol state.
class TestURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    fileprivate static let routeHeader = "X-Labstream-Test-Protocol-Route"

    fileprivate enum Entry: Sendable {
        case sync(dispatchAsync: Bool, handler: Handler)
        case held(onStart: @Sendable (TestHeldURLRequest) -> Void,
                  onStop: (@Sendable (TestHeldURLRequest) -> Void)?)
    }

    private struct RouteTable {
        var byHeader: [String: Entry] = [:]
        var byHost: [String: (id: String, entry: Entry)] = [:]
        var fallback: (id: String, entry: Entry)?
    }

    private static let routes = TestLockedBox(RouteTable())
    private var activeHeld: TestHeldURLRequest?
    private var activeStopHandler: (@Sendable (TestHeldURLRequest) -> Void)?

    fileprivate static func register(route: TestURLProtocolRoute, identifier: String, entry: Entry) {
        routes.withValue { table in
            switch route {
            case .header:
                table.byHeader[identifier] = entry
            case .host(let host):
                table.byHost[host] = (identifier, entry)
            case .fallback:
                table.fallback = (identifier, entry)
            }
        }
    }

    fileprivate static func unregister(route: TestURLProtocolRoute, identifier: String) {
        routes.withValue { table in
            switch route {
            case .header:
                table.byHeader.removeValue(forKey: identifier)
            case .host(let host):
                if table.byHost[host]?.id == identifier {
                    table.byHost.removeValue(forKey: host)
                }
            case .fallback:
                if table.fallback?.id == identifier {
                    table.fallback = nil
                }
            }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        if request.value(forHTTPHeaderField: routeHeader) != nil { return true }
        let table = routes.value
        if let host = request.url?.host, table.byHost[host] != nil { return true }
        return table.fallback != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        var routedRequest = request
        let entry: Entry?
        if let identifier = request.value(forHTTPHeaderField: Self.routeHeader) {
            routedRequest.setValue(nil, forHTTPHeaderField: Self.routeHeader)
            entry = Self.routes.value.byHeader[identifier]
        } else {
            let table = Self.routes.value
            if let host = request.url?.host, let match = table.byHost[host] {
                entry = match.entry
            } else {
                entry = table.fallback?.entry
            }
        }

        guard let entry else {
            client?.urlProtocol(self, didFailWithError: TestURLProtocolError.missingHandler)
            return
        }

        switch entry {
        case .sync(let dispatchAsync, let handler):
            let request = routedRequest
            let deliver: @Sendable () -> Void = { [self] in
                do {
                    let (response, data) = try handler(request)
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: data)
                    client?.urlProtocolDidFinishLoading(self)
                } catch {
                    client?.urlProtocol(self, didFailWithError: error)
                }
            }
            if dispatchAsync {
                DispatchQueue.global().async(execute: deliver)
            } else {
                deliver()
            }
        case .held(let onStart, let onStop):
            let held = TestHeldURLRequest(owner: self, request: routedRequest)
            activeHeld = held
            activeStopHandler = onStop
            onStart(held)
        }
    }

    override func stopLoading() {
        guard let held = activeHeld else { return }
        let stopHandler = activeStopHandler
        activeHeld = nil
        activeStopHandler = nil
        if held.markFinished() {
            stopHandler?(held)
        }
    }

    private enum TestURLProtocolError: Error {
        case missingHandler
    }
}

/// Generic controllable async call double for deterministic concurrency tests.
/// Tracks start order, active/peak concurrency, and cancellation, and lets tests
/// deterministically await starts/cancellations and resolve individual calls by key or attempt index.
actor ControlledAsyncCall<Key: Hashable & Sendable, Output: Sendable> {
    struct DefaultError: Error, Sendable {}

    enum CancellationBehavior: Sendable {
        /// Record task cancellation without resuming the held continuation.
        case recordOnly
        /// Record task cancellation and resume the held continuation with `CancellationError`.
        case throwCancellation
    }

    private struct Entry {
        let index: Int
        let key: Key
        var continuation: CheckedContinuation<Output, Error>?
    }

    private let cancellationBehavior: CancellationBehavior
    private var entries: [Entry] = []
    private var preCancelledIndices: Set<Int> = []
    private let waiters = TestWaiters()
    private var stateChangeSubscribers: [UUID: AsyncStream<Void>.Continuation] = [:]

    private(set) var startedKeys: [Key] = []
    private(set) var activeKeys: [Key] = []
    private(set) var cancelledKeys: [Key] = []
    private(set) var activeCount = 0
    private(set) var maximumActiveCount = 0

    var startedCount: Int { startedKeys.count }
    var cancelledCount: Int { cancelledKeys.count }

    init(cancellationBehavior: CancellationBehavior = .recordOnly) {
        self.cancellationBehavior = cancellationBehavior
    }

    func call(_ key: Key) async throws -> Output {
        let index = startedKeys.count
        startedKeys.append(key)
        activeKeys.append(key)
        activeCount += 1
        maximumActiveCount = max(maximumActiveCount, activeCount)
        entries.append(Entry(index: index, key: key, continuation: nil))
        waiters.notify()
        notifyStateChangeSubscribers()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if cancellationBehavior == .throwCancellation,
                   (preCancelledIndices.remove(index) != nil || Task.isCancelled) {
                    finishEntry(key: key)
                    continuation.resume(throwing: CancellationError())
                } else {
                    entries[index].continuation = continuation
                }
            }
        } onCancel: {
            Task { await self.handleCancel(index: index, key: key) }
        }
    }

    func call() async throws -> Output where Key == Int {
        try await call(startedKeys.count)
    }

    func count(of key: Key) -> Int {
        startedKeys.count { $0 == key }
    }

    func hasStarted(_ key: Key) -> Bool {
        startedKeys.contains(key)
    }

    /// These waits fail the test when the call doesn't come within `limit`.
    func waitUntilStarted(count: Int, limit: Duration = testWaitLimit,
                          sourceLocation: SourceLocation = #_sourceLocation) async {
        await waiters.wait(for: "\(count) calls to start", limit: limit, sourceLocation: sourceLocation) {
            startedKeys.count >= count
        }
    }

    func waitUntil(
        timeout: Duration = .seconds(10),
        _ predicate: @Sendable (_ started: [Key], _ active: [Key]) -> Bool
    ) async -> Bool {
        if predicate(startedKeys, activeKeys) { return true }
        let id = UUID()
        let stream = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        stateChangeSubscribers[id] = stream.continuation
        let guardTask = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            stream.continuation.finish()
        }
        defer {
            guardTask.cancel()
            stateChangeSubscribers.removeValue(forKey: id)
            stream.continuation.finish()
        }
        if predicate(startedKeys, activeKeys) { return true }
        for await _ in stream.stream {
            if predicate(startedKeys, activeKeys) { return true }
        }
        return predicate(startedKeys, activeKeys)
    }

    func waitUntilStarted(count: Int, timeout: Duration) async -> Bool {
        _ = await waitUntil(timeout: timeout) { started, _ in started.count >= count }
        return startedKeys.count == count
    }

    func waitUntilCount(of key: Key, equals target: Int, timeout: Duration = .seconds(10)) async -> Bool {
        _ = await waitUntil(timeout: timeout) { started, _ in started.count { $0 == key } >= target }
        return startedKeys.count { $0 == key } == target
    }

    func waitUntilStarted(_ key: Key, limit: Duration = testWaitLimit,
                          sourceLocation: SourceLocation = #_sourceLocation) async {
        await waiters.wait(for: "the call \(key) to start", limit: limit, sourceLocation: sourceLocation) {
            startedKeys.contains(key)
        }
    }

    func waitUntilCancelled(count: Int, limit: Duration = testWaitLimit,
                            sourceLocation: SourceLocation = #_sourceLocation) async {
        await waiters.wait(for: "\(count) calls to be cancelled", limit: limit, sourceLocation: sourceLocation) {
            cancelledKeys.count >= count
        }
    }

    func succeed(_ key: Key, with value: Output) {
        guard let index = entries.firstIndex(where: { $0.key == key && $0.continuation != nil }),
              let continuation = entries[index].continuation else { return }
        entries[index].continuation = nil
        finishEntry(key: key)
        continuation.resume(returning: value)
    }

    func succeed(at index: Int, with value: Output) {
        guard entries.indices.contains(index),
              let continuation = entries[index].continuation else { return }
        let key = entries[index].key
        entries[index].continuation = nil
        finishEntry(key: key)
        continuation.resume(returning: value)
    }

    func fail(_ key: Key, with error: Error = DefaultError()) {
        guard let index = entries.firstIndex(where: { $0.key == key && $0.continuation != nil }),
              let continuation = entries[index].continuation else { return }
        entries[index].continuation = nil
        finishEntry(key: key)
        continuation.resume(throwing: error)
    }

    func fail(at index: Int, with error: Error = DefaultError()) {
        guard entries.indices.contains(index),
              let continuation = entries[index].continuation else { return }
        let key = entries[index].key
        entries[index].continuation = nil
        finishEntry(key: key)
        continuation.resume(throwing: error)
    }

    private func finishEntry(key: Key) {
        activeCount = max(0, activeCount - 1)
        if let activeIndex = activeKeys.firstIndex(of: key) {
            activeKeys.remove(at: activeIndex)
        }
        notifyStateChangeSubscribers()
    }

    private func handleCancel(index: Int, key: Key) {
        cancelledKeys.append(key)
        if cancellationBehavior == .throwCancellation {
            if entries.indices.contains(index), let continuation = entries[index].continuation {
                entries[index].continuation = nil
                finishEntry(key: key)
                continuation.resume(throwing: CancellationError())
            } else {
                preCancelledIndices.insert(index)
            }
        }
        waiters.notify()
        notifyStateChangeSubscribers()
    }

    private func notifyStateChangeSubscribers() {
        for subscriber in stateChangeSubscribers.values {
            subscriber.yield(())
        }
    }
}

/// Polls `predicate` until it returns `true` or `timeout` elapses. Prefer deterministic
/// continuation gates (`TestGate`, `TestEvents`, `ControlledAsyncCall`) whenever the code under
/// test exposes a signal; use `eventually` only when observing asynchronous side effects without a seam.
func eventually(
    timeout: Duration = .seconds(5),
    interval: Duration = .milliseconds(10),
    isolation: isolated (any Actor)? = #isolation,
    _ predicate: () async throws -> Bool
) async rethrows -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while true {
        if try await predicate() { return true }
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: interval)
    }
}

func eventually(
    within seconds: Double,
    interval: Duration = .milliseconds(10),
    isolation: isolated (any Actor)? = #isolation,
    _ predicate: () async throws -> Bool
) async rethrows -> Bool {
    try await eventually(timeout: .milliseconds(Int(seconds * 1000)), interval: interval, predicate)
}

#if !os(tvOS)
import PMSKit
import Synchronization
@testable import Labstream

/// A production scheduling acknowledgement, without a timer racing a loaded executor.
final class P6Acknowledgement<Value: Sendable>: @unchecked Sendable {
    private struct State {
        var value: Value?
        var waiters: [CheckedContinuation<Value, Never>] = []
        var boundedWaiters: [UUID: CheckedContinuation<Value?, Never>] = [:]
    }
    private let state = Mutex(State())
    func signal(_ value: Value) {
        let waiters = state.withLock { state in
            guard state.value == nil else {
                return ([CheckedContinuation<Value, Never>](), [CheckedContinuation<Value?, Never>]())
            }
            state.value = value
            let waiters = (state.waiters, Array(state.boundedWaiters.values))
            state.waiters.removeAll()
            state.boundedWaiters.removeAll()
            return waiters
        }
        for waiter in waiters.0 { waiter.resume(returning: value) }
        for waiter in waiters.1 { waiter.resume(returning: value) }
    }
    /// A missing acknowledgement fails its caller without leaving a structured-task race
    /// waiting forever for an uncancellable continuation. Timeout and signal claim one waiter.
    func wait(seconds: TimeInterval) async -> Value? {
        let id = UUID()
        return await withCheckedContinuation { continuation in
            let value = state.withLock { state -> Value? in
                if let value = state.value { return value }
                state.boundedWaiters[id] = continuation
                return nil
            }
            if let value { continuation.resume(returning: value); return }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [self] in
                let waiter = state.withLock { $0.boundedWaiters.removeValue(forKey: id) }
                waiter?.resume(returning: nil)
            }
        }
    }

    /// Without a limit, for holding the code under test. A test that waits for that code uses
    /// `wait(seconds:)`, which can't hang the run.
    func wait() async -> Value {
        await withCheckedContinuation { continuation in
            let value = state.withLock { state -> Value? in
                if let value = state.value { return value }
                state.waiters.append(continuation)
                return nil
            }
            if let value { continuation.resume(returning: value) }
        }
    }
}

func p6TaskResult<Value: Sendable>(_ task: Task<Value, Never>, seconds: TimeInterval = 10) async -> Value? {
    let done = P6Acknowledgement<Value>()
    Task { done.signal(await task.value) }
    return await done.wait(seconds: seconds)
}

/// Test-only joining: expiry fails fast even if the underlying task is waiting on a seam.
/// The gate's own deferred release/watchdog still owns physical cleanup.
func p6AwaitTask(_ task: Task<Void, Never>?, seconds: TimeInterval = 10) async -> Bool {
    guard let task else { return true }
    let done = P6Acknowledgement<Bool>()
    Task { await task.value; done.signal(true) }
    return await done.wait(seconds: seconds) == true
}

/// Dedicated semaphore gates are released independently of MainActor, even after assertion failure.
final class P6Hold: @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let acknowledgement = P6Acknowledgement<Bool>()
    let release = DispatchSemaphore(value: 0)
    private let armed = Mutex(false)
    private let held = Mutex(false)
    private let limit: TimeInterval
    init(limit: TimeInterval = 10) { self.limit = limit }
    var isHeld: Bool { held.withLock { $0 } }
    func arm() { armed.withLock { $0 = true } }
    func hit() {
        guard armed.withLock({ value in let old = value; value = false; return old }) else { return }
        held.withLock { $0 = true }
        defer { held.withLock { $0 = false } }
        entered.signal()
        acknowledgement.signal(true)
        _ = release.wait(timeout: .now() + limit)
    }
}

/// Captures progress before the physical gate releases. An old synchronous implementation
/// cannot pass merely because the hold's independent cleanup watchdog eventually releases it.
final class P6HeldProgress: @unchecked Sendable {
    private let value = Mutex<Bool?>(nil)
    private let events = TestEvents()
    func acknowledge(_ hold: P6Hold) {
        value.withLock { $0 = hold.isHeld }
        events.signal()
    }
    func wait() async -> Bool {
        let arrived = await events.wait { self.value.withLock { $0 != nil } }
        return arrived && value.withLock { $0 == true }
    }
}

func p6Signal(_ signal: DispatchSemaphore, seconds: Double = 10) async -> Bool {
    await withCheckedContinuation { continuation in
        Thread.detachNewThread { continuation.resume(returning: signal.wait(timeout: .now() + seconds) == .success) }
    }
}

final class P6Fixture: @unchecked Sendable {
    let directory: URL
    init() throws {
        directory = DownloadTestFiles.temporaryDirectory.appendingPathComponent(
            "p6-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    func store(filesystem: DownloadStoreFilesystem = .live,
               index: DownloadStore.IndexPersistence = .live,
               promotion: DownloadPromotionFilesystem = .live,
               checkpoint: DownloadStaticCheckpointFilesystem = .live) -> DownloadStore {
        DownloadTestFiles.store(baseDirectory: directory, indexPersistence: index,
                                checkpointFilesystem: checkpoint, promotionFilesystem: promotion,
                                storeFilesystem: filesystem)
    }
    func record(_ suffix: String = "a", status: DownloadStatus = .downloading,
                mode: DownloadResumeMode = .staticByteRange, ratingKey: String = "plex:fixture", filename: String = "fixture.mp4") -> DownloadRecord {
        let id = DownloadAttemptID(rawValue: "attempt-\(suffix)")!
        var metadata = OfflineMetadata(ratingKey: ratingKey, title: "Fixture", type: "movie")
        metadata.resumeMode = mode
        return DownloadRecord(ratingKey: ratingKey, attemptID: id, title: "Fixture",
                              localURL: directory.appendingPathComponent(filename),
                              status: status, metadata: metadata)
    }
    @discardableResult
    func seed(_ store: DownloadStore, status: DownloadStatus = .downloading,
              mode: DownloadResumeMode = .staticByteRange,
              ratingKey: String = "plex:fixture") throws -> DownloadAttemptKey {
        let record = record(status: status, mode: mode, ratingKey: ratingKey)
        let key = DownloadAttemptKey(ratingKey: record.ratingKey, attemptID: record.attemptID!)
        try #require(store.createAttemptOwnedRecord(record, attemptID: key.attemptID) == .committed(key))
        return key
    }
    func working(_ store: DownloadStore, _ key: DownloadAttemptKey) throws -> URL {
        let url = try #require(store.attemptWorkingFileURL(for: key))
        try Data([1, 2, 3]).write(to: url)
        return url
    }
}

/// Both threads are ready before the held syscall begins. Completion before release is a
/// lock-exclusion assertion, not an I/O throughput measurement; every gate has a cleanup bound.
func p6ExpectReadableWhileHeld(_ store: DownloadStore, key: DownloadAttemptKey,
                               hold: P6Hold, phase: String = "P6.3") async throws {
    let done = DispatchSemaphore(value: 0)
    let ready = DispatchSemaphore(value: 0)
    let begin = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        ready.signal()
        begin.wait()
        _ = store.record(for: key)
        done.signal()
    }
    try #require(await p6Signal(ready))
    begin.signal()
    let readable = await p6Signal(done)
    #expect(readable)
    hold.release.signal()
    if !readable { try #require(await p6Signal(done)) }
}
#endif
