import Foundation
import WithinCore

struct ModelProgress: Sendable { let completedBytes: Int64; let totalBytes: Int64; let file: Int; let count: Int }

actor ModelStore {
    let manifest: ModelManifest
    let base: URL
    var directory: URL { base.appendingPathComponent("Models/parakeet-tdt-0.6b-v3-coreml", isDirectory: true) }
    private var stagingDirectory: URL { base.appendingPathComponent("Model Downloads/\(manifest.revision)", isDirectory: true) }
    init(manifest: ModelManifest, base: URL) { self.manifest = manifest; self.base = base }

    func isInstalled() -> Bool { FileManager.default.fileExists(atPath: directory.path) }
    func verify() throws { try ModelIntegrity.verify(manifest, at: directory) }

    /// Downloads every pinned manifest file with HTTP Range resume and transient retries, verifies each file's SHA-256
    /// once, moves the staged model atomically into place, and returns a verified proof so the first load avoids a
    /// redundant full re-hash. Explicit cancellation removes staging; network errors keep partial files for resume.
    @discardableResult
    func install(progress: @Sendable @escaping (ModelProgress) -> Void) async throws -> VerifiedModelProof {
        try manifest.validate()
        let fm = FileManager.default
        // Check before downloading so we never transfer 632 MB into an already-installed folder.
        guard !fm.fileExists(atPath: directory.path) else { throw ModelStoreError.alreadyInstalled }
        try fm.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let available = try? base.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           available > 0, available < manifest.totalBytes + 200_000_000 {
            throw ModelStoreError.insufficientSpace
        }
        let staging = stagingDirectory
        try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var removeStaging = false
        defer { if removeStaging { try? fm.removeItem(at: staging) } }
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil; config.httpCookieStorage = nil; config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 120; config.timeoutIntervalForResource = 3600
        var complete: Int64 = 0
        do {
            for (index, file) in manifest.files.enumerated() {
                try Task.checkCancellation()
                let target = staging.appendingPathComponent(file.path)
                // Skip files already downloaded & verified during an earlier interrupted attempt.
                if fm.fileExists(atPath: target.path),
                   let existingSize = try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                   Int64(existingSize) == file.size,
                   (try? ModelIntegrity.hash(target)) == file.sha256 {
                    complete += file.size
                    progress(.init(completedBytes: complete, totalBytes: manifest.totalBytes, file: index + 1, count: manifest.files.count))
                    continue
                }
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                let part = target.appendingPathExtension("withinpart")
                let endpoint = "https://huggingface.co/\(manifest.repository)/resolve/\(manifest.revision)/\(file.path)"
                guard let url = URL(string: endpoint) else { throw IntegrityError.invalidManifest }
                try await downloadFileWithRetry(file: file, url: url, part: part, target: target, config: config,
                                                priorCompleted: complete, fileIndex: index + 1, progress: progress)
                complete += file.size
                progress(.init(completedBytes: complete, totalBytes: manifest.totalBytes, file: index + 1, count: manifest.files.count))
            }
            // Remove any leftover partial markers before verifying directory structure.
            try removePartialMarkers(in: staging)
            try Task.checkCancellation()
            // Each file was already SHA-256 verified as it finished; verify structure and sizes via snapshot.
            _ = try ModelIntegrity.snapshotProof(manifest, at: staging)
            try fm.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard !fm.fileExists(atPath: directory.path) else { throw ModelStoreError.alreadyInstalled }
            try fm.moveItem(at: staging, to: directory)
            let proof = try ModelIntegrity.snapshotProof(manifest, at: directory)
            progress(.init(completedBytes: complete, totalBytes: manifest.totalBytes, file: manifest.files.count, count: manifest.files.count))
            return proof
        } catch is CancellationError {
            removeStaging = true
            throw CancellationError()
        } catch let error as IntegrityError {
            removeStaging = true
            throw error
        }
    }

    private func downloadFileWithRetry(file: ModelManifest.Artifact, url: URL, part: URL, target: URL,
                                       config: URLSessionConfiguration, priorCompleted: Int64, fileIndex: Int,
                                       progress: @Sendable @escaping (ModelProgress) -> Void) async throws {
        let fm = FileManager.default
        let maxAttempts = 3
        var lastError: Error = ModelStoreError.download
        for attempt in 1...maxAttempts {
            try Task.checkCancellation()
            let existingBytes: Int64
            if fm.fileExists(atPath: part.path),
               let size = try? part.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               Int64(size) > 0, Int64(size) < file.size {
                existingBytes = Int64(size)
            } else {
                try? fm.removeItem(at: part)
                existingBytes = 0
            }
            progress(.init(completedBytes: priorCompleted + existingBytes, totalBytes: manifest.totalBytes, file: fileIndex, count: manifest.files.count))
            var request = URLRequest(url: url)
            request.setValue("Within/0.1", forHTTPHeaderField: "User-Agent")
            if existingBytes > 0 { request.setValue("bytes=\(existingBytes)-", forHTTPHeaderField: "Range") }
            let incoming = part.deletingLastPathComponent().appendingPathComponent(".incoming-\(UUID().uuidString)")
            let remainingBudget = file.size - existingBytes
            let boundary = ModelDownloadBoundary(destination: incoming, maximumBytes: existingBytes > 0 ? file.size : remainingBudget) { written in
                let totalForFile = min(file.size, existingBytes + written)
                progress(.init(completedBytes: priorCompleted + totalForFile, totalBytes: self.manifest.totalBytes, file: fileIndex, count: self.manifest.files.count))
            }
            let session = URLSession(configuration: config, delegate: boundary, delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            do {
                let (temporary, response) = try await boundary.download(request, using: session)
                defer { try? fm.removeItem(at: temporary) }
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse,
                      let finalURL = http.url, NetworkBoundary.permitsModelDownload(finalURL) else {
                    throw ModelStoreError.download
                }
                if http.statusCode == 206, existingBytes > 0 {
                    // Append the resumed chunk onto the existing partial file.
                    let writer = try FileHandle(forWritingTo: part)
                    defer { try? writer.close() }
                    try writer.seekToEnd()
                    let reader = try FileHandle(forReadingFrom: temporary)
                    defer { try? reader.close() }
                    while let chunk = try reader.read(upToCount: 1_048_576), !chunk.isEmpty {
                        try Task.checkCancellation()
                        try writer.write(contentsOf: chunk)
                    }
                } else if http.statusCode == 200 {
                    try? fm.removeItem(at: part)
                    try fm.moveItem(at: temporary, to: part)
                } else {
                    throw ModelStoreError.download
                }
                let finalSize = try part.resourceValues(forKeys: [.fileSizeKey]).fileSize
                guard Int64(finalSize ?? -1) == file.size else {
                    try? fm.removeItem(at: part)
                    throw IntegrityError.wrongSize
                }
                guard try ModelIntegrity.hash(part) == file.sha256 else {
                    try? fm.removeItem(at: part)
                    throw IntegrityError.wrongHash
                }
                try? fm.removeItem(at: target)
                try fm.moveItem(at: part, to: target)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as IntegrityError {
                throw error
            } catch {
                lastError = error
                if attempt < maxAttempts {
                    try? await Task.sleep(for: .seconds(attempt))
                }
            }
        }
        throw lastError
    }

    private func removePartialMarkers(in staging: URL) throws {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: staging, includingPropertiesForKeys: nil) else { return }
        for case let url as URL in enumerator {
            if url.pathExtension == "withinpart" || url.lastPathComponent.hasPrefix(".incoming-") {
                try? fm.removeItem(at: url)
            }
        }
    }

    func remove() throws {
        if isInstalled() { try FileManager.default.removeItem(at: directory) }
        try? FileManager.default.removeItem(at: stagingDirectory)
    }

    /// Removes stale download folders from older revisions while keeping an in-progress download for the current
    /// pinned revision so retrying after a relaunch resumes instead of re-downloading 632 MB.
    func cleanInterruptedDownloads() throws {
        let fm = FileManager.default
        let parent = base.appendingPathComponent("Model Downloads", isDirectory: true)
        guard fm.fileExists(atPath: parent.path),
              let children = try? fm.contentsOfDirectory(atPath: parent.path) else { return }
        for child in children where child != manifest.revision {
            try? fm.removeItem(at: parent.appendingPathComponent(child))
        }
    }
}

enum ModelStoreError: Error { case download, alreadyInstalled, insufficientSpace }

/// A delegate-driven transfer is intentional: Foundation's async convenience
/// download path does not consistently forward progress to the session delegate.
/// The lock protects only task/continuation/progress metadata, never audio.
final class ModelDownloadBoundary: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let maximumBytes: Int64
    private let progress: @Sendable (Int64) -> Void
    private let lock = NSLock()
    private var lastReportedBytes: Int64 = 0
    private var canceled = false
    private var transfer: URLSessionDownloadTask?
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?

    init(destination: URL, maximumBytes: Int64, progress: @Sendable @escaping (Int64) -> Void) {
        self.destination = destination; self.maximumBytes = maximumBytes; self.progress = progress
    }
    func download(_ request: URLRequest, using session: URLSession) async throws -> (URL, URLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if canceled {
                    lock.unlock(); continuation.resume(throwing: CancellationError()); return
                }
                self.continuation = continuation
                let task = session.downloadTask(with: request)
                transfer = task
                lock.unlock()
                task.resume()
            }
        } onCancel: { self.cancel() }
    }
    private func cancel() {
        lock.lock(); canceled = true; let task = transfer; lock.unlock()
        task?.cancel()
        complete(.failure(CancellationError()))
    }
    private func complete(_ result: Result<(URL, URLResponse), Error>) {
        lock.lock()
        let waiting = continuation; continuation = nil
        let shouldCancel = canceled
        lock.unlock()
        if shouldCancel { waiting?.resume(throwing: CancellationError()) }
        else { waiting?.resume(with: result) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(NetworkBoundary.permitsModelDownload) == true ? request : nil)
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > maximumBytes || totalBytesExpectedToWrite > maximumBytes {
            downloadTask.cancel(); complete(.failure(IntegrityError.wrongSize)); return
        }
        lock.lock()
        let report = totalBytesWritten == maximumBytes || totalBytesWritten - lastReportedBytes >= 1_048_576
        if report { lastReportedBytes = totalBytesWritten }
        lock.unlock()
        if report { progress(totalBytesWritten) }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        lock.lock(); let shouldCancel = canceled; lock.unlock()
        guard !shouldCancel, let response = downloadTask.response else { complete(.failure(CancellationError())); return }
        do {
            // URLSession owns and deletes `location` after this callback returns.
            // Move it into our staging area before resuming the awaiting actor.
            try FileManager.default.moveItem(at: location, to: destination)
            complete(.success((destination, response)))
        } catch { complete(.failure(ModelStoreError.download)) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        complete(.failure(error ?? ModelStoreError.download))
    }
}
