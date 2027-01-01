import Foundation
import Observation
import PMSKit

@MainActor
@Observable
final class LibraryPagingModel {
    private(set) var slots: [MediaItem?] = []
    private(set) var alphabetBuckets: [AlphabetBucket] = []
    private(set) var loadState: BrowseLoadState = .idle
    private(set) var total = 0
    private(set) var pageSize = LibraryPagingSource.defaultPageSize

    @ObservationIgnored private var pageFlights: [Int: PageFlight] = [:]
    @ObservationIgnored private var loadedIdentity: String?
    @ObservationIgnored private var activeIdentity: String?
    @ObservationIgnored private var activeLoadGeneration = 0
    /// Movie-version de-dup state (#108), present only when the source opts in
    /// (`collapsesMovieVersions`). It incrementally groups new page items and maintains a dense
    /// first-seen projection; `nil` for sources that show items verbatim (Plex, TV, etc.), which
    /// keep the lazy sparse-window paging below.
    @ObservationIgnored private var collapser: MovieVersionCollapser?

    /// One model-owned task per sparse page. Callers register as independent waiters, so cancelling
    /// a prefetching cell cannot cancel a rail jump (or another cell) awaiting the same fetch.
    private struct PageWaiter {
        let continuation: CheckedContinuation<Void, Never>
        let requestsRetryIfSlotRemainsEmpty: Bool
        let requestedIndex: Int
    }

    private struct PageFlight {
        let id: UUID
        var task: Task<Void, Never>
        var waiters: [UUID: PageWaiter] = [:]
    }

    private enum PageFlightAttemptOutcome {
        case success(LibraryPagingPage)
        case failure(Error)
    }
}

extension LibraryPagingModel {
    func load(source: LibraryPagingSource,
              force: Bool = false,
              isCurrent: @MainActor () -> Bool) async {
        let identity = source.identity
        if !force, loadedIdentity == identity, case .loaded = loadState { return }

        activeIdentity = identity
        activeLoadGeneration += 1
        let generation = activeLoadGeneration
        cancelPageFlights()
        pageSize = source.pageSize
        loadState = .loading
        slots = []
        total = 0
        alphabetBuckets = []
        collapser = source.collapsesMovieVersions ? MovieVersionCollapser() : nil
        let firstContentSpan = PerformanceInstrumentation.begin(
            .libraryGridFirstContent,
            backend: source.backendLabel)
        let completeSpan = PerformanceInstrumentation.begin(
            .libraryGridComplete,
            backend: source.backendLabel)

        if source.collapsesMovieVersions {
            await loadAllCollapsing(source: source,
                                    identity: identity,
                                    generation: generation,
                                    firstContentSpan: firstContentSpan,
                                    completeSpan: completeSpan,
                                    isCurrent: isCurrent)
        } else {
            await loadLazy(source: source,
                           identity: identity,
                           generation: generation,
                           firstContentSpan: firstContentSpan,
                           completeSpan: completeSpan,
                           isCurrent: isCurrent)
        }
    }

    // MARK: - Non-collapsing (lazy, sparse-window) path — unchanged behavior

