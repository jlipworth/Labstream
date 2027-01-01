import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import PMSKit

enum TestFixtures {
    static let plexServer = URL(string: "https://192.0.2.10:32400")!
    static let plexIdentity = ClientIdentity(clientIdentifier: "CID",
                                             product: "Labstream",
                                             version: "0.1.0",
                                             deviceName: "AVP")

    static let jellyfinServer = URL(string: "https://jellyfin.example.test/base")!
    static let jellyfinImageServer = URL(string: "https://jf.example.test/jellyfin")!
    static let jellyfinIdentity = JellyfinClientIdentity(client: "Labstream",
                                                         device: "Apple Vision Pro",
                                                         deviceId: "device-123",
                                                         version: "0.1.0")

    static let embyServer = URL(string: "https://emby.example.test/emby")!
    static let embyIdentity = EmbyClientIdentity(client: "Labstream",
                                                 device: "Apple Vision Pro",
                                                 deviceId: "device-123",
                                                 version: "0.1.0")
}

func queryMap(_ request: URLRequest) throws -> [String: String] {
    let url = try #require(request.url)
    return try queryMap(url)
}

func queryMap(_ url: URL) throws -> [String: String] {
    let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
    return Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
}

func queryValue(_ items: [URLQueryItem], _ name: String) -> String? {
    items.first { $0.name == name }?.value
}

func queryValue(_ request: PlexRequest, _ name: String) -> String? {
    queryValue(request.queryItems, name)
}

func queryValue(_ request: URLRequest, _ name: String) throws -> String? {
    try queryMap(request)[name]
}

func assertAuthHeaderContainsTokenNotInURL(_ request: URLRequest,
                                           token: String,
                                           sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
    let url = try #require(request.url, sourceLocation: sourceLocation)
    let auth = try #require(request.value(forHTTPHeaderField: "Authorization"), sourceLocation: sourceLocation)
    #expect(auth.contains(token), sourceLocation: sourceLocation)
    #expect(!url.absoluteString.contains(token), sourceLocation: sourceLocation)
    return auth
}

/// Lock-backed test state safe to capture across `@Sendable` closures (Linux-portable).
final class TestLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        storage = value
    }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    @discardableResult
    func withValue<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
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

/// Deterministic continuation gate for coordinating async races without sleeps.
actor TestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

