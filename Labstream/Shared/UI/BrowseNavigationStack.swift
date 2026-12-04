import PMSKit
import SwiftUI

/// The session-scoped stack boundary shared by every native shell.
///
/// Shells retain their native layout and choose their own root content. This helper centralizes
/// only the invariants that were repeated for every online destination: exact-session identity and
/// the context-menu push action.
struct BrowseNavigationStack<Content: View>: View {
  @Binding private var path: NavigationPath
  private let sessionKey: String
  private let onPush: @MainActor (MediaItem) -> Void
  private let content: Content

  init(
    path: Binding<NavigationPath>,
    sessionKey: String,
    onPush: @escaping @MainActor (MediaItem) -> Void,
    @ViewBuilder content: () -> Content
  ) {
    _path = path
    self.sessionKey = sessionKey
    self.onPush = onPush
    self.content = content()
  }

  var body: some View {
    NavigationStack(path: $path) {
      content
    }
    .environment(\.pushMediaItem, onPush)
    .environment(\.replaceTopMediaItem, replaceTop)
    .id(sessionKey)
  }

  /// Swap the top destination for `item` (episode Previous/Next) so stepping through a season
  /// does not grow the Back stack one page per episode. An empty path simply pushes.
  private var replaceTop: @MainActor (MediaItem) -> Void {
    let path = $path
    return { item in
      var updated = path.wrappedValue
      if !updated.isEmpty { updated.removeLast() }
      updated.append(item)
      path.wrappedValue = updated
    }
  }
}
