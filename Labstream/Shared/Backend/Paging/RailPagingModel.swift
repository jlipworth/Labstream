import Foundation
import Observation
import PMSKit

@MainActor @Observable
final class RailPagingModel {
    private(set) var items: [MediaItem] = []
    private(set) var initialError: String?
    private(set) var nextError: String?

    private var state: IncrementalPagingState?

    // Only the request accepted by the current generation owns the loading indicators.
    // A late completion from before a refresh cannot dismiss the new page's spinner.
    var isInitialLoading: Bool { state?.inFlightOffset == 0 }
    var isLoadingNext: Bool { (state?.inFlightOffset ?? 0) > 0 }

    var canLoadMore: Bool {
        guard let state else { return false }
        return !state.isTerminal && state.inFlightOffset == nil
    }

    func loadInitial(source: RailPagingSource) async {
        guard !Task.isCancelled else { return }
        if state?.identity != source.identity || state?.pageSize != source.pageSize {
            await refresh(source: source)
            return
        }
        guard items.isEmpty, !isInitialLoading else { return }
        await load(offset: 0, source: source)
    }

    func loadNext(source: RailPagingSource) async {
        guard !items.isEmpty, canLoadMore, let offset = state?.nextOffset else { return }
        await load(offset: offset, source: source)
    }

    func retryNext(source: RailPagingSource) async {
        guard let offset = state?.failedOffset else { return }
        await load(offset: offset, source: source)
    }

    func refresh(source: RailPagingSource) async {
        guard !Task.isCancelled else { return }
        if state != nil {
            state?.refresh(identity: source.identity, pageSize: source.pageSize)
        } else {
            state = IncrementalPagingState(identity: source.identity, pageSize: source.pageSize)
        }
        items = []
        initialError = nil
        nextError = nil
        await load(offset: 0, source: source)
    }

    private func load(offset: Int, source: RailPagingSource) async {
        // Mutate in place. Keeping a value snapshot across the fetch would copy every
        // previously loaded ID when the next page is appended.
        guard !Task.isCancelled, state?.identity == source.identity, state?.pageSize == source.pageSize,
              let token = state?.beginRequest(offset: offset) else { return }
        if offset == 0 { initialError = nil } else { nextError = nil }
        do {
            let page = try await source.fetchPage(offset, source.pageSize)
            // A transport can return a page after cancellation. Release its request token
            // through the same failure path as a thrown cancellation so the offset can retry.
            try Task.checkCancellation()
            guard state?.acceptPage(page.items.map(\.ratingKey), reportedTotal: page.reportedTotal,
                                    token: token) == true,
                  let newIDs = state?.loadedIDs.dropFirst(items.count) else { return }
            if newIDs.count == page.items.count {
                items.append(contentsOf: page.items)
            } else {
                // Overlapping pages keep the first occurrence in server order.
                var remaining = Set(newIDs)
                items.append(contentsOf: page.items.filter { remaining.remove($0.ratingKey) != nil })
            }
            initialError = nil
            nextError = nil
        } catch {
            guard state?.acceptFailure(token: token) == true else { return }
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            if offset == 0 { initialError = friendlyMessage(error) } else { nextError = friendlyMessage(error) }
        }
    }
}