/// Generic controllable async call double for deterministic concurrency tests (Linux-portable).
actor ControlledAsyncCall<Key: Hashable & Sendable, Output: Sendable> {
    struct DefaultError: Error, Sendable {}

    enum CancellationBehavior: Sendable {
        case recordOnly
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

    /// These waits fail the test when the call doesn't come within `limit`.
    func waitUntilStarted(count: Int, limit: Duration = testWaitLimit,
                          sourceLocation: SourceLocation = #_sourceLocation) async {
        await waiters.wait(for: "\(count) calls to start", limit: limit, sourceLocation: sourceLocation) {
            startedKeys.count >= count
        }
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
    }

}

/// Polls `predicate` until it returns `true` or `timeout` elapses. Prefer deterministic
/// continuation gates (`TestGate`, `ControlledAsyncCall`) whenever the code exposes a seam.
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

// MARK: - Shared Domain & JSON Fixture Builders (Linux-portable)

enum TestDownloadFixtures {
    static let defaultURL = URL(fileURLWithPath: "/tmp/fixture.mp4")

    static func metadata(
        ratingKey: String = "item-1",
        title: String = "Fixture",
        type: String = "movie",
        year: Int? = nil,
        duration: Int? = nil,
        sourcePartSize: Int? = nil,
        sourcePartID: Int? = nil,
        mediaIndex: Int? = nil,
        partIndex: Int? = nil,
        optimizeTargetName: String? = nil,
        optimizeQueueTitle: String? = nil,
        backendKind: DownloadBackendKind? = nil,
        backendBaseURLString: String? = nil,
        backendServerID: String? = nil,
        backendUserID: String? = nil,
        mediaSourceID: String? = nil,
        playSessionID: String? = nil,
        downloadLane: DownloadLane? = nil,
        resumeMode: DownloadResumeMode? = nil,
        serverPreparedVersion: Bool? = nil,
        embyConvertJobID: Int? = nil
    ) -> OfflineMetadata {
        OfflineMetadata(
            ratingKey: ratingKey,
            title: title,
            type: type,
            year: year,
            duration: duration,
            mediaIndex: mediaIndex,
            partIndex: partIndex,
            sourcePartID: sourcePartID,
            sourcePartSize: sourcePartSize,
            optimizeTargetName: optimizeTargetName,
            optimizeQueueTitle: optimizeQueueTitle,
            backendKind: backendKind,
            backendBaseURLString: backendBaseURLString,
            backendServerID: backendServerID,
            backendUserID: backendUserID,
            mediaSourceID: mediaSourceID,
            playSessionID: playSessionID,
            downloadLane: downloadLane,
            resumeMode: resumeMode,
            embyConvertJobID: embyConvertJobID,
            serverPreparedVersion: serverPreparedVersion
        )
    }

    static func record(
        ratingKey: String = "item-1",
        attemptID: DownloadAttemptID? = nil,
        title: String = "Fixture",
        localURL: URL = defaultURL,
        bytes: Int = 0,
        progress: Double = 0,
        status: DownloadStatus = .downloading,
        metadata: OfflineMetadata? = nil,
        lifecycle: DownloadLifecycle? = nil,
        admissionIntent: DownloadAdmissionIntent? = nil,
        sideAssetBytes: Int = 0
    ) -> DownloadRecord {
        DownloadRecord(
            ratingKey: ratingKey,
            attemptID: attemptID,
            title: title,
            localURL: localURL,
            bytes: bytes,
            progress: progress,
            status: status,
            metadata: metadata,
            lifecycle: lifecycle,
            admissionIntent: admissionIntent,
            sideAssetBytes: sideAssetBytes
        )
    }
}

enum TestMediaFixtures {
    static func part(
        id: Int = 1,
        key: String? = nil,
        duration: Int? = nil,
        file: String? = nil,
        size: Int? = nil,
        container: String? = "mp4",
        indexes: String? = nil,
        streams: [PMSKit.Stream]? = nil
    ) -> Part {
        Part(
            id: id,
            key: key ?? "/library/parts/\(id)/file.\(container ?? "mp4")",
            duration: duration,
            file: file,
            size: size,
            container: container,
            indexes: indexes,
            streams: streams
        )
    }

    static func media(
        id: Int = 1,
        duration: Int? = nil,
        bitrate: Int? = nil,
        width: Int? = nil,
        height: Int? = nil,
        videoCodec: String? = nil,
        audioCodec: String? = nil,
        container: String? = "mp4",
        parts: [Part]? = nil
    ) -> Media {
        Media(
            id: id,
            duration: duration,
            bitrate: bitrate,
            width: width,
            height: height,
            videoCodec: videoCodec,
            audioCodec: audioCodec,
            container: container,
            part: parts ?? [part(id: id, container: container)]
        )
    }

    static func item(
        ratingKey: String = "1",
        title: String = "Fixture",
        type: String = "movie",
        year: Int? = nil,
        duration: Int? = nil,
        viewOffset: Int? = nil,
        media: [Media]? = nil
    ) -> MediaItem {
        MediaItem(
            ratingKey: ratingKey,
            title: title,
            type: type,
            duration: duration,
            viewOffset: viewOffset,
            year: year,
            media: media
        )
    }
}

enum MediaBrowserJSONFixtures {
    static func videoStream(
        index: Int = 0,
        codec: String = "hevc",
        width: Int? = nil,
        height: Int? = nil,
        extra: [String: Any] = [:]
    ) -> [String: Any] {
        var stream: [String: Any] = ["Index": index, "Type": "Video", "Codec": codec]
        if let width { stream["Width"] = width }
        if let height { stream["Height"] = height }
        for (k, v) in extra { stream[k] = v }
        return stream
    }

    static func audioStream(
        index: Int = 1,
        codec: String = "ac3",
        language: String? = nil,
        displayTitle: String? = nil,
        isDefault: Bool? = nil,
        channels: Int? = nil,
        extra: [String: Any] = [:]
    ) -> [String: Any] {
        var stream: [String: Any] = ["Index": index, "Type": "Audio", "Codec": codec]
        if let language { stream["Language"] = language }
        if let displayTitle { stream["DisplayTitle"] = displayTitle }
        if let isDefault { stream["IsDefault"] = isDefault }
        if let channels { stream["Channels"] = channels }
        for (k, v) in extra { stream[k] = v }
        return stream
    }

    static func mediaSource(
        id: String = "source-1",
        name: String? = nil,
        container: String? = nil,
        size: Int? = nil,
        bitrate: Int? = nil,
        width: Int? = nil,
        height: Int? = nil,
        videoCodec: String? = nil,
        audioCodec: String? = nil,
        etag: String? = nil,
        supportsDirectPlay: Bool? = nil,
        supportsDirectStream: Bool? = nil,
        supportsTranscoding: Bool? = nil,
        transcodingUrl: String? = nil,
        transcodingSubProtocol: String? = nil,
        transcodingContainer: String? = nil,
        directStreamUrl: String? = nil,
        addApiKeyToDirectStreamUrl: Bool? = nil,
        transcodeReasons: [String]? = nil,
        streams: [[String: Any]]? = nil,
        extra: [String: Any] = [:]
    ) -> [String: Any] {
        var source: [String: Any] = ["Id": id]
        if let name { source["Name"] = name }
        if let container { source["Container"] = container }
        if let size { source["Size"] = size }
        if let bitrate { source["Bitrate"] = bitrate }
        if let width { source["Width"] = width }
        if let height { source["Height"] = height }
        if let videoCodec { source["VideoCodec"] = videoCodec }
        if let audioCodec { source["AudioCodec"] = audioCodec }
        if let etag { source["ETag"] = etag }
        if let supportsDirectPlay { source["SupportsDirectPlay"] = supportsDirectPlay }
        if let supportsDirectStream { source["SupportsDirectStream"] = supportsDirectStream }
        if let supportsTranscoding { source["SupportsTranscoding"] = supportsTranscoding }
        if let transcodingUrl { source["TranscodingUrl"] = transcodingUrl }
        if let transcodingSubProtocol { source["TranscodingSubProtocol"] = transcodingSubProtocol }
        if let transcodingContainer { source["TranscodingContainer"] = transcodingContainer }
        if let directStreamUrl { source["DirectStreamUrl"] = directStreamUrl }
        if let addApiKeyToDirectStreamUrl { source["AddApiKeyToDirectStreamUrl"] = addApiKeyToDirectStreamUrl }
        if let transcodeReasons { source["TranscodeReasons"] = transcodeReasons }
        if let streams { source["MediaStreams"] = streams }
        for (k, v) in extra { source[k] = v }
        return source
    }

    static func playbackInfoData(
        playSessionId: String? = "play-1",
        mediaSources: [[String: Any]]
    ) throws -> Data {
        var payload: [String: Any] = ["MediaSources": mediaSources]
        if let playSessionId { payload["PlaySessionId"] = playSessionId }
        return try JSONSerialization.data(withJSONObject: payload)
    }

    static func embyPlaybackInfo(
        playSessionId: String? = "play-1",
        mediaSources: [[String: Any]]
    ) throws -> EmbyPlaybackInfoResponse {
        try EmbyPlaybackInfoResponse.decode(from: playbackInfoData(
            playSessionId: playSessionId, mediaSources: mediaSources))
    }

    static func jellyfinPlaybackInfo(
        playSessionId: String? = "play-1",
        mediaSources: [[String: Any]]
    ) throws -> JellyfinPlaybackInfoResponse {
        try JellyfinPlaybackInfoResponse.decode(from: playbackInfoData(
            playSessionId: playSessionId, mediaSources: mediaSources))
    }

    static func baseItemData(
        id: String,
        name: String,
        type: String,
        extra: [String: Any] = [:]
    ) throws -> Data {
        var payload: [String: Any] = ["Id": id, "Name": name, "Type": type]
        for (k, v) in extra { payload[k] = v }
        return try JSONSerialization.data(withJSONObject: payload)
    }
}

enum PlexJSONFixtures {
    static func mediaContainerData(metadata: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["MediaContainer": ["Metadata": metadata]])
    }

    static func item(
        ratingKey: String = "1",
        title: String = "Fixture",
        type: String = "movie",
        extra: [String: Any] = [:]
    ) -> [String: Any] {
        var obj: [String: Any] = ["ratingKey": ratingKey, "title": title, "type": type]
        for (k, v) in extra { obj[k] = v }
        return obj
    }
}

