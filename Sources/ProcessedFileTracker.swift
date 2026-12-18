import Foundation

final class ProcessedFileTracker {
    /// One tracker for the whole app: every instance writes its full list to the same
    /// defaults key, so separate instances per folder would overwrite each other's entries.
    static let shared = ProcessedFileTracker()

    private let userDefaultsKey = "ProcessedFileIdentifiers"
    private let maxEntries: Int
    private let queue = DispatchQueue(label: "ProcessedFileTracker.serial")
    // `order` keeps insertion order (oldest first) so eviction drops the oldest entries;
    // `identifiers` is the same content as a set for fast look-up.
    private var order: [String]
    private var identifiers: Set<String>

    init(maxEntries: Int = 5000) {
        self.maxEntries = maxEntries
        let saved = UserDefaults.standard.array(forKey: userDefaultsKey) as? [String] ?? []
        var seen = Set<String>()
        self.order = saved.filter { seen.insert($0).inserted }
        self.identifiers = seen
    }

    static func identifier(for url: URL) -> String? {
        let keys: Set<URLResourceKey> = [.volumeIdentifierKey, .fileResourceIdentifierKey]
        guard let values = try? url.resourceValues(forKeys: keys),
              let volume = values.volumeIdentifier,
              let fileID = values.fileResourceIdentifier else {
            return nil
        }
        return "\(String(describing: volume))::\(String(describing: fileID))"
    }

    func hasProcessed(_ url: URL) -> Bool {
        guard let id = Self.identifier(for: url) else { return false }
        return queue.sync { identifiers.contains(id) }
    }

    func markProcessed(_ url: URL) {
        guard let id = Self.identifier(for: url) else { return }
        queue.sync {
            guard identifiers.insert(id).inserted else { return }
            order.append(id)
            if order.count > maxEntries {
                let overflow = order.count - maxEntries
                for old in order.prefix(overflow) { identifiers.remove(old) }
                order.removeFirst(overflow)
            }
            UserDefaults.standard.set(order, forKey: userDefaultsKey)
        }
    }
}
