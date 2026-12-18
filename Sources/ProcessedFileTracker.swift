import Foundation

final class ProcessedFileTracker {
    private let userDefaultsKey = "ProcessedFileIdentifiers"
    private let maxEntries = 5000
    private let queue = DispatchQueue(label: "ProcessedFileTracker.serial")
    private var identifiers: Set<String>

    init() {
        let saved = UserDefaults.standard.array(forKey: userDefaultsKey) as? [String] ?? []
        self.identifiers = Set(saved)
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
            identifiers.insert(id)
            if identifiers.count > maxEntries {
                identifiers = Set(identifiers.suffix(maxEntries))
            }
            UserDefaults.standard.set(Array(identifiers), forKey: userDefaultsKey)
        }
    }
}