/// Shared Linux-portable repository source reader for formal-model conformance tests.
enum RepositorySourceReader {
    static let repoRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    static func text(_ relativePath: String) -> String? {
        try? String(contentsOf: repoRoot.appendingPathComponent(relativePath), encoding: .utf8)
    }

    /// Extract one function from its declaration to the next sibling declaration (or closing brace).
    static func function(
        named name: String,
        in relativePath: String,
        stopAtClosingBrace: Bool = false,
        includeInternal: Bool = true,
        stopMarkers: [String] = ["\n    private func ", "\n    func ", "\n    var "]
    ) -> String? {
        guard let source = text(relativePath) else { return nil }
        let prefixes = includeInternal
            ? ["    private func \(name)(", "    func \(name)("]
            : ["    private func \(name)("]
        guard let start = prefixes.compactMap({ source.range(of: $0) }).first else { return nil }
        if stopAtClosingBrace {
            let rest = source[start.lowerBound...]
            let end = rest.range(of: "\n    }\n")?.upperBound ?? rest.endIndex
            return String(rest[..<end])
        }
        let rest = source[start.upperBound...]
        let end = stopMarkers.compactMap { rest.range(of: $0)?.lowerBound }.min() ?? rest.endIndex
        return String(source[start.lowerBound..<end])
    }

