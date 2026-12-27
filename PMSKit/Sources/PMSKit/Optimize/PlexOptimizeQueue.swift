import Foundation

/// The type-42 queue as the prep poller, Retry and hand-off read it: is the row's own job, found by
/// its exact title, there, and how far along is it?
///
/// Absence lets the poller create a job, so it needs proof. PMS leaves `Item` out of an empty queue
/// and answers `{"MediaContainer":{"size":0}}`. A missing list with any other size is not proof,
/// and decoding throws.
public struct PlexOptimizeQueue: Decodable, Sendable {
    public struct Item: Decodable, Sendable {
        public let id: Int?
        public let title: String?
        public let status: Status?
        enum CodingKeys: String, CodingKey { case id; case title; case status = "Status" }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // The queue item id names the render's `Plex Versions/<label> <id>` folder. Decode it
            // leniently (number or numeric string) so an unexpected shape never fails the lookup.
            if let number = try? container.decodeIfPresent(Int.self, forKey: .id) {
                id = number
            } else if let text = try? container.decodeIfPresent(String.self, forKey: .id) {
                id = Int(text)
            } else {
                id = nil
            }
            title = try container.decodeIfPresent(String.self, forKey: .title)
            status = try container.decodeIfPresent(Status.self, forKey: .status)
        }
    }

    public struct Status: Decodable, Sendable {
        public let itemsSuccessfulCount: Int?
        public let itemsFailedCount: Int?
        public let state: String?
        /// Why Plex refused the request itself, such as `invalidPath`. Absent when a conversion failed.
        public let failureCode: String?
        public var outcome: PlexOptimizeCompletionPolicy.Outcome {
            PlexOptimizeCompletionPolicy.outcome(
                state: state, successfulCount: itemsSuccessfulCount, failedCount: itemsFailedCount)
        }
    }

    public let items: [Item]

    private enum RootKeys: String, CodingKey { case mediaContainer = "MediaContainer" }
    private enum ContainerKeys: String, CodingKey { case item = "Item", size }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: RootKeys.self)
            .nestedContainer(keyedBy: ContainerKeys.self, forKey: .mediaContainer)
        if !container.contains(.item), try container.decode(Int.self, forKey: .size) == 0 {
            items = []
        } else {
            items = try container.decode([Item].self, forKey: .item)
        }
    }

    public func item(titled queueTitle: String) -> Item? {
        items.last { $0.title == queueTitle }
    }

    /// The same item as `PlexPrepJobPolicy` sees it.
    public func job(titled queueTitle: String) -> PlexPrepJobPolicy.Job {
        guard let item = item(titled: queueTitle) else { return .absent }
        return .init(itemID: item.id, state: item.status?.state,
                     successfulCount: item.status?.itemsSuccessfulCount,
                     failedCount: item.status?.itemsFailedCount)
    }
}
