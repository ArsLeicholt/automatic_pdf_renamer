import Foundation

final class FileMonitor: ObservableObject {
    var onFileProcessed: ((String) -> Void)?
    var onError: ((String) -> Void)?

    private var eventStream: FSEventStreamRef?
    private var folderURL: URL?
    private var namingPattern: NamingPattern?
    private var hasSecurityScopedAccess = false

    private let metadataExtractor: PDFMetadataExtractor
    private let processedTracker: ProcessedFileTracker
    private let processingQueue: OperationQueue

    private let partialExtensions: Set<String> = ["crdownload", "download", "part", "tmp", "filepart"]

    // One processing run per file at a time. Events that arrive meanwhile ask for a single
    // re-run afterwards (useful after "unstable"), instead of a second run racing the first.
    private let inFlightLock = NSLock()
    private var inFlight: [String: Bool] = [:]   // path -> re-run requested

    init(metadataExtractor: PDFMetadataExtractor = PDFMetadataExtractor(),
         processedTracker: ProcessedFileTracker = .shared) {
        self.metadataExtractor = metadataExtractor
        self.processedTracker = processedTracker

        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 3
        queue.qualityOfService = .utility
        queue.name = "FileMonitor.processing"
        self.processingQueue = queue
    }

    func startMonitoring(folderURL: URL, namingPattern: NamingPattern) {
        stopMonitoring()

        self.folderURL = folderURL
        self.namingPattern = namingPattern

        hasSecurityScopedAccess = folderURL.startAccessingSecurityScopedResource()

        processExistingPDFs(in: folderURL)

        var context = FSEventStreamContext()
        context.info = Unmanaged.passUnretained(self).toOpaque()

        let callback: FSEventStreamCallback = { _, clientInfo, numEvents, eventPaths, eventFlags, _ in
            guard let info = clientInfo else { return }
            let monitor = Unmanaged<FileMonitor>.fromOpaque(info).takeUnretainedValue()
            monitor.handleFSEvents(numEvents: numEvents, eventPaths: eventPaths, eventFlags: eventFlags)
        }

        let pathsToWatch = [folderURL.path] as CFArray
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer
        )