    /// Extract text from the first `from` marker through the next `through` marker (inclusive).
    static func range(in relativePath: String, from: String, through: String) -> String? {
        guard let source = text(relativePath),
              let start = source.range(of: from),
              let end = source.range(of: through, range: start.upperBound..<source.endIndex)
        else { return nil }
        return String(source[start.lowerBound..<end.upperBound])
    }

    /// Extract text from `start` up to (excluding) the next `end` marker.
    static func slice(from start: String, to end: String, in relativePath: String) -> String? {
        guard let source = text(relativePath),
              let head = source.range(of: start),
              let tail = source.range(of: end, range: head.upperBound..<source.endIndex) else { return nil }
        return String(source[head.lowerBound..<tail.lowerBound])
    }
}

// MARK: - Live probe PlayQueue helpers (test-only; unused by production app targets)

extension PlayQueue {
    /// `GET /playQueues/{id}` — refresh the server-side queue window.
    static func getRequest(server: URL,
                           token: String,
                           identity: ClientIdentity,
                           playQueueID: Int) -> PlexRequest {
        PlexRequest(url: server.appendingPathComponent("/playQueues/\(playQueueID)"),
                    method: "GET",
                    headers: PlexHeaders.standard(identity: identity, token: token))
    }

    /// `PUT /playQueues/{id}?uri=...&next=1` — add an item immediately after the selected item.
    static func playNextRequest(server: URL,
                                token: String,
                                identity: ClientIdentity,
                                playQueueID: Int,
                                machineIdentifier: String,
                                ratingKey: String) -> PlexRequest {
        PlexRequest(url: server.appendingPathComponent("/playQueues/\(playQueueID)"),
                    method: "PUT",
                    queryItems: [
                        .init(name: "uri", value: itemURI(machineIdentifier: machineIdentifier,
                                                          ratingKey: ratingKey)),
                        .init(name: "next", value: "1"),
                        .init(name: "X-Plex-Token", value: token),
                    ] + TimelineRequest.identityQueryItems(identity),
                    headers: PlexHeaders.standard(identity: identity, token: token))
    }
}

#if canImport(Network)
/// Counts how many upstream `URLSession`s have become invalid. One observer is shared by every
/// session its proxy makes, so the count shows both a leak and a double release.
final class InvalidationObserver: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var invalidated: [ObjectIdentifier: Int] = [:]
    /// Kept alive so that a later session cannot reuse an earlier one's address.
    private var sessions: [URLSession] = []
    var count: Int { lock.withLock { invalidated.values.reduce(0, +) } }
    var distinctSessions: Int { lock.withLock { invalidated.count } }
    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        lock.withLock {
            sessions.append(session)
            invalidated[ObjectIdentifier(session), default: 0] += 1
        }
    }
}
#endif
