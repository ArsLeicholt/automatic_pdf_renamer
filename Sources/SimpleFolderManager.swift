import Foundation

struct SimpleMonitoredFolder {
    let id: UUID
    let url: URL
    var namingPattern: NamingPattern
    var processedCount: Int = 0
    var isActive: Bool = true

    init(id: UUID = UUID(), url: URL, namingPattern: NamingPattern, processedCount: Int = 0, isActive: Bool = true) {
        self.id = id
        self.url = url
        self.namingPattern = namingPattern
        self.processedCount = processedCount
        self.isActive = isActive
    }
}

private struct PersistedMonitoredFolder: Codable {
    let id: UUID
    let bookmarkData: Data
    var namingPattern: NamingPattern
    var processedCount: Int
    var isActive: Bool
}

private struct LegacyPersistedMonitoredFolder: Codable {
    let id: UUID
    let url: URL
    var namingPattern: NamingPattern
    var processedCount: Int
    var isActive: Bool
}

class SimpleFolderManager {
    var monitoredFolders: [SimpleMonitoredFolder] = []
    var isMonitoring: Bool = false
    var totalProcessedFiles: Int = 0
    var lastStatusMessage: String?
    
    private var fileMonitors: [UUID: FileMonitor] = [:]
    private let userDefaultsKey = "MonitoredFolders"
    private let hasInitializedKey = "HasInitializedDefaults"

    init() {
        loadSavedFolders()
    }
    
    func addFolder(url: URL, pattern: NamingPattern) {
        let folder = SimpleMonitoredFolder(url: url, namingPattern: pattern)
        monitoredFolders.append(folder)
        startMonitoring(folder: folder)
        updateMonitoringStatus()
        saveFolders()
    }
    
    func removeFolder(_ folder: SimpleMonitoredFolder) {
        if let monitor = fileMonitors[folder.id] {
            monitor.stopMonitoring()
            fileMonitors.removeValue(forKey: folder.id)
        }
        
        monitoredFolders.removeAll { $0.id == folder.id }
        updateMonitoringStatus()
        saveFolders()
    }
    
    func updatePattern(for folderId: UUID, to pattern: NamingPattern) {
        guard let index = monitoredFolders.firstIndex(where: { $0.id == folderId }) else { return }
        guard monitoredFolders[index].namingPattern != pattern else { return }

        monitoredFolders[index].namingPattern = pattern
        if let monitor = fileMonitors[folderId] {
            monitor.stopMonitoring()
            fileMonitors.removeValue(forKey: folderId)
        }
        startMonitoring(folder: monitoredFolders[index])
        saveFolders()
    }

    private func startMonitoring(folder: SimpleMonitoredFolder) {
        let monitor = FileMonitor()
        fileMonitors[folder.id] = monitor
        
        monitor.onFileProcessed = { fileName in
            DispatchQueue.main.async {
                self.handleFileProcessed(folderId: folder.id, fileName: fileName)
            }
        }
        
        monitor.onError = { error in
            DispatchQueue.main.async {
                self.lastStatusMessage = error
            }
        }
        
        monitor.startMonitoring(folderURL: folder.url, namingPattern: folder.namingPattern)
    }

    private func stopMonitoring(folderId: UUID) {
        guard let monitor = fileMonitors[folderId] else { return }
        monitor.stopMonitoring()
        fileMonitors.removeValue(forKey: folderId)
    }
    
    private func handleFileProcessed(folderId: UUID, fileName: String) {
        if let index = monitoredFolders.firstIndex(where: { $0.id == folderId }) {
            monitoredFolders[index].processedCount += 1
            totalProcessedFiles += 1
            lastStatusMessage = "Processed: \(fileName)"
        }
    }
    
    private func updateMonitoringStatus() {
        isMonitoring = !fileMonitors.isEmpty
    }
    
    private func saveFolders() {
        let persistedFolders: [PersistedMonitoredFolder] = monitoredFolders.compactMap { folder in
            do {
                let bookmarkData = try folder.url.bookmarkData(
                    options: .withSecurityScope,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
                return PersistedMonitoredFolder(
                    id: folder.id,
                    bookmarkData: bookmarkData,
                    namingPattern: folder.namingPattern,
                    processedCount: folder.processedCount,
                    isActive: folder.isActive
                )
            } catch {
                print("Failed to bookmark \(folder.url.path): \(error)")
                return nil
            }
        }

        do {
            let data = try JSONEncoder().encode(persistedFolders)
            UserDefaults.standard.set(data, forKey: userDefaultsKey)
            UserDefaults.standard.set(true, forKey: hasInitializedKey)
        } catch {
            print("Failed to encode monitored folders: \(error)")
        }
    }
    
    private func loadSavedFolders() {
        let hasInitialized = UserDefaults.standard.bool(forKey: hasInitializedKey)

        guard let data = UserDefaults.standard.data(forKey: userDefaultsKey) else {
            if !hasInitialized {
                seedDefaultDownloadsFolder()
            }
            updateMonitoringStatus()
            return
        }

        do {
            let savedFolders = try decodeSavedFolders(from: data)
            monitoredFolders = savedFolders

            for folder in monitoredFolders {
                startMonitoring(folder: folder)
            }

            // Only seed Downloads on the very first launch (when no save has ever happened).
            // After that, an empty list means the user removed everything — respect that.
            if !hasInitialized && monitoredFolders.isEmpty {
                seedDefaultDownloadsFolder()
            }

            updateMonitoringStatus()
        } catch {
            print("Failed to load monitored folders: \(error)")
            if !hasInitialized {
                seedDefaultDownloadsFolder()
            }
        }
    }

    private func decodeSavedFolders(from data: Data) throws -> [SimpleMonitoredFolder] {
        if let persistedFolders = try? JSONDecoder().decode([PersistedMonitoredFolder].self, from: data) {
            return persistedFolders.compactMap(resolvePersistedFolder)
        }
        
        let legacyFolders = try JSONDecoder().decode([LegacyPersistedMonitoredFolder].self, from: data)
        return legacyFolders.map {
            SimpleMonitoredFolder(
                id: $0.id,
                url: $0.url,
                namingPattern: $0.namingPattern,
                processedCount: $0.processedCount,
                isActive: $0.isActive
            )
        }
    }

    private func resolvePersistedFolder(_ folder: PersistedMonitoredFolder) -> SimpleMonitoredFolder? {
        do {
            var isStale = false
            let resolvedURL = try URL(
                resolvingBookmarkData: folder.bookmarkData,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            
            if isStale {
                // Refresh stale bookmarks on the next save cycle.
                DispatchQueue.main.async {
                    self.saveFolders()
                }
            }
            
            return SimpleMonitoredFolder(
                id: folder.id,
                url: resolvedURL,
                namingPattern: folder.namingPattern,
                processedCount: folder.processedCount,
                isActive: folder.isActive
            )
        } catch {
            print("Failed to resolve saved folder bookmark: \(error)")
            return nil
        }
    }

    private func seedDefaultDownloadsFolder() {
        let downloadsURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)

        if monitoredFolders.contains(where: { $0.url.standardizedFileURL == downloadsURL.standardizedFileURL }) {
            return
        }

        let downloadsFolder = SimpleMonitoredFolder(url: downloadsURL, namingPattern: .authorTitleJournalYear)
        monitoredFolders.append(downloadsFolder)
        startMonitoring(folder: downloadsFolder)
        saveFolders()
    }
}
