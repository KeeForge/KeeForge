import Foundation

/// Display orders already worked out under one content revision and sort,
/// keyed by the listed IDs in source order, so a redraw reuses an order
/// instead of sorting the list again. Holds IDs and positions only.
struct SortedOrderCache {
    struct Generation: Equatable {
        let contentRevision: Int
        let sortOrder: DatabaseViewModel.SortOrder
        let ascending: Bool
    }

    /// Search typing lists new IDs on each keystroke without a new revision.
    static let capacity = 32

    private var generation: Generation?
    private var orders: [[UUID]: [Int]] = [:]

    var count: Int {
        orders.count
    }

    /// The items in display order; `areInIncreasingOrder` runs only on a miss.
    mutating func sorted<Item: Identifiable>(
        _ items: [Item],
        generation current: Generation,
        by areInIncreasingOrder: (Item, Item) -> Bool
    ) -> [Item] where Item.ID == UUID {
        guard items.count > 1 else { return items }
        if generation != current {
            orders.removeAll()
            generation = current
        }
        let ids = items.map(\.id)
        if let order = orders[ids] {
            return order.map { items[$0] }
        }
        let order = items.indices.sorted { areInIncreasingOrder(items[$0], items[$1]) }
        if orders.count >= Self.capacity { orders.removeAll() }
        orders[ids] = order
        return order.map { items[$0] }
    }

    mutating func removeAll() {
        orders.removeAll()
        generation = nil
    }
}

/// Each listed entry's password rating under one content revision, so a
/// redraw neither decrypts nor rates the password again. Holds levels only,
/// never a password.
struct PasswordStrengthCache {
    private var contentRevision: Int?
    private var levels: [UUID: PasswordStrengthEstimate.Level?] = [:]

    var count: Int {
        levels.count
    }

    /// `rate` runs only on a miss; a nil rating is remembered too.
    mutating func level(
        for entryID: UUID,
        contentRevision current: Int,
        rate: () -> PasswordStrengthEstimate.Level?
    ) -> PasswordStrengthEstimate.Level? {
        if contentRevision != current {
            levels.removeAll()
            contentRevision = current
        }
        if let cached = levels[entryID] {
            return cached
        }
        let level = rate()
        levels[entryID] = level
        return level
    }

    mutating func removeAll() {
        levels.removeAll()
        contentRevision = nil
    }
}

/// Custom icons from `Meta/CustomIcons`, decoded once per icon UUID until
/// the image data under that UUID changes or the session locks. The view
/// layer supplies the decoder, so this stays free of UIKit and AppKit.
@MainActor
final class CustomIconDecodeCache {
    private struct Decoded {
        let data: Data
        let image: AnyObject?
    }

    private var decoded: [UUID: Decoded] = [:]

    var count: Int {
        decoded.count
    }

    /// Nil when the data does not decode; that result is remembered too.
    func image<Image: AnyObject>(for uuid: UUID, data: Data, decode: (Data) -> Image?) -> Image? {
        if let cached = decoded[uuid], cached.data == data {
            return cached.image as? Image
        }
        let image = decode(data)
        decoded[uuid] = Decoded(data: data, image: image)
        return image
    }

    func removeAll() {
        decoded.removeAll()
    }
}