        eventStream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            1.0,
            flags
        )

        if let stream = eventStream {
            FSEventStreamSetDispatchQueue(stream, DispatchQueue.global(qos: .utility))
            FSEventStreamStart(stream)
        }
    }

    func stopMonitoring() {
        if let stream = eventStream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            eventStream = nil
        }
        processingQueue.cancelAllOperations()
        inFlightLock.lock()
        inFlight.removeAll()
        inFlightLock.unlock()
        if hasSecurityScopedAccess {
            folderURL?.stopAccessingSecurityScopedResource()
            hasSecurityScopedAccess = false
        }
    }

    deinit { stopMonitoring() }

    private func processExistingPDFs(in folderURL: URL) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
            guard let enumerator = FileManager.default.enumerator(
                at: folderURL,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else {
                DispatchQueue.main.async { self.onError?("Failed to enumerate folder") }
                return
            }

            var queued = 0
            for case let url as URL in enumerator {
                if url.pathExtension.lowercased() != "pdf" { continue }
                if self.partialExtensions.contains(url.pathExtension.lowercased()) { continue }
                if self.processedTracker.hasProcessed(url) { continue }
                queued += 1
                self.enqueue(url)
            }
            if queued > 0 {
                print("Queued \(queued) PDF\(queued == 1 ? "" : "s") in \(folderURL.lastPathComponent)")
            }
        }
    }

    private func handleFSEvents(numEvents: Int,
                                eventPaths: UnsafeMutableRawPointer,
                                eventFlags: UnsafePointer<FSEventStreamEventFlags>) {
        guard numEvents > 0 else { return }

        let pathsPtr = eventPaths.bindMemory(to: UnsafePointer<CChar>.self, capacity: numEvents)
        let pathsBuf = UnsafeBufferPointer(start: pathsPtr, count: numEvents)
        let paths = pathsBuf.map { String(cString: $0) }
        let flagsArr = Array(UnsafeBufferPointer(start: eventFlags, count: numEvents))

        let relevantMask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemCreated |
            kFSEventStreamEventFlagItemRenamed |
            kFSEventStreamEventFlagItemModified
        )

        for (idx, path) in paths.enumerated() {
            guard idx < flagsArr.count else { continue }
            let flag = flagsArr[idx]
            if flag & relevantMask == 0 { continue }

            let url = URL(fileURLWithPath: path)
            let ext = url.pathExtension.lowercased()
            if ext != "pdf" { continue }

            enqueue(url)
        }
    }

    func enqueue(_ url: URL) {
        let key = url.standardizedFileURL.path
        inFlightLock.lock()
        if inFlight[key] != nil {
            inFlight[key] = true
            inFlightLock.unlock()
            return
        }
        inFlight[key] = false
        inFlightLock.unlock()
        processingQueue.addOperation { [weak self] in
            self?.runProcessing(url, key: key)
        }
    }

    private func runProcessing(_ url: URL, key: String) {
        processPDFFile(at: url)
        inFlightLock.lock()
        let rerun = inFlight[key] ?? false
        inFlight[key] = nil
        inFlightLock.unlock()
        if rerun { enqueue(url) }
    }

    private func processPDFFile(at fileURL: URL) {
        guard let pattern = namingPattern else { return }

        let ext = fileURL.pathExtension.lowercased()
        guard ext == "pdf" else { return }
        guard !FileManager.default.isDirectory(at: fileURL) else { return }

        if processedTracker.hasProcessed(fileURL) { return }

        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }

        if hasSibling(matchingExtensions: partialExtensions, near: fileURL) {
            print("Skipping (still downloading): \(fileURL.lastPathComponent)")
            return
        }

        if !waitForStableSize(fileURL) {
            print("Skipping unstable file: \(fileURL.lastPathComponent)")
            return
        }

        do {
            let metadata = try metadataExtractor.extractMetadata(from: fileURL)
            let baseName = pattern.generateFileName(from: metadata)
            let directory = fileURL.deletingLastPathComponent()
            let resolvedName = uniqueName(for: baseName, in: directory, currentName: fileURL.lastPathComponent)
            let newFileURL = directory.appendingPathComponent(resolvedName)

            if newFileURL.standardizedFileURL == fileURL.standardizedFileURL {
                processedTracker.markProcessed(fileURL)
                print("Already correctly named: \(fileURL.lastPathComponent)")
                return
            }

            try FileManager.default.moveItem(at: fileURL, to: newFileURL)
            processedTracker.markProcessed(newFileURL)
            self.onFileProcessed?(resolvedName)
        } catch {
            self.onError?("Failed to process \(fileURL.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private func waitForStableSize(_ url: URL, attempts: Int = 4, delay: TimeInterval = 0.5) -> Bool {
        var lastSize: Int64 = -1
        for i in 0..<attempts {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = (attrs[.size] as? NSNumber)?.int64Value else {
                return false
            }
            if size > 0 && size == lastSize { return true }
            lastSize = size
            if i < attempts - 1 { Thread.sleep(forTimeInterval: delay) }
        }
        // Still changing (or empty) after all attempts: not stable. The file's next FSEvent,
        // or the scan at the next launch, retries it.
        return false
    }

    private func hasSibling(matchingExtensions exts: Set<String>, near url: URL) -> Bool {
        let base = (url.lastPathComponent as NSString).deletingPathExtension
        let directory = url.deletingLastPathComponent()
        for ext in exts {
            let candidate = directory.appendingPathComponent("\(base).\(ext)")
            if FileManager.default.fileExists(atPath: candidate.path) { return true }
            let candidate2 = directory.appendingPathComponent("\(url.lastPathComponent).\(ext)")
            if FileManager.default.fileExists(atPath: candidate2.path) { return true }
        }
        return false
    }

    private func uniqueName(for desiredName: String, in directory: URL, currentName: String) -> String {
        if !FileManager.default.fileExists(atPath: directory.appendingPathComponent(desiredName).path) {
            return desiredName
        }
        if desiredName == currentName {
            return desiredName
        }
        let stem = (desiredName as NSString).deletingPathExtension
        let ext = (desiredName as NSString).pathExtension
        var index = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem)_\(index)" : "\(stem)_\(index).\(ext)"
            if candidate == currentName { return candidate }
            if !FileManager.default.fileExists(atPath: directory.appendingPathComponent(candidate).path) {
                return candidate
            }
            index += 1
            if index > 999 { return candidate }
        }
    }
}

private extension FileManager {
    func isDirectory(at url: URL) -> Bool {
        var isDir: ObjCBool = false
        let exists = fileExists(atPath: url.path, isDirectory: &isDir)
        return exists && isDir.boolValue
    }
}