    /// The original lazy-paged load: fetch page 0 + alphabet counts, pre-size a sparse
    /// `slots` array to the server total, and let scroll-prefetch fill the rest. Used by
    /// Plex, TV libraries, and every non-collapsing source. Untouched by #108.
    private func loadLazy(source: LibraryPagingSource,
                          identity: String,
                          generation: Int,
                          firstContentSpan: PerformanceSpan,
                          completeSpan: PerformanceSpan,
                          isCurrent: @MainActor () -> Bool) async {
        let span = PerformanceInstrumentation.begin(.libraryGridInitialPage,
                                                     backend: source.backendLabel,
                                                     fields: ["page_size": source.pageSize])
        do {
            async let pageResult = source.fetchPage(0, source.pageSize)
            async let alphabetCounts = source.fetchAlphabetCounts()
            let page = try await pageResult

            guard isCurrent(), activeIdentity == identity, activeLoadGeneration == generation else {
                firstContentSpan.end(result: "superseded")
                completeSpan.end(result: "superseded")
                span.end(result: "stale")
                return
            }
            applyInitialPage(page,
                             alphabetBuckets: [],
                             source: source,
                             identity: identity)
            #if DEBUG || PERFORMANCE_AUDIT
            firstContentSpan.end(
                result: BrowsePerformanceMeasurementPolicy.firstContentResult(itemCount: page.items.count),
                fields: [
                "item_count": page.items.count,
                "total_count": page.total,
                "page_count": 1,
                "publication_count": 1,
                "collapse_mode": "sparse",
            ])
            #endif
            span.end(fields: [
                "item_count": page.items.count,
                "total_count": page.total,
            ])

            let buckets = AlphabetBucket.buckets(from: await alphabetCounts, total: page.total)
            guard isCurrent(), activeIdentity == identity, activeLoadGeneration == generation else {
                completeSpan.end(result: "superseded")
                return
            }
            alphabetBuckets = buckets
            completeSpan.end(fields: [
                "item_count": page.items.count,
                "total_count": page.total,
                "page_count": 1,
                "publication_count": 2,
                "collapse_mode": "sparse",
            ])
        } catch {
            let isCurrentIdentity = isCurrent()
                && activeIdentity == identity
                && activeLoadGeneration == generation
            guard isCurrentIdentity else {
                #if DEBUG || PERFORMANCE_AUDIT
                firstContentSpan.end(result: BrowsePerformanceMeasurementPolicy.caughtErrorResult(
                    isCurrentIdentity: false,
                    taskIsCancelled: Task.isCancelled,
                    errorIsCancellation: error is CancellationError))
                completeSpan.end(result: BrowsePerformanceMeasurementPolicy.caughtErrorResult(
                    isCurrentIdentity: false,
                    taskIsCancelled: Task.isCancelled,
                    errorIsCancellation: error is CancellationError))
                span.end(result: Task.isCancelled || error is CancellationError ? "cancelled" : "stale")
                #endif
                return
            }
            #if DEBUG || PERFORMANCE_AUDIT
            firstContentSpan.end(result: BrowsePerformanceMeasurementPolicy.caughtErrorResult(
                isCurrentIdentity: true,
                taskIsCancelled: Task.isCancelled,
                errorIsCancellation: error is CancellationError),
                                 fields: ["error": performanceErrorLabel(error)])
            completeSpan.end(result: BrowsePerformanceMeasurementPolicy.caughtErrorResult(
                isCurrentIdentity: true,
                taskIsCancelled: Task.isCancelled,
                errorIsCancellation: error is CancellationError),
                             fields: ["error": performanceErrorLabel(error)])
            span.end(result: BrowsePerformanceMeasurementPolicy.caughtErrorResult(
                isCurrentIdentity: true,
                taskIsCancelled: Task.isCancelled,
                errorIsCancellation: error is CancellationError),
                     fields: ["error": performanceErrorLabel(error)])
            #endif
            finishFailedFirstPage(error)
            // Structured `async let` alphabet work is cancelled at scope exit. Do not wait
            // for slow rail probes after the first page fails (#96).
        }
    }

    // MARK: - Collapsing (load-all, incremental dedup) path — #108

    /// Later collapsing pages kept in flight at once. Small, so a large Jellyfin/Emby movie
    /// library overlaps its round trips without flooding the server with recursive queries.
    nonisolated static let collapsingPageWindow = 3

    private struct CollapsingPageResult: Sendable {
        let offset: Int
        let outcome: Result<LibraryPagingPage, any Error>
    }

