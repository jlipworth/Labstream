import Foundation

/// Background warm-up of one playback session's chapter thumbnails.
///
/// Every request still goes through `SideAssetFetchCoordinator` (via the injected data loader),
/// so the conservative origin pacing applies unchanged. The prefetch owner is a *background*
/// owner: the coordinator admits it only when the Chapters panel's own on-demand owner has no
/// queued work at that origin, and a panel load for a chapter the prefetch already queued joins
/// (and promotes) that one request instead of starting a second one. Requests are issued one at a
/// time, so the prefetch never holds both concurrency slots.
///
/// `PlaybackController` schedules this a few seconds after playback reaches `.playing`, never
/// during startup, and cancels it on stop. The loop yields (returns to `.idle`, re-armable) as
/// soon as `shouldContinue` turns false, e.g. a stall, seek, or failure.
@MainActor
final class ChapterThumbnailPrefetcher {
    typealias Sleep = @Sendable (Duration) async throws -> Void

    enum Phase: Equatable, Sendable {
        case idle
        case scheduled
        case running
        case finished
    }

    /// What to warm. `request(index)` is evaluated lazily at fetch time so it always reflects the
    /// controller's current authenticated request material.
    struct Plan {
        let chapterCount: Int
        let currentIndex: Int?
        let request: @MainActor (Int) -> URLRequest?
    }

    /// Stop after this many consecutive failed chapters: a server that is refusing or down gets no
    /// further speculative traffic from this session.
    static let maximumConsecutiveFailures = 3

    let owner: SideAssetOwner
    private(set) var phase: Phase = .idle
    private let cache: ChapterThumbnailImageCache
    private let dataLoader: ChapterThumbnailLoader.DataLoader
    private let sleep: Sleep
    private let cancelOwner: @Sendable (SideAssetOwner) async -> Void
    private var task: Task<Void, Never>?
    private var runID = 0
    #if DEBUG
    private(set) var requestedIndicesForTesting: [Int] = []
    #endif

    init(
        cache: ChapterThumbnailImageCache,
        owner: SideAssetOwner = ChapterThumbnailPrefetcher.makeOwner(),
        dataLoader: ChapterThumbnailLoader.DataLoader? = nil,
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
        cancelOwner: @escaping @Sendable (SideAssetOwner) async -> Void = {
            await SideAssetFetchCoordinator.shared.cancel(owner: $0)
        }
    ) {
        self.cache = cache
        self.owner = owner
        self.dataLoader = dataLoader ?? { request in
            try await ChapterThumbnailLoader.coordinatedData(for: request, owner: owner)
        }
        self.sleep = sleep
        self.cancelOwner = cancelOwner
    }

    /// Per-session owner: cancelling one controller's prefetch can never cancel a successor's.
    nonisolated static func makeOwner() -> SideAssetOwner {
        SideAssetOwner(rawValue: "player-chapter-thumbnails-prefetch\u{0}\(UUID().uuidString)",
                       isBackground: true)
    }

    /// Current chapter first, then alternating outward: next, previous, next+1, previous-1, …
    /// Without a current chapter the list is warmed from the start. Bounded by `limit` so the
    /// prefetch never evicts its own earlier (nearest) entries from the session cache.
    nonisolated static func order(chapterCount: Int, currentIndex: Int?, limit: Int) -> [Int] {
        guard chapterCount > 0, limit > 0 else { return [] }
        let center = min(max(currentIndex ?? 0, 0), chapterCount - 1)
        var result = [center]
        var distance = 1
        while result.count < min(chapterCount, limit),
              center + distance < chapterCount || center - distance >= 0 {
            if center + distance < chapterCount { result.append(center + distance) }
            if result.count < limit, center - distance >= 0 { result.append(center - distance) }
            distance += 1
        }
        return Array(result.prefix(limit))
    }

    /// Idempotent: a scheduled, running, or finished prefetch is left alone.
    func schedule(
        after delay: Duration,
        plan: @escaping @MainActor () -> Plan?,
        shouldContinue: @escaping @MainActor () -> Bool
    ) {
        guard phase == .idle else { return }
        runID += 1
        let id = runID
        phase = .scheduled
        let sleep = self.sleep
        task = Task { [weak self] in
            do { try await sleep(delay) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.run(id: id, plan: plan, shouldContinue: shouldContinue)
        }
    }

    /// Terminal for the in-flight run; the owner may schedule again afterwards.
    func cancel() {
        runID += 1
        task?.cancel()
        task = nil
        let wasActive = phase == .scheduled || phase == .running
        phase = .idle
        if wasActive {
            let owner = self.owner
            let cancelOwner = self.cancelOwner
            Task { await cancelOwner(owner) }
        }
    }

    private func run(
        id: Int,
        plan makePlan: @MainActor () -> Plan?,
        shouldContinue: @MainActor () -> Bool
    ) async {
        guard id == runID else { return }
        guard shouldContinue(), let plan = makePlan() else {
            phase = .idle
            return
        }
        phase = .running
        var consecutiveFailures = 0
        let indices = Self.order(chapterCount: plan.chapterCount,
                                 currentIndex: plan.currentIndex,
                                 limit: cache.limits.maximumCount)
        for index in indices {
            guard id == runID, !Task.isCancelled else { return }
            guard shouldContinue() else {
                // Yield (stall, seek, failure); a later `.playing` re-arms and cache hits skip
                // everything already warmed.
                phase = .idle
                return
            }
            guard let request = plan.request(index) else { continue }
            #if DEBUG
            requestedIndicesForTesting.append(index)
            #endif
            do {
                if try await ChapterThumbnailLoader.image(
                    for: request, cache: cache, dataLoader: dataLoader) != nil {
                    consecutiveFailures = 0
                } else {
                    consecutiveFailures += 1
                }
            } catch is CancellationError {
                return
            } catch {
                consecutiveFailures += 1
            }
            if consecutiveFailures >= Self.maximumConsecutiveFailures { break }
        }
        guard id == runID else { return }
        phase = .finished
        task = nil
    }
}
