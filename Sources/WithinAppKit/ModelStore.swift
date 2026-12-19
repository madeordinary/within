import Foundation
import WithinCore

public struct ModelProgress: Sendable {
    public let completedBytes: Int64
    public let totalBytes: Int64
    public let file: Int
    public let count: Int
    public init(completedBytes: Int64, totalBytes: Int64, file: Int, count: Int) {
        self.completedBytes = completedBytes; self.totalBytes = totalBytes; self.file = file; self.count = count
    }
}

public actor ModelStore {
    public let manifest: ModelManifest
    public let base: URL
    public var directory: URL { base.appendingPathComponent("Models/parakeet-tdt-0.6b-v3-coreml", isDirectory: true) }
    private var stagingDirectory: URL { base.appendingPathComponent("Model Downloads/\(manifest.revision)", isDirectory: true) }
    public init(manifest: ModelManifest, base: URL) { self.manifest = manifest; self.base = base }

    public func isInstalled() -> Bool { FileManager.default.fileExists(atPath: directory.path) }
    public func verify() throws { try ModelIntegrity.verify(manifest, at: directory) }

    /// Downloads every pinned manifest file with HTTP Range resume and transient retries, verifies each file's SHA-256
    /// once, moves the staged model atomically into place, and returns a verified proof so the first load avoids a
    /// redundant full re-hash. Explicit cancellation removes staging; network errors keep partial files for resume.
    @discardableResult
    public func install(progress: @Sendable @escaping (ModelProgress) -> Void) async throws -> VerifiedModelProof {
        try manifest.validate()
        let fm = FileManager.default
        // Check before downloading so we never transfer 632 MB into an already-installed folder.
        if fm.fileExists(atPath: directory.path) {
            try? fm.removeItem(at: stagingDirectory)
            throw ModelStoreError.alreadyInstalled
        }
        try fm.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staging = stagingDirectory
        try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Compute remaining bytes from any already-staged artifacts so resuming doesn't demand double disk space.
        let alreadyStagedBytes: Int64 = manifest.files.reduce(0) { total, file in
            let target = staging.appendingPathComponent(file.path)
            let part = target.appendingPathExtension("withinpart")
            if let size = try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(size) == file.size {
                return total + file.size
            }
            if let size = try? part.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(size) > 0, Int64(size) < file.size {
                return total + Int64(size)
            }
            return total
        }
        let remainingRequired = max(0, manifest.totalBytes - alreadyStagedBytes)
        if let available = try? base.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           available > 0, available < remainingRequired + 200_000_000 {
            throw ModelStoreError.insufficientSpace
        }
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
            try fm.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: directory.path) {
                removeStaging = true
                throw ModelStoreError.alreadyInstalled
            }
            try fm.moveItem(at: staging, to: directory)
            // Certify the exact installed tree atomically under one SHA-256 snapshot; roll back on any error or cancel
            // so unverified bytes are never trusted and cancellation can never strand a half-verified install.
            let installedDirectory = directory
            let manifestCopy = manifest
            let proof: VerifiedModelProof
            do {
                proof = try await Task.detached(priority: .userInitiated) {
                    try ModelIntegrity.verifyOffActor(manifestCopy, at: installedDirectory)
                }.value
                try Task.checkCancellation()
            } catch {
                try? fm.removeItem(at: installedDirectory)
                throw error
            }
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
            // Stream directly into the `.withinpart` file so interrupted transfers preserve partial bytes for Range resume.
            let boundary = ModelDownloadBoundary(partFile: part, existingBytes: existingBytes, expectedTotalBytes: file.size) { written in
                progress(.init(completedBytes: priorCompleted + min(file.size, written), totalBytes: self.manifest.totalBytes, file: fileIndex, count: self.manifest.files.count))
            }
            let session = URLSession(configuration: config, delegate: boundary, delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            do {
                let response = try await boundary.download(request, using: session)
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse,
                      let finalURL = http.url, NetworkBoundary.permitsModelDownload(finalURL),
                      http.statusCode == 200 || (http.statusCode == 206 && existingBytes > 0) else {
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

    public func hasPartialDownload() -> Bool {
        guard !isInstalled() else { return false }
        let fm = FileManager.default
        guard fm.fileExists(atPath: stagingDirectory.path),
              let contents = try? fm.contentsOfDirectory(atPath: stagingDirectory.path) else { return false }
        return !contents.isEmpty
    }

    public func clearPartialDownload() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: stagingDirectory.path) {
            try fm.removeItem(at: stagingDirectory)
        }
    }

    public func remove() throws {
        if isInstalled() { try FileManager.default.removeItem(at: directory) }
        try? FileManager.default.removeItem(at: stagingDirectory)
    }

    /// Removes stale download folders from older revisions while keeping an in-progress download for the current
    /// pinned revision so retrying after a relaunch resumes instead of re-downloading 632 MB.
    public func cleanInterruptedDownloads() throws {
        let fm = FileManager.default
        let parent = base.appendingPathComponent("Model Downloads", isDirectory: true)
        guard fm.fileExists(atPath: parent.path),
              let children = try? fm.contentsOfDirectory(atPath: parent.path) else { return }
        for child in children where child != manifest.revision {
            try? fm.removeItem(at: parent.appendingPathComponent(child))
        }
    }
}

public enum ModelStoreError: Error { case download, alreadyInstalled, insufficientSpace }

/// A delegate-driven streaming transfer writes validated chunks directly into the `.withinpart` file so
/// mid-file interruptions preserve bytes on disk for true HTTP Range resume, while enforcing redirect host
/// boundaries, Content-Range verification, and strict total-byte caps.
public final class ModelDownloadBoundary: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let partFile: URL
    private let existingBytes: Int64
    private let expectedTotalBytes: Int64
    private let progress: @Sendable (Int64) -> Void
    private let lock = NSLock()
    private var fileHandle: FileHandle?
    private var totalBytesWritten: Int64 = 0
    private var lastReportedBytes: Int64 = 0
    private var response: URLResponse?
    private var canceled = false
    private var transfer: URLSessionDataTask?
    private var continuation: CheckedContinuation<URLResponse, Error>?

    init(partFile: URL, existingBytes: Int64, expectedTotalBytes: Int64, progress: @Sendable @escaping (Int64) -> Void) {
        self.partFile = partFile; self.existingBytes = existingBytes; self.expectedTotalBytes = expectedTotalBytes
        self.progress = progress
    }
    func download(_ request: URLRequest, using session: URLSession) async throws -> URLResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if canceled {
                    lock.unlock(); continuation.resume(throwing: CancellationError()); return
                }
                self.continuation = continuation
                let task = session.dataTask(with: request)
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
    private func closeHandleLocked() {
        try? fileHandle?.close()
        fileHandle = nil
    }
    private func complete(_ result: Result<URLResponse, Error>) {
        lock.lock()
        closeHandleLocked()
        let waiting = continuation; continuation = nil
        let shouldCancel = canceled
        lock.unlock()
        if shouldCancel { waiting?.resume(throwing: CancellationError()) }
        else { waiting?.resume(with: result) }
    }
    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(NetworkBoundary.permitsModelDownload) == true ? request : nil)
    }
    /// Validates `Content-Range: bytes <start>-<end>/<total>` for resumed 206 responses.
    public static func validContentRange(_ header: String?, expectedStart: Int64, expectedTotal: Int64) -> Bool {
        guard let header else { return false }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return false }
        let body = trimmed.dropFirst(6)
        let parts = body.split(separator: "/")
        guard parts.count == 2, let total = Int64(parts[1]), total == expectedTotal else { return false }
        let bounds = parts[0].split(separator: "-")
        guard bounds.count == 2, let start = Int64(bounds[0]), let end = Int64(bounds[1]) else { return false }
        return start == expectedStart && end == expectedTotal - 1
    }
    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse,
              let finalURL = http.url, NetworkBoundary.permitsModelDownload(finalURL) else {
            completionHandler(.cancel); complete(.failure(ModelStoreError.download)); return
        }
        let fm = FileManager.default
        do {
            let handle: FileHandle
            let startingOffset: Int64
            if http.statusCode == 206, existingBytes > 0 {
                let header = http.value(forHTTPHeaderField: "Content-Range")
                guard Self.validContentRange(header, expectedStart: existingBytes, expectedTotal: expectedTotalBytes) else {
                    completionHandler(.cancel); complete(.failure(IntegrityError.wrongSize)); return
                }
                handle = try FileHandle(forWritingTo: partFile)
                try handle.seekToEnd()
                startingOffset = existingBytes
            } else if http.statusCode == 200 {
                if http.expectedContentLength > 0, http.expectedContentLength != expectedTotalBytes {
                    completionHandler(.cancel); complete(.failure(IntegrityError.wrongSize)); return
                }
                try? fm.removeItem(at: partFile)
                guard fm.createFile(atPath: partFile.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                    throw ModelStoreError.download
                }
                handle = try FileHandle(forWritingTo: partFile)
                startingOffset = 0
            } else {
                completionHandler(.cancel); complete(.failure(ModelStoreError.download)); return
            }
            lock.lock()
            if canceled {
                lock.unlock(); try? handle.close(); completionHandler(.cancel); complete(.failure(CancellationError())); return
            }
            self.response = response
            self.fileHandle = handle
            self.totalBytesWritten = startingOffset
            self.lastReportedBytes = startingOffset
            lock.unlock()
            completionHandler(.allow)
        } catch {
            completionHandler(.cancel); complete(.failure(ModelStoreError.download))
        }
    }
    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard !canceled, let handle = fileHandle else { lock.unlock(); return }
        let nextTotal = totalBytesWritten + Int64(data.count)
        if nextTotal > expectedTotalBytes {
            lock.unlock()
            dataTask.cancel()
            try? FileManager.default.removeItem(at: partFile)
            complete(.failure(IntegrityError.wrongSize))
            return
        }
        do {
            try handle.write(contentsOf: data)
        } catch {
            lock.unlock()
            dataTask.cancel()
            complete(.failure(ModelStoreError.download))
            return
        }
        totalBytesWritten = nextTotal
        let report = nextTotal == expectedTotalBytes || nextTotal - lastReportedBytes >= 1_048_576
        if report { lastReportedBytes = nextTotal }
        lock.unlock()
        if report { progress(nextTotal) }
    }
    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            complete(.failure(error))
        } else {
            lock.lock(); let resp = response; lock.unlock()
            if let resp { complete(.success(resp)) }
            else { complete(.failure(ModelStoreError.download)) }
        }
    }
}