    /// Load EVERY page of a collapsing movie source up front, ingesting each into the
    /// collapser and re-projecting the dense deduped `slots` after every page so movies
    /// appear progressively. `total` only ever grows (it tracks the distinct movies known so
    /// far); there are no placeholder holes; scroll-prefetch is disabled. Once the full load
    /// finishes, the alphabet rail is built from the final collapsed list's own positions.
    ///
    /// Structurally fixes F1/F2/F3: the grid renders the dense collapsed list directly, so
    /// there is no server-offset translation (F2), no shrinking estimated total (F3), and the
    /// rail offsets index into that same list (F1).
    private func loadAllCollapsing(source: LibraryPagingSource,
                                   identity: String,
                                   generation: Int,
                                   firstContentSpan: PerformanceSpan,
                                   completeSpan: PerformanceSpan,
                                   isCurrent: @MainActor () -> Bool) async {
        let span = PerformanceInstrumentation.begin(.libraryGridInitialPage,
                                                     backend: source.backendLabel,
                                                     fields: ["page_size": source.pageSize])
        do {
            let first = try await source.fetchPage(0, source.pageSize)
            guard isCurrent(), activeIdentity == identity, activeLoadGeneration == generation else {
                firstContentSpan.end(result: "superseded")
                completeSpan.end(result: "superseded")
                span.end(result: "stale")
                return
            }
            ingestCollapsed(first.items)
            // Show the grid immediately after the first page; keep loading the rest below.
            // Deliberately do NOT latch `loadedIdentity` here. That flag gates the
            // same-identity re-entry short-circuit in `load()`; for the collapsing path it must
            // mean "every page ingested", not merely "page 0 shown". Latching after page 0 froze
            // a permanently partial grid whenever the loop below was interrupted — a transient
            // later-page fetch error (kept as `.loaded` in the catch) or task cancellation from a
            // navigation push — because re-entry would short-circuit before finishing the load.
            // We keep publishing the partial prefix immediately (unchanged perceived latency);
            // only the completion latch moves to after the loop.
            loadState = .loaded
            #if DEBUG || PERFORMANCE_AUDIT
            firstContentSpan.end(
                result: BrowsePerformanceMeasurementPolicy.firstContentResult(itemCount: total),
                fields: [
                "item_count": total,
                "total_count": first.total,
                "page_count": 1,
                "publication_count": 1,
                "collapse_mode": "collapsed",
            ])
            #endif

            var loadedPages = 1
            var serverTotal = first.total
            var lastPageWasEmpty = first.items.isEmpty
            let pageSize = source.pageSize
            let fetchPage = source.fetchPage
            // Keep paging until we've covered the reported total (or hit an empty page). Later
            // pages are requested through a small window so the remaining round trips overlap,
            // but they are ingested strictly in offset order, so the collapser sees exactly the
            // same page sequence (and first-seen representative order) as a serial walk. A
            // fetch failure is likewise surfaced only when ingestion reaches its offset, so a
            // failed page past an empty page is ignored exactly as a serial walk never asks.
            let superseded = try await withThrowingTaskGroup(of: CollapsingPageResult.self) { group in
                var nextRequest = pageSize
                var nextIngest = pageSize
                var arrived: [Int: Result<LibraryPagingPage, any Error>] = [:]

                func requestAvailablePages() {
                    while !lastPageWasEmpty, nextRequest < serverTotal,
                          nextRequest - nextIngest < Self.collapsingPageWindow * pageSize {
                        let offset = nextRequest
                        group.addTask {
                            do {
                                return CollapsingPageResult(offset: offset,
                                                            outcome: .success(try await fetchPage(offset, pageSize)))
                            } catch {
                                return CollapsingPageResult(offset: offset, outcome: .failure(error))
                            }
                        }
                        nextRequest += pageSize
                    }
                }

                requestAvailablePages()
                while !lastPageWasEmpty, nextIngest < serverTotal, let result = try await group.next() {
                    arrived[result.offset] = result.outcome
                    while !lastPageWasEmpty, let outcome = arrived.removeValue(forKey: nextIngest) {
                        guard isCurrent(), activeIdentity == identity, activeLoadGeneration == generation else {
                            group.cancelAll()
                            return true
                        }
                        let page = try outcome.get()
                        ingestCollapsed(page.items)
                        loadedPages += 1
                        lastPageWasEmpty = page.items.isEmpty
                        // The server total can only be trusted to grow; never let a later page's
                        // smaller `total` cut the loop short before all items are fetched.
                        serverTotal = max(serverTotal, page.total)
                        nextIngest += pageSize
                    }
                    requestAvailablePages()
                }
                // Pages requested past an empty page are never ingested.
                group.cancelAll()
                return false
            }
            // Leaving the group waits for any cancelled speculative fetches to finish; a newer
            // load can start during that wait, so re-check before publishing completion.
            guard !superseded,
                  isCurrent(), activeIdentity == identity, activeLoadGeneration == generation else {
                completeSpan.end(result: "superseded")
                span.end(result: "stale")
                return
            }

            // Full load complete → it is now safe to latch the fully-loaded identity so
            // same-identity re-entry short-circuits in `load()`. Until this point `loadedIdentity`
            // stays nil, so an interrupted partial load self-heals: the next `load()` re-runs
            // `loadAllCollapsing` from scratch, atomically rebuilding `slots` behind a fresh
            // collapser and a bumped generation. Mirror the prior empty-first-page policy via the
            // final collapsed count so genuinely empty libraries are still cached only when the
            // source opts in.
            loadedIdentity = (source.cacheEmptyFirstPage || total > 0) ? identity : nil
            // Full load complete → build the rail from the final collapsed list's positions
            // (F1 fix). Until now `alphabetBuckets` stayed empty (rail hidden during load).
            let collapsed = collapser?.collapsedItems() ?? []
            // Bucket offsets index into the collapsed list, which is only meaningful when it
            // is alphabetically ordered and unfiltered — hide the rail otherwise.
            alphabetBuckets = source.supportsAlphabetRail
                ? AlphabetBucket.buckets(fromTitles: collapsed.map(\.title))
                : []
            completeSpan.end(fields: [
                "item_count": collapsed.count,
                "total_count": serverTotal,
                "page_count": loadedPages,
                "publication_count": loadedPages + (source.supportsAlphabetRail ? 1 : 0),
                "collapse_mode": "collapsed",
            ])
            span.end(fields: [
                "item_count": collapsed.count,
                "total_count": serverTotal,
                "page_count": loadedPages,
                "alphabet_count": alphabetBuckets.count,
            ])
        } catch {
            let isCurrentIdentity = isCurrent()
                && activeIdentity == identity
                && activeLoadGeneration == generation
            guard isCurrentIdentity else {
                #if DEBUG || PERFORMANCE_AUDIT
                firstContentSpan.end(result: BrowsePerformanceMeasurementPolicy.caughtErrorResult(
                    isCurrentIdentity: false,
                    taskIsCancelled: Task.isCancelled,
                    errorIsCancellation: error is CancellationError))
                completeSpan.end(result: BrowsePerformanceMeasurementPolicy.caughtErrorResult(
                    isCurrentIdentity: false,
                    taskIsCancelled: Task.isCancelled,
                    errorIsCancellation: error is CancellationError))
                span.end(result: Task.isCancelled || error is CancellationError ? "cancelled" : "stale")
                #endif
                return
            }
            // If we already showed the first page, keep what we have rather than wiping the
            // grid to an error; otherwise surface the failure.
            if case .loaded = loadState {
                completeSpan.end(result: Task.isCancelled || error is CancellationError
                                 ? "cancelled" : "partial", fields: [
                    "item_count": total,
                    "total_count": total,
                    "error": performanceErrorLabel(error),
                ])
                span.end(result: Task.isCancelled || error is CancellationError
                         ? "cancelled" : "partial",
                         fields: ["error": performanceErrorLabel(error)])
            } else {
                #if DEBUG || PERFORMANCE_AUDIT
                firstContentSpan.end(result: BrowsePerformanceMeasurementPolicy.caughtErrorResult(
                    isCurrentIdentity: true,
                    taskIsCancelled: Task.isCancelled,
                    errorIsCancellation: error is CancellationError),
                                     fields: ["error": performanceErrorLabel(error)])
                completeSpan.end(result: BrowsePerformanceMeasurementPolicy.caughtErrorResult(
                    isCurrentIdentity: true,
                    taskIsCancelled: Task.isCancelled,
                    errorIsCancellation: error is CancellationError),
                                 fields: ["error": performanceErrorLabel(error)])
                span.end(result: BrowsePerformanceMeasurementPolicy.caughtErrorResult(
                    isCurrentIdentity: true,
                    taskIsCancelled: Task.isCancelled,
                    errorIsCancellation: error is CancellationError),
                         fields: ["error": performanceErrorLabel(error)])
                #endif
                finishFailedFirstPage(error)
            }
        }
    }

