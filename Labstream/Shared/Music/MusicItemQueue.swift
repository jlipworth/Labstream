import AVFoundation

/// The music player's items: the current song and, near its end, the prepared next one.
///
/// `AVQueuePlayer` buffers the second item and moves on to it by itself. Any other end of
/// an item must leave it parked, because repeat one and the end of the queue both reuse
/// it. So `actionAtItemEnd` is `.advance` only while a next item is prepared.
@MainActor
final class MusicItemQueue {
    let player: AVQueuePlayer
    /// The item of the song the controller calls current. It stays the previous song's item
    /// from the moment the player moves on until the controller catches up.
    private(set) var current: AVPlayerItem?
    private(set) var next: AVPlayerItem?

    init(player: AVQueuePlayer = AVQueuePlayer()) {
        self.player = player
        player.actionAtItemEnd = .pause
    }

    /// True once the player has started the prepared item on its own.
    var hasMovedOn: Bool {
        guard let next else { return false }
        return player.currentItem === next
    }

    /// The prepared item, unless it failed or the player already dropped it.
    var usableNext: AVPlayerItem? {
        guard let next, next.status != .failed, player.items().contains(next) else { return nil }
        return next
    }

    func load(_ item: AVPlayerItem) {
        clear()
        player.insert(item, after: nil)
        current = item
    }

    func prepare(_ item: AVPlayerItem) {
        discardNext()
        guard let current, player.currentItem === current,
              player.canInsert(item, after: current) else { return }
        player.insert(item, after: current)
        next = item
        player.actionAtItemEnd = .advance
    }

    /// Removing an item cancels its loading.
    func discardNext() {
        player.actionAtItemEnd = .pause
        guard let next else { return }
        self.next = nil
        player.remove(next)
    }

    /// Make the prepared item current. The player may be moving on at this very moment, so
    /// this names the item to remove. `advanceToNextItem()` could skip a song.
    func promoteNext() {
        guard let next else { return }
        if let current, player.items().contains(current) { player.remove(current) }
        player.actionAtItemEnd = .pause
        current = next
        self.next = nil
    }

    func clear() {
        player.actionAtItemEnd = .pause
        player.removeAllItems()
        current = nil
        next = nil
    }
}
