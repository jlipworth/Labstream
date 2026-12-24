import SwiftUI

/// Apple TV has no pull-to-refresh gesture. Give the remote a button that retries the
/// failed load in place, using the callback owned by that specific screen.
@MainActor
func tvBrowseRetry(_ reload: @escaping @MainActor () async -> Void) -> (() -> Void)? {
    #if os(tvOS)
    return { Task { await reload() } }
    #else
    return nil
    #endif
}

/// Shared loading / failed / empty / loaded scaffold for browse screens backed by `BrowseLoadState`.
struct BrowseStateContainer<Loading: View, Empty: View, Content: View>: View {
    let state: BrowseLoadState
    let isEmpty: Bool
    let errorTitle: String
    let minHeight: CGFloat?
    let onRetry: (() -> Void)?
    @ViewBuilder let loading: () -> Loading
    @ViewBuilder let empty: () -> Empty
    @ViewBuilder let content: () -> Content

    init(state: BrowseLoadState,
         isEmpty: Bool = false,
         errorTitle: String,
         minHeight: CGFloat? = 360,
         onRetry: (() -> Void)? = nil,
         @ViewBuilder loading: @escaping () -> Loading,
         @ViewBuilder empty: @escaping () -> Empty,
         @ViewBuilder content: @escaping () -> Content) {
        self.state = state
        self.isEmpty = isEmpty
        self.errorTitle = errorTitle
        self.minHeight = minHeight
        self.onRetry = onRetry
        self.loading = loading
        self.empty = empty
        self.content = content
    }

    var body: some View {
        switch state {
        case .idle, .loading:
            loading()
        case .failed(let message):
            failedView(message: message)
                .applyBrowsePlaceholderFrame(minHeight: minHeight)
        case .loaded:
            if isEmpty {
                empty()
            } else {
                content()
            }
        }
    }

    @ViewBuilder
    private func failedView(message: String) -> some View {
        if let onRetry {
            ContentUnavailableView {
                Label(errorTitle, systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Retry", action: onRetry)
            }
        } else {
            ContentUnavailableView(errorTitle,
                                   systemImage: "exclamationmark.triangle",
                                   description: Text(message))
        }
    }
}

extension BrowseStateContainer where Empty == BrowseUnavailablePlaceholder {
    init(state: BrowseLoadState,
         isEmpty: Bool,
         errorTitle: String,
         emptyTitle: String,
         emptySystemImage: String,
         emptyDescription: String,
         minHeight: CGFloat? = 360,
         onRetry: (() -> Void)? = nil,
         @ViewBuilder loading: @escaping () -> Loading,
         @ViewBuilder content: @escaping () -> Content) {
        self.init(state: state,
                  isEmpty: isEmpty,
                  errorTitle: errorTitle,
                  minHeight: minHeight,
                  onRetry: onRetry,
                  loading: loading,
                  empty: {
                      BrowseUnavailablePlaceholder(title: emptyTitle,
                                                   systemImage: emptySystemImage,
                                                   description: emptyDescription,
                                                   minHeight: minHeight)
                  },
                  content: content)
    }
}

extension BrowseStateContainer where Loading == BrowseLoadingPlaceholder, Empty == BrowseUnavailablePlaceholder {
    init(state: BrowseLoadState,
         isEmpty: Bool,
         loadingTitle: String? = "Loading…",
         errorTitle: String,
         emptyTitle: String,
         emptySystemImage: String,
         emptyDescription: String,
         minHeight: CGFloat? = 360,
         loadingMinHeight: CGFloat? = nil,
         onRetry: (() -> Void)? = nil,
         @ViewBuilder content: @escaping () -> Content) {
        self.init(state: state,
                  isEmpty: isEmpty,
                  errorTitle: errorTitle,
                  minHeight: minHeight,
                  onRetry: onRetry,
                  loading: {
                      BrowseLoadingPlaceholder(title: loadingTitle,
                                               minHeight: loadingMinHeight ?? minHeight)
                  },
                  empty: {
                      BrowseUnavailablePlaceholder(title: emptyTitle,
                                                   systemImage: emptySystemImage,
                                                   description: emptyDescription,
                                                   minHeight: minHeight)
                  },
                  content: content)
    }
}

extension BrowseStateContainer where Empty == EmptyView {
    init(state: BrowseLoadState,
         errorTitle: String,
         minHeight: CGFloat? = 360,
         onRetry: (() -> Void)? = nil,
         @ViewBuilder loading: @escaping () -> Loading,
         @ViewBuilder content: @escaping () -> Content) {
        self.init(state: state,
                  isEmpty: false,
                  errorTitle: errorTitle,
                  minHeight: minHeight,
                  onRetry: onRetry,
                  loading: loading,
                  empty: { EmptyView() },
                  content: content)
    }
}

extension BrowseStateContainer where Loading == BrowseLoadingPlaceholder, Empty == EmptyView {
    init(state: BrowseLoadState,
         loadingTitle: String? = "Loading…",
         errorTitle: String,
         minHeight: CGFloat? = 360,
         onRetry: (() -> Void)? = nil,
         @ViewBuilder content: @escaping () -> Content) {
        self.init(state: state,
                  isEmpty: false,
                  errorTitle: errorTitle,
                  minHeight: minHeight,
                  onRetry: onRetry,
                  loading: {
                      BrowseLoadingPlaceholder(title: loadingTitle, minHeight: minHeight)
                  },
                  empty: { EmptyView() },
                  content: content)
    }
}

struct BrowseLoadingPlaceholder: View {
    let title: String?
    let minHeight: CGFloat?

    var body: some View {
        Group {
            if let title {
                ProgressView(title)
            } else {
                ProgressView()
            }
        }
        .controlSize(.large)
        .applyBrowsePlaceholderFrame(minHeight: minHeight)
    }
}

struct BrowseUnavailablePlaceholder: View {
    let title: String
    let systemImage: String
    let description: String
    let minHeight: CGFloat?

    var body: some View {
        ContentUnavailableView(title,
                               systemImage: systemImage,
                               description: Text(description))
            .applyBrowsePlaceholderFrame(minHeight: minHeight)
    }
}

private extension View {
    @ViewBuilder
    func applyBrowsePlaceholderFrame(minHeight: CGFloat?) -> some View {
        if let minHeight {
            frame(maxWidth: .infinity, minHeight: minHeight)
        } else {
            frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