    /// A cancelled load is not a failure, whatever error its request ended with (#652). `.idle`
    /// keeps the loading placeholder up, and the owner's next load starts again.
    private func finishFailedFirstPage(_ error: Error) {
        loadState = Task.isCancelled ? .idle : .failed(friendlyMessage(error))
    }

    /// Apply only the projection positions changed by the newly fetched page. The collapser
    /// owns stable first-seen indices, so existing representatives update in place and new
    /// representatives append densely. `total` therefore grows monotonically and no page
    /// re-collapses or re-publishes unrelated history.
    private func ingestCollapsed(_ items: [MediaItem]) {
        // Mutate the optional's wrapped value in place. Copying it to a local before mutation
        // would trigger copy-on-write of the accumulated groups and recreate the per-page
        // history cost this path is designed to remove.
        guard let delta = collapser?.ingest(items) else { return }

        if slots.count < delta.count {
            slots.append(contentsOf: repeatElement(nil, count: delta.count - slots.count))
        }
        for update in delta.updates {
            slots[update.index] = update.item
        }
        total = delta.count
    }

    func prefetch(containing index: Int,
                  source: LibraryPagingSource,
                  isCurrent: @escaping @MainActor () -> Bool) async {
        await loadPage(containing: index, source: source, isCurrent: isCurrent)
    }

    /// Whether the displayed slot already has its item. Alphabet jumps use this to stay
    /// purely local for loaded pages instead of re-fetching up to `pageSize` unchanged items.
    func isLoaded(at index: Int) -> Bool {
        slots.indices.contains(index) && slots[index] != nil
    }

    func loadPage(containing index: Int,
                  source: LibraryPagingSource,
                  isCurrent: @escaping @MainActor () -> Bool) async {
        // Collapsing sources load every page up front (#108): everything is already in
        // `slots`, there are no placeholders to fill, and the projected index is NOT a server
        // offset — so scroll-prefetch and rail-jump page loads are no-ops here. This removes
        // the serverOffset translation path entirely (and with it the F2 hole bug).
        guard collapser == nil else { return }

        guard !Task.isCancelled, isCurrent(), activeIdentity == source.identity else { return }
        let generation = activeLoadGeneration
        guard slots.indices.contains(index) else { return }

        // The first page and previously visited pages are already authoritative. In particular,
        // most A-Z taps land inside page 0; fetching that whole page again made a local jump wait
        // on the network and republished every slot, restarting visible artwork work.
        guard slots[index] == nil else { return }

        let window = PagingPageWindow(pageSize: source.pageSize)
        guard let page = window.page(containing: index),
              let start = window.startOffset(forPage: page) else { return }

        if let flight = pageFlights[page] {
            await waitForPageFlight(page: page,
                                    flightID: flight.id,
                                    requestsRetryIfSlotRemainsEmpty: true,
                                    requestedIndex: index)
            return
        }

        let flightID = UUID()
        let task = makePageFlightTask(page: page,
                                      start: start,
                                      flightID: flightID,
                                      attempt: 0,
                                      source: source,
                                      identity: source.identity,
                                      generation: generation,
                                      isCurrent: isCurrent)
        pageFlights[page] = PageFlight(id: flightID, task: task)
        await waitForPageFlight(page: page,
                                flightID: flightID,
                                requestsRetryIfSlotRemainsEmpty: false,
                                requestedIndex: index)
    }

    /// The fetch task weakly captures the model and does not promote that reference until after
    /// the transport returns. Removing the last waiter can therefore cancel/drop the flight
    /// without a model -> task -> model retain cycle, even if the transport ignores cancellation.
    private func makePageFlightTask(
        page: Int,
        start: Int,
        flightID: UUID,
        attempt: Int,
        source: LibraryPagingSource,
        identity: String,
        generation: Int,
        isCurrent: @escaping @MainActor () -> Bool
    ) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            let span = PerformanceInstrumentation.begin(
                .libraryGridPage,
                backend: source.backendLabel,
                fields: ["page": page, "page_size": source.pageSize, "attempt": attempt + 1]
            )
            let outcome: PageFlightAttemptOutcome
            do {
                outcome = .success(try await source.fetchPage(start, source.pageSize))
            } catch {
                outcome = .failure(error)
            }

            let wasCancelled = Task.isCancelled
            guard let self else {
                span.end(result: wasCancelled ? "cancelled" : "orphaned", fields: [
                    "page": page,
                    "page_size": source.pageSize,
                    "attempt": attempt + 1,
                ])
                return
            }
            self.completePageFlightAttempt(outcome,
                                           wasCancelled: wasCancelled,
                                           span: span,
                                           page: page,
                                           start: start,
                                           flightID: flightID,
                                           attempt: attempt,
                                           source: source,
                                           identity: identity,
                                           generation: generation,
                                           isCurrent: isCurrent)
        }
    }

    private func completePageFlightAttempt(
        _ outcome: PageFlightAttemptOutcome,
        wasCancelled: Bool,
        span: PerformanceSpan,
        page: Int,
        start: Int,
        flightID: UUID,
        attempt: Int,
        source: LibraryPagingSource,
        identity: String,
        generation: Int,
        isCurrent: @escaping @MainActor () -> Bool
    ) {
        guard let flight = pageFlights[page], flight.id == flightID else {
            span.end(result: wasCancelled ? "cancelled" : "stale", fields: [
                "page": page,
                "page_size": source.pageSize,
                "attempt": attempt + 1,
            ])
            return
        }
        guard !wasCancelled else {
            span.end(result: "cancelled", fields: [
                "page": page,
                "page_size": source.pageSize,
                "attempt": attempt + 1,
            ])
            finishPageFlight(page: page, flightID: flightID)
            return
        }
        guard isCurrent(), activeIdentity == identity, activeLoadGeneration == generation else {
            span.end(result: "stale", fields: [
                "page": page,
                "page_size": source.pageSize,
                "attempt": attempt + 1,
            ])
            finishPageFlight(page: page, flightID: flightID)
            return
        }

        switch outcome {
        case .success(let pageResult):
            PagingPageWindow.insert(pageResult.items, into: &slots, at: start)
            span.end(fields: [
                "item_count": pageResult.items.count,
                "page": page,
                "page_size": source.pageSize,
                "attempt": attempt + 1,
            ])
            if retryPageFlightIfNeeded(flight: flight,
                                        page: page,
                                        start: start,
                                        flightID: flightID,
                                        attempt: attempt,
                                        source: source,
                                        identity: identity,
                                        generation: generation,
                                        isCurrent: isCurrent) {
                return
            }
            finishPageFlight(page: page, flightID: flightID)

        case .failure(let error):
            span.end(result: "failure", fields: [
                "error": performanceErrorLabel(error),
                "page": page,
                "page_size": source.pageSize,
                "attempt": attempt + 1,
            ])

            // An Emby 500 that gets this far has already been asked twice (#709).
            // Any other final error still gets this retry, even if the first answer was a 500.
            let alreadyRepeated = if case EmbyBrowseService.ServiceError.http(500) = error { true } else { false }
            if !alreadyRepeated,
               retryPageFlightIfNeeded(flight: flight,
                                        page: page,
                                        start: start,
                                        flightID: flightID,
                                        attempt: attempt,
                                        source: source,
                                        identity: identity,
                                        generation: generation,
                                        isCurrent: isCurrent) {
                return
            }
            finishPageFlight(page: page, flightID: flightID)
        }
    }

    /// Preserve the old rail-jump contract: a caller that joined a prefetching page gets one
    /// immediate retry while its requested slot is still empty. This applies to fetch failures
    /// and short successful pages. Keeping the retry inside the same flight makes any number of
    /// joiners collectively request at most one retry without a post-completion creation race.
    private func retryPageFlightIfNeeded(
        flight: PageFlight,
        page: Int,
        start: Int,
        flightID: UUID,
        attempt: Int,
        source: LibraryPagingSource,
        identity: String,
        generation: Int,
        isCurrent: @escaping @MainActor () -> Bool
    ) -> Bool {
        let hasStrandedJoiner = flight.waiters.values.contains { waiter in
            waiter.requestsRetryIfSlotRemainsEmpty
                && slots.indices.contains(waiter.requestedIndex)
                && slots[waiter.requestedIndex] == nil
        }
        guard attempt == 0,
              hasStrandedJoiner,
              var current = pageFlights[page],
              current.id == flightID else { return false }

        current.task = makePageFlightTask(page: page,
                                          start: start,
                                          flightID: flightID,
                                          attempt: attempt + 1,
                                          source: source,
                                          identity: identity,
                                          generation: generation,
                                          isCurrent: isCurrent)
        pageFlights[page] = current
        return true
    }

    /// Await one shared flight without transferring cancellation ownership to the caller. A
    /// cancelled waiter resumes immediately; the model-owned task continues for other waiters.
    private func waitForPageFlight(
        page: Int,
        flightID: UUID,
        requestsRetryIfSlotRemainsEmpty: Bool,
        requestedIndex: Int
    ) async {
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled,
                      var flight = pageFlights[page],
                      flight.id == flightID else {
                    continuation.resume()
                    return
                }
                flight.waiters[waiterID] = PageWaiter(
                    continuation: continuation,
                    requestsRetryIfSlotRemainsEmpty: requestsRetryIfSlotRemainsEmpty,
                    requestedIndex: requestedIndex
                )
                pageFlights[page] = flight
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelPageWaiter(page: page, flightID: flightID, waiterID: waiterID)
            }
        }
    }

    private func cancelPageWaiter(page: Int, flightID: UUID, waiterID: UUID) {
        guard var flight = pageFlights[page], flight.id == flightID,
              let waiter = flight.waiters.removeValue(forKey: waiterID) else { return }
        waiter.continuation.resume()

        if flight.waiters.isEmpty {
            // Remove before cancelling so a transport that ignores cancellation cannot commit
            // into, or delete, a replacement flight for the same page.
            pageFlights.removeValue(forKey: page)
            flight.task.cancel()
        } else {
            pageFlights[page] = flight
        }
    }

    private func finishPageFlight(page: Int, flightID: UUID) {
        guard let flight = pageFlights[page], flight.id == flightID else { return }
        pageFlights.removeValue(forKey: page)
        for waiter in flight.waiters.values { waiter.continuation.resume() }
    }

    private func cancelPageFlights() {
        let flights = Array(pageFlights.values)
        pageFlights.removeAll()
        for flight in flights {
            flight.task.cancel()
            for waiter in flight.waiters.values { waiter.continuation.resume() }
        }
    }

#if DEBUG
    /// Deterministic hosted-test seam for awaiting a reset flight after its waiter has detached.
    func pageFlightTaskForTesting(page: Int) -> Task<Void, Never>? {
        pageFlights[page]?.task
    }
#endif

    private func applyInitialPage(_ page: LibraryPagingPage,
                                  alphabetBuckets: [AlphabetBucket],
                                  source: LibraryPagingSource,
                                  identity: String) {
        total = page.total
        slots = PagingPageWindow.slots(total: page.total, inserting: page.items)
        self.alphabetBuckets = alphabetBuckets
        loadedIdentity = (source.cacheEmptyFirstPage || !page.items.isEmpty) ? identity : nil
        loadState = .loaded
    }

    private func performanceErrorLabel(_ error: Error) -> String {
        if let paging = error as? LibraryPagingError {
            return paging.performanceLabel
        }
        return PerformanceInstrumentation.errorLabel(error)
    }
}
