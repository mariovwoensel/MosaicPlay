import AppKit
import AVFoundation
import CryptoKit
import Darwin
import Foundation
import UniformTypeIdentifiers

// MARK: - Optional External FFmpeg Support

enum FFmpegError: LocalizedError {
    case notInstalled
    case cancelled
    case conversionFailed(String)

    var errorDescription: String? {
        switch self {
        case .notInstalled:
            return "FFmpeg is not installed."
        case .cancelled:
            return "Video conversion was cancelled."
        case .conversionFailed(let detail):
            return detail.isEmpty ? "FFmpeg could not convert this video." : detail
        }
    }
}

/// Thread-safe bounded collector that drains a subprocess Pipe on a dedicated background reader until EOF.
/// Avoids both >64KB pipe deadlocks and `readabilityHandler` vs `close()` Objective-C exception races.
final class BoundedPipeCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let group = DispatchGroup()
    private var buffer = Data()
    private let limit: Int

    init(limit: Int = 65_536) {
        self.limit = limit
    }

    /// Call immediately after `Process.run()` succeeds so the child owns the write end of `pipe`.
    func startReading(from pipe: Pipe) {
        let handle = pipe.fileHandleForReading
        group.enter()
        DispatchQueue.global(qos: .utility).async { [self] in
            defer { group.leave() }
            while let chunk = try? handle.read(upToCount: 4096), !chunk.isEmpty {
                append(chunk)
            }
        }
    }

    /// Waits for EOF after `Process.waitUntilExit()` and returns the bounded captured bytes.
    func waitAndFinish() -> Data {
        group.wait()
        lock.lock()
        defer { lock.unlock() }
        return buffer
    }

    private func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        if buffer.count < limit {
            buffer.append(chunk.prefix(limit - buffer.count))
        }
        lock.unlock()
    }
}

/// Thread-safe holder for starting & terminating an active FFmpeg subprocess without cancel-before-run races.
final class FFmpegProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    /// Atomically checks cancellation, launches `proc`, and binds it for cancellation.
    /// Returns `false` if already cancelled before launch.
    func start(_ proc: Process) throws -> Bool {
        lock.lock()
        if cancelled {
            lock.unlock()
            return false
        }
        process = proc
        lock.unlock()

        try proc.run()

        lock.lock()
        let cancelledDuringStart = cancelled
        lock.unlock()
        if cancelledDuringStart && proc.isRunning {
            proc.terminate()
            return false
        }
        return true
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let proc = process
        lock.unlock()
        if let proc, proc.isRunning {
            let pid = proc.processIdentifier
            proc.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.0) {
                if proc.isRunning && pid > 0 {
                    Darwin.kill(pid, SIGKILL)
                }
            }
        }
    }
}

/// Thread-safe registry of cached MP4 files currently playing in open tiles and active `.part.mp4` files being written.
final class FFmpegCacheRegistry: @unchecked Sendable {
    static let shared = FFmpegCacheRegistry()

    private let lock = NSLock()
    private var inUseCounts: [String: Int] = [:]
    private var activePartPaths: Set<String> = []
    private let cacheMutationLock = NSLock()

    private static func key(for url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    func registerInUse(_ url: URL) {
        let k = Self.key(for: url)
        lock.lock()
        inUseCounts[k, default: 0] += 1
        lock.unlock()
    }

    func unregisterInUse(_ url: URL) {
        let k = Self.key(for: url)
        lock.lock()
        if let cur = inUseCounts[k] {
            if cur <= 1 { inUseCounts.removeValue(forKey: k) }
            else { inUseCounts[k] = cur - 1 }
        }
        lock.unlock()
    }

    func registerActivePart(_ url: URL) {
        let k = Self.key(for: url)
        lock.lock()
        activePartPaths.insert(k)
        lock.unlock()
    }

    func unregisterActivePart(_ url: URL) {
        let k = Self.key(for: url)
        lock.lock()
        activePartPaths.remove(k)
        lock.unlock()
    }

    func isProtected(_ url: URL) -> Bool {
        let k = Self.key(for: url)
        lock.lock()
        defer { lock.unlock() }
        return (inUseCounts[k] ?? 0) > 0 || activePartPaths.contains(k)
    }

    func withCacheLock<T>(_ body: () throws -> T) rethrows -> T {
        cacheMutationLock.lock()
        defer { cacheMutationLock.unlock() }
        return try body()
    }
}

/// Bounds simultaneous FFmpeg conversions across all open windows to prevent CPU/GPU and disk contention.
actor FFmpegConcurrencyLimiter {
    static let shared = FFmpegConcurrencyLimiter(maxConcurrent: 2)

    private let maxConcurrent: Int
    private var running: Int = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    init(maxConcurrent: Int) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    func withPermit<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        return try await operation()
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if running < maxConcurrent {
            running += 1
            return
        }
        let waiterId = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    cont.resume(throwing: FFmpegError.cancelled)
                    return
                }
                waiters.append((waiterId, cont))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterId) }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let removed = waiters.remove(at: idx)
            removed.continuation.resume(throwing: FFmpegError.cancelled)
        }
    }

    private func release() {
        while !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
            return
        }
        running = max(0, running - 1)
    }
}

/// Playable cached MP4 returned with an active `FFmpegCacheRegistry` in-use lease.
/// Callers MUST adopt the lease into their player lifecycle or release it with `FFmpegCacheRegistry.shared.unregisterInUse(url)`.
struct FFmpegPlayableResult: Sendable {
    let url: URL
    let fromCache: Bool
}

/// Deduplicates concurrent FFmpeg conversions of the exact same cache key while propagating cancellation when all waiters cancel
/// and atomically granting every surviving waiter its own in-use cache lease before releasing the base conversion lease.
actor FFmpegInFlightCoordinator {
    static let shared = FFmpegInFlightCoordinator()

    private struct Entry {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<FFmpegPlayableResult, Error>]
    }

    private var active: [String: Entry] = [:]
    private var pendingWaiters: Set<UUID> = []
    private var cancelledBeforeRegister: Set<UUID> = []

    func run(
        key: String,
        operation: @escaping @Sendable () async throws -> FFmpegPlayableResult
    ) async throws -> FFmpegPlayableResult {
        try Task.checkCancellation()
        let waiterId = UUID()
        pendingWaiters.insert(waiterId)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<FFmpegPlayableResult, Error>) in
                self.addWaiter(waiterId: waiterId, key: key, continuation: cont, operation: operation)
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(waiterId: waiterId, key: key)
            }
        }
    }

    private func addWaiter(
        waiterId: UUID,
        key: String,
        continuation: CheckedContinuation<FFmpegPlayableResult, Error>,
        operation: @escaping @Sendable () async throws -> FFmpegPlayableResult
    ) {
        pendingWaiters.remove(waiterId)
        if cancelledBeforeRegister.remove(waiterId) != nil || Task.isCancelled {
            continuation.resume(throwing: FFmpegError.cancelled)
            return
        }

        if var existing = active[key] {
            existing.waiters[waiterId] = continuation
            active[key] = existing
            return
        }

        let entryId = UUID()
        let task: Task<Void, Never> = Task.detached {
            let outcome: Result<FFmpegPlayableResult, Error>
            do {
                let result = try await operation()
                outcome = .success(result)
            } catch {
                outcome = .failure(error)
            }
            await self.complete(key: key, entryId: entryId, outcome: outcome)
        }
        active[key] = Entry(id: entryId, task: task, waiters: [waiterId: continuation])
    }

    private func complete(
        key: String,
        entryId: UUID,
        outcome: Result<FFmpegPlayableResult, Error>
    ) {
        guard let entry = active[key], entry.id == entryId else {
            // All waiters already cancelled before completion — drop the base lease so nothing leaks.
            if case .success(let result) = outcome {
                FFmpegCacheRegistry.shared.unregisterInUse(result.url)
            }
            return
        }
        active.removeValue(forKey: key)

        switch outcome {
        case .success(let result):
            // Acquire one lease per surviving waiter BEFORE releasing the conversion's base lease
            // so the in-use count never dips to zero between finalization and tile attachment.
            for (_, cont) in entry.waiters {
                FFmpegCacheRegistry.shared.registerInUse(result.url)
                cont.resume(returning: result)
            }
            FFmpegCacheRegistry.shared.unregisterInUse(result.url)
        case .failure(let error):
            for (_, cont) in entry.waiters {
                cont.resume(throwing: error)
            }
        }
    }

    private func cancelWaiter(waiterId: UUID, key: String) {
        if pendingWaiters.remove(waiterId) != nil {
            cancelledBeforeRegister.insert(waiterId)
            return
        }
        guard var entry = active[key],
              let cont = entry.waiters.removeValue(forKey: waiterId) else {
            return
        }
        if entry.waiters.isEmpty {
            active.removeValue(forKey: key)
            entry.task.cancel()
        } else {
            active[key] = entry
        }
        cont.resume(throwing: FFmpegError.cancelled)
    }
}

enum FFmpegTranscoder {
    static let customPathDefaultsKey = "MosaicPlayCustomFFmpegPath"

    static var appSupportBinFFmpegPath: String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent(AppConstants.appName, isDirectory: true)
            .appendingPathComponent("bin/ffmpeg")
            .path
    }

    static var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches")
        return base
            .appendingPathComponent(AppConstants.appName, isDirectory: true)
            .appendingPathComponent("Transcoded", isDirectory: true)
    }

    /// Searches trusted, fixed filesystem locations (plus user-configured path) for an executable `ffmpeg` binary.
    static func locateFFmpeg(customPathOverride: String? = nil) -> String? {
        var candidates: [String] = []
        if let override = customPathOverride, !override.isEmpty {
            candidates.append(override)
        } else if let saved = UserDefaults.standard.string(forKey: customPathDefaultsKey), !saved.isEmpty {
            candidates.append(saved)
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/opt/local/bin/ffmpeg",
            "/usr/bin/ffmpeg",
            appSupportBinFFmpegPath
        ])

        let fm = FileManager.default
        for path in candidates {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: path, isDirectory: &isDir),
               !isDir.boolValue,
               fm.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    /// Runs `ffmpeg -version` directly (no shell) with a bounded timeout and stdout cap to prevent hangs/deadlocks.
    static func readVersion(at ffmpegPath: String, timeoutSeconds: TimeInterval = 5.0) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpegPath)
        proc.arguments = ["-nostdin", "-version"]
        let pipe = Pipe()
        let collector = BoundedPipeCollector(limit: 16_384)
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice

        let timedOut = TimedOutFlag()
        let timeoutWork = DispatchWorkItem {
            timedOut.markTimedOut()
            if proc.isRunning {
                let pid = proc.processIdentifier
                proc.terminate()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) {
                    if proc.isRunning && pid > 0 {
                        Darwin.kill(pid, SIGKILL)
                    }
                }
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutWork)

        do {
            try proc.run()
            collector.startReading(from: pipe)
            proc.waitUntilExit()
            timeoutWork.cancel()
            guard !timedOut.isTimedOut, proc.terminationStatus == 0 else { return nil }
            let data = collector.waitAndFinish()
            guard let text = String(data: data, encoding: .utf8) else { return nil }
            return text.split(separator: "\n").first.map(String.init)
        } catch {
            timeoutWork.cancel()
            return nil
        }
    }

    static func readVersionAsync(at ffmpegPath: String, timeoutSeconds: TimeInterval = 5.0) async -> String? {
        await Task.detached(priority: .userInitiated) {
            readVersion(at: ffmpegPath, timeoutSeconds: timeoutSeconds)
        }.value
    }

    static func isVerifiedVersionString(_ versionLine: String?) -> Bool {
        guard let line = versionLine?.trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty else {
            return false
        }
        return line.lowercased().hasPrefix("ffmpeg version")
    }

    /// Computes a deterministic SHA-256 cache key from settings version, standardized path, size, microsecond mtime, and file identity.
    static func cacheKey(for sourcePath: String) -> String {
        let normalized = URL(fileURLWithPath: sourcePath).standardizedFileURL.path
        let fm = FileManager.default
        var fingerprint = "v2|\(normalized)"
        if let attrs = try? fm.attributesOfItem(atPath: normalized) {
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let mtimeMicros = Int64((mtime * 1_000_000.0).rounded())
            let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            fingerprint += "|\(size)|\(mtimeMicros)|\(inode)"
        }
        let digest = SHA256.hash(data: Data(fingerprint.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Lock-free, read-only existence check for a cached playable MP4.
    /// Does not modify file timestamps or acquire the global cache mutation lock, making it safe and fast
    /// for bulk background classification and shuffle-pool filtering.
    static func hasCachedPlayableFile(for sourcePath: String) -> Bool {
        let url = cacheDirectory.appendingPathComponent("\(cacheKey(for: sourcePath)).mp4")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? NSNumber,
           size.int64Value > 1024 {
            return true
        }
        return false
    }

    /// Atomically checks for a cached playable MP4 and registers an in-use lease under the cache lock
    /// so concurrent pruning or clearing cannot evict the file before a tile attaches it.
    static func cachedPlayableLease(for sourcePath: String) -> URL? {
        FFmpegCacheRegistry.shared.withCacheLock {
            let url = cacheDirectory.appendingPathComponent("\(cacheKey(for: sourcePath)).mp4")
            let fm = FileManager.default
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber,
               size.int64Value > 1024 {
                try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
                FFmpegCacheRegistry.shared.registerInUse(url)
                return url
            }
            return nil
        }
    }

    static func isInsideCacheDirectory(_ url: URL) -> Bool {
        let dirPath = cacheDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        let itemPath = url.resolvingSymlinksInPath().standardizedFileURL.path
        return itemPath.hasPrefix(dirPath + "/")
    }

    static func evictCachedFile(at url: URL) {
        guard isInsideCacheDirectory(url) else { return }
        FFmpegCacheRegistry.shared.withCacheLock {
            guard !FFmpegCacheRegistry.shared.isProtected(url) else { return }
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Removes cached files older than `maxAgeDays` and keeps total cache under `maxTotalBytes`,
    /// never evicting `protecting`, active in-use files, active `.part.mp4` conversions, or the sole newest conversion.
    static func pruneCache(
        maxAgeDays: Double = 7,
        maxTotalBytes: Int64 = 2 * 1024 * 1024 * 1024,
        protecting protectedURL: URL? = nil
    ) {
        FFmpegCacheRegistry.shared.withCacheLock {
            let fm = FileManager.default
            let dir = cacheDirectory
            guard let urls = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { return }

            let protectedPath = protectedURL?.resolvingSymlinksInPath().standardizedFileURL.path
            let now = Date()
            let cutoff = now.addingTimeInterval(-maxAgeDays * 86400)
            let stalePartCutoff = now.addingTimeInterval(-3600)
            var kept: [(url: URL, size: Int64, date: Date, isProtected: Bool)] = []

            for url in urls {
                let canonicalPath = url.resolvingSymlinksInPath().standardizedFileURL.path
                let isExplicitlyProtected = (protectedPath != nil && canonicalPath == protectedPath)
                    || FFmpegCacheRegistry.shared.isProtected(url)
                let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let mdate = vals?.contentModificationDate ?? Date.distantPast
                let size = Int64(vals?.fileSize ?? 0)
                let isPart = url.lastPathComponent.hasSuffix(".part.mp4")

                if isPart {
                    if !isExplicitlyProtected && mdate < stalePartCutoff {
                        try? fm.removeItem(at: url)
                    }
                } else if !isExplicitlyProtected && mdate < cutoff {
                    try? fm.removeItem(at: url)
                } else {
                    kept.append((url, size, mdate, isExplicitlyProtected))
                }
            }

            // Oldest first if exceeding total cache budget; always retain protected files and the newest single file
            kept.sort { $0.date < $1.date }
            var total = kept.reduce(Int64(0)) { $0 + $1.size }
            var remainingCount = kept.count
            for item in kept where total > maxTotalBytes {
                if item.isProtected || remainingCount <= 1 {
                    continue
                }
                try? fm.removeItem(at: item.url)
                total -= item.size
                remainingCount -= 1
            }
        }
    }

    static func cacheStats() -> (fileCount: Int, totalBytes: Int64) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return (0, 0) }
        var count = 0
        var total: Int64 = 0
        for u in urls where !u.lastPathComponent.hasSuffix(".part.mp4") {
            let sz = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            count += 1
            total += Int64(sz)
        }
        return (count, total)
    }

    @discardableResult
    static func clearCache() -> Int {
        FFmpegCacheRegistry.shared.withCacheLock {
            let fm = FileManager.default
            guard let urls = try? fm.contentsOfDirectory(
                at: cacheDirectory,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { return 0 }
            let stalePartCutoff = Date().addingTimeInterval(-3600)
            var removed = 0
            for u in urls {
                if FFmpegCacheRegistry.shared.isProtected(u) { continue }
                if u.lastPathComponent.hasSuffix(".part.mp4") {
                    let mdate = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
                    if mdate >= stalePartCutoff { continue }
                }
                if (try? fm.removeItem(at: u)) != nil { removed += 1 }
            }
            return removed
        }
    }

    /// Converts/remuxes an unsupported video container or codec into a cached AVFoundation-playable `.mp4`.
    /// Security: invokes FFmpeg directly without a shell, enforces `-protocol_whitelist file`, and prefixes `file:` on the standardized absolute path.
    /// Returns a result carrying an active `FFmpegCacheRegistry` in-use lease that the caller must adopt or release.
    static func convertToPlayableMP4(
        sourcePath: String,
        ffmpegPath: String,
        ignoreExistingCache: Bool = false
    ) async throws -> FFmpegPlayableResult {
        let absSourcePath = URL(fileURLWithPath: sourcePath).standardizedFileURL.path
        if !ignoreExistingCache, let existing = cachedPlayableLease(for: absSourcePath) {
            return FFmpegPlayableResult(url: existing, fromCache: true)
        }

        let key = cacheKey(for: absSourcePath)
        let coordinatorKey = ignoreExistingCache ? "\(key)|rebuild" : key
        return try await FFmpegInFlightCoordinator.shared.run(key: coordinatorKey) {
            try await performConversion(
                absSourcePath: absSourcePath,
                cacheKey: key,
                ffmpegPath: ffmpegPath,
                ignoreExistingCache: ignoreExistingCache
            )
        }
    }

    static let minFreeDiskBytes: Int64 = 200 * 1024 * 1024 // 200 MiB safety floor
    static let defaultStallTimeoutSeconds: TimeInterval = 90 // Stall limit (no progress for 90s)

    /// Pure disk-space evaluator: treats measured `0` (or anything below `minRequiredBytes`) as insufficient,
    /// while returning `true` only when neither capacity key is available from the volume.
    static func evaluateDiskSpace(
        importantBytes: Int64?,
        basicBytes: Int?,
        minRequiredBytes: Int64 = minFreeDiskBytes
    ) -> Bool {
        if let important = importantBytes, important >= 0 {
            return important >= minRequiredBytes
        }
        if let basic = basicBytes, basic >= 0 {
            return Int64(basic) >= minRequiredBytes
        }
        return true
    }

    private static func hasSufficientDiskSpace(at directory: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        let probeURL = FileManager.default.fileExists(atPath: directory.path)
            ? directory
            : directory.deletingLastPathComponent()
        if let vals = try? probeURL.resourceValues(forKeys: keys) {
            return evaluateDiskSpace(
                importantBytes: vals.volumeAvailableCapacityForImportantUsage,
                basicBytes: vals.volumeAvailableCapacity
            )
        }
        return true
    }

    private static func performConversion(
        absSourcePath: String,
        cacheKey key: String,
        ffmpegPath: String,
        ignoreExistingCache: Bool
    ) async throws -> FFmpegPlayableResult {
        try await FFmpegConcurrencyLimiter.shared.withPermit {
            if !ignoreExistingCache, let existing = cachedPlayableLease(for: absSourcePath) {
                return FFmpegPlayableResult(url: existing, fromCache: true)
            }

            let fm = FileManager.default
            try fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)

            guard hasSufficientDiskSpace(at: cacheDirectory) else {
                throw FFmpegError.conversionFailed("Not enough free disk space to convert this video.")
            }

            let finalURL = cacheDirectory.appendingPathComponent("\(key).mp4")
            let partURL = cacheDirectory.appendingPathComponent("\(key)-\(UUID().uuidString).part.mp4")
            FFmpegCacheRegistry.shared.registerActivePart(partURL)

            defer {
                FFmpegCacheRegistry.shared.unregisterActivePart(partURL)
                if fm.fileExists(atPath: partURL.path) {
                    try? fm.removeItem(at: partURL)
                }
            }

            let baseArgs = [
                "-nostdin",
                "-y",
                "-loglevel", "error",
                "-progress", "pipe:1",
                "-protocol_whitelist", "file",
                "-i", "file:\(absSourcePath)",
                "-map", "0:v:0",
                "-map", "0:a:0?"
            ]

            // 1) Fast lossless remux (works instantly for H.264 inside .mkv/.ts/.flv)
            let remuxArgs = baseArgs + [
                "-c:v", "copy",
                "-c:a", "aac",
                "-b:a", "192k",
                "-movflags", "+faststart",
                partURL.path
            ]

            if try await runAndValidate(ffmpegPath: ffmpegPath, arguments: remuxArgs, outputURL: partURL) {
                try finalizeCacheFileAndAcquireLease(partURL: partURL, finalURL: finalURL)
                pruneCache(protecting: finalURL)
                return FFmpegPlayableResult(url: finalURL, fromCache: false)
            }

            // 1b) Fast lossless HEVC remux with Apple-compatible hvc1 codec tag (avoids lossy re-encode of HEVC .mkv)
            let hevcRemuxArgs = baseArgs + [
                "-c:v", "copy",
                "-tag:v", "hvc1",
                "-c:a", "aac",
                "-b:a", "192k",
                "-movflags", "+faststart",
                partURL.path
            ]

            if try await runAndValidate(ffmpegPath: ffmpegPath, arguments: hevcRemuxArgs, outputURL: partURL) {
                try finalizeCacheFileAndAcquireLease(partURL: partURL, finalURL: finalURL)
                pruneCache(protecting: finalURL)
                return FFmpegPlayableResult(url: finalURL, fromCache: false)
            }

            // 2) Apple Silicon hardware-accelerated VideoToolbox H.264 transcode (.webm VP9, .avi, .wmv, etc.)
            let vtArgs = baseArgs + [
                "-c:v", "h264_videotoolbox",
                "-q:v", "68",
                "-pix_fmt", "yuv420p",
                "-c:a", "aac",
                "-b:a", "192k",
                "-movflags", "+faststart",
                partURL.path
            ]

            if try await runAndValidate(ffmpegPath: ffmpegPath, arguments: vtArgs, outputURL: partURL) {
                try finalizeCacheFileAndAcquireLease(partURL: partURL, finalURL: finalURL)
                pruneCache(protecting: finalURL)
                return FFmpegPlayableResult(url: finalURL, fromCache: false)
            }

            // 3) Software libx264 fallback with even-dimension guard for exotic inputs
            let swArgs = baseArgs + [
                "-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2",
                "-c:v", "libx264",
                "-preset", "veryfast",
                "-crf", "20",
                "-pix_fmt", "yuv420p",
                "-c:a", "aac",
                "-b:a", "192k",
                "-movflags", "+faststart",
                partURL.path
            ]

            let (ok, errText) = try await runProcess(
                ffmpegPath: ffmpegPath,
                arguments: swArgs,
                outputURLForActivity: partURL
            )
            if ok, await isAVFoundationPlayable(url: partURL) {
                try finalizeCacheFileAndAcquireLease(partURL: partURL, finalURL: finalURL)
                pruneCache(protecting: finalURL)
                return FFmpegPlayableResult(url: finalURL, fromCache: false)
            }

            throw FFmpegError.conversionFailed(errText)
        }
    }

    private static func finalizeCacheFileAndAcquireLease(partURL: URL, finalURL: URL) throws {
        try FFmpegCacheRegistry.shared.withCacheLock {
            let fm = FileManager.default
            if fm.fileExists(atPath: finalURL.path) {
                _ = try fm.replaceItemAt(finalURL, withItemAt: partURL, backupItemName: nil, options: [])
            } else {
                try fm.moveItem(at: partURL, to: finalURL)
            }
            // Acquire the base lease before releasing the cache lock so concurrent prune/clear cannot touch finalURL.
            FFmpegCacheRegistry.shared.registerInUse(finalURL)
        }
    }

    private static func runAndValidate(ffmpegPath: String, arguments: [String], outputURL: URL) async throws -> Bool {
        let (ok, _) = try await runProcess(
            ffmpegPath: ffmpegPath,
            arguments: arguments,
            outputURLForActivity: outputURL
        )
        guard ok else { return false }
        return await isAVFoundationPlayable(url: outputURL)
    }

    static func runProcess(
        ffmpegPath: String,
        arguments: [String],
        stallTimeoutSeconds: TimeInterval = defaultStallTimeoutSeconds,
        outputURLForActivity: URL? = nil
    ) async throws -> (Bool, String) {
        try Task.checkCancellation()
        let box = FFmpegProcessBox()
        let timedOutFlag = TimedOutFlag()
        let lowDiskFlag = TimedOutFlag()
        let watchdog = ProgressWatchdog()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: ffmpegPath)
                    proc.arguments = arguments
                    let outPipe = Pipe()
                    let errPipe = Pipe()
                    let collector = BoundedPipeCollector(limit: 65_536)
                    proc.standardOutput = outPipe
                    proc.standardError = errPipe

                    let checkInterval = min(2.0, max(0.05, stallTimeoutSeconds / 4.0))
                    let stallTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                    stallTimer.schedule(deadline: .now() + checkInterval, repeating: checkInterval)
                    var lastObservedSize: Int64 = -1
                    var lastObservedMtime: TimeInterval = -1
                    stallTimer.setEventHandler {
                        if let outURL = outputURLForActivity,
                           let attrs = try? FileManager.default.attributesOfItem(atPath: outURL.path) {
                            let sz = (attrs[.size] as? NSNumber)?.int64Value ?? -1
                            let mt = (attrs[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? -1
                            if sz != lastObservedSize || mt != lastObservedMtime {
                                lastObservedSize = sz
                                lastObservedMtime = mt
                                watchdog.markActivity()
                            }
                        }
                        if watchdog.elapsedSinceLastActivity() >= stallTimeoutSeconds {
                            timedOutFlag.markTimedOut()
                            box.cancel()
                        }
                    }
                    stallTimer.resume()

                    let diskTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                    diskTimer.schedule(deadline: .now() + 5.0, repeating: 5.0)
                    diskTimer.setEventHandler {
                        if !hasSufficientDiskSpace(at: cacheDirectory) {
                            lowDiskFlag.markTimedOut()
                            box.cancel()
                        }
                    }
                    diskTimer.resume()

                    defer {
                        stallTimer.cancel()
                        diskTimer.cancel()
                        try? outPipe.fileHandleForReading.close()
                    }

                    do {
                        let launched = try box.start(proc)
                        guard launched else {
                            continuation.resume(throwing: FFmpegError.cancelled)
                            return
                        }
                        collector.startReading(from: errPipe)

                        // Continuously drain stdout (-progress pipe:1) so FFmpeg never blocks on a full pipe and resets stall watchdog
                        let progressDone = DispatchSemaphore(value: 0)
                        let outHandle = outPipe.fileHandleForReading
                        DispatchQueue.global(qos: .utility).async {
                            defer { progressDone.signal() }
                            while true {
                                let chunk = outHandle.availableData
                                if chunk.isEmpty { break }
                                watchdog.markActivity()
                            }
                        }

                        proc.waitUntilExit()
                        _ = progressDone.wait(timeout: .now() + 2.0)
                        let errData = collector.waitAndFinish()
                        let errText = String(data: errData, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        if lowDiskFlag.isTimedOut {
                            continuation.resume(throwing: FFmpegError.conversionFailed("Not enough free disk space to continue conversion."))
                        } else if timedOutFlag.isTimedOut {
                            continuation.resume(throwing: FFmpegError.conversionFailed("FFmpeg conversion stalled without progress."))
                        } else if box.isCancelled {
                            continuation.resume(throwing: FFmpegError.cancelled)
                        } else {
                            continuation.resume(returning: (proc.terminationStatus == 0, errText))
                        }
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    private final class ProgressWatchdog: @unchecked Sendable {
        private let lock = NSLock()
        private var lastActivity = Date().timeIntervalSinceReferenceDate

        func markActivity() {
            lock.lock()
            lastActivity = Date().timeIntervalSinceReferenceDate
            lock.unlock()
        }

        func elapsedSinceLastActivity() -> TimeInterval {
            lock.lock()
            defer { lock.unlock() }
            return Date().timeIntervalSinceReferenceDate - lastActivity
        }
    }

    private final class TimedOutFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var timedOut = false

        func markTimedOut() {
            lock.lock()
            timedOut = true
            lock.unlock()
        }

        var isTimedOut: Bool {
            lock.lock()
            defer { lock.unlock() }
            return timedOut
        }
    }

    private static func isAVFoundationPlayable(url: URL) async -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let asset = AVURLAsset(url: url)
        do {
            let (playable, tracks) = try await asset.load(.isPlayable, .tracks)
            guard playable else { return false }
            for track in tracks where track.mediaType == .video {
                let sz = try await track.load(.naturalSize)
                if sz.width > 0 && sz.height > 0 {
                    return true
                }
            }
            return false
        } catch {
            return false
        }
    }
}

// MARK: - Native FFmpeg Setup / Status Dialog

@MainActor
enum FFmpegDialog {
    private static var isPresenting: Bool = false

    /// Shows FFmpeg installation status, setup instructions, binary picker, and cache controls.
    /// Probes FFmpeg version off the main thread with a bounded timeout before presenting the dialog.
    static func showAsync(missingFormatHint: String? = nil, appIcon: NSImage?) async -> Bool {
        guard !isPresenting else { return false }
        isPresenting = true
        defer { isPresenting = false }

        let detectedPath = FFmpegTranscoder.locateFFmpeg()
        var versionLine: String? = nil
        if let ffmpegPath = detectedPath {
            versionLine = await FFmpegTranscoder.readVersionAsync(at: ffmpegPath, timeoutSeconds: 5.0)
        }
        return await presentDialog(
            detectedPath: detectedPath,
            versionLine: versionLine,
            missingFormatHint: missingFormatHint,
            appIcon: appIcon
        )
    }

    private static func presentDialog(
        detectedPath: String?,
        versionLine: String?,
        missingFormatHint: String?,
        appIcon: NSImage?
    ) async -> Bool {
        if let ffmpegPath = detectedPath {
            let verified = FFmpegTranscoder.isVerifiedVersionString(versionLine)
            let stats = FFmpegTranscoder.cacheStats()
            let mb = String(format: "%.1f MB", Double(stats.totalBytes) / (1024.0 * 1024.0))

            let alert = NSAlert()
            alert.alertStyle = verified ? .informational : .warning
            if let appIcon { alert.icon = appIcon }
            alert.messageText = verified
                ? "FFmpeg Support: Active"
                : "FFmpeg Support: Found (Unverified)"
            let versionDisplay = verified
                ? (versionLine ?? "")
                : "Could not verify FFmpeg version (timed out or unexpected output)"
            alert.informativeText = """
            MosaicPlay plays .mp4, .mov, and .m4v natively, and automatically uses your installed FFmpeg to play .mkv, .webm, .avi, .wmv, .flv, .ts, and other formats.

            Binary: \(ffmpegPath)
            Version: \(versionDisplay)
            Converted Cache: \(stats.fileCount) file\(stats.fileCount == 1 ? "" : "s") (\(mb))
            """
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Change FFmpeg Location…")
            if stats.fileCount > 0 {
                alert.addButton(withTitle: "Clear Cache")
            }

            let resp = alert.runModal()
            if resp == .alertSecondButtonReturn {
                return await pickCustomFFmpegBinaryAsync(appIcon: appIcon)
            } else if resp == .alertThirdButtonReturn {
                FFmpegTranscoder.clearCache()
            }
            return false
        } else {
            let alert = NSAlert()
            alert.alertStyle = .informational
            if let appIcon { alert.icon = appIcon }
            alert.messageText = missingFormatHint != nil
                ? "Install FFmpeg to Play \(missingFormatHint!)"
                : "FFmpeg Support: Not Installed"
            alert.informativeText = """
            MosaicPlay plays .mp4, .mov, .m4v, and .3gp natively with Apple AVFoundation.

            To also play .mkv, .webm, .avi, .wmv, .flv, .ts, and other formats, install FFmpeg via Homebrew in Terminal: brew install ffmpeg

            Or if you already downloaded a standalone FFmpeg binary, click "Locate FFmpeg…" below.
            """
            alert.addButton(withTitle: "Copy \"brew install ffmpeg\"")
            alert.addButton(withTitle: "Locate FFmpeg…")
            alert.addButton(withTitle: "OK")

            let resp = alert.runModal()
            if resp == .alertFirstButtonReturn {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString("brew install ffmpeg", forType: .string)
                return false
            } else if resp == .alertSecondButtonReturn {
                return await pickCustomFFmpegBinaryAsync(appIcon: appIcon)
            }
            return false
        }
    }

    private static func makeFFmpegOpenPanel() -> NSOpenPanel {
        let defaults = UserDefaults.standard
        var seededRect: NSRect? = nil
        if !defaults.bool(forKey: "MosaicPlayDidSeedDefaultOpenPanelSize") {
            let vf = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let rect = NSRect(
                x: vf.minX.rounded(),
                y: vf.minY.rounded(),
                width: max(860, vf.width.rounded()),
                height: max(540, vf.height.rounded())
            )
            defaults.set(NSStringFromSize(rect.size), forKey: "NSNavPanelExpandedSizeForOpenMode")
            defaults.set(true, forKey: "MosaicPlayDidSeedDefaultOpenPanelSize")
            seededRect = rect
        }
        let panel = NSOpenPanel()
        if let seededRect {
            panel.setFrame(seededRect, display: false)
        }
        panel.title = "Locate FFmpeg Executable"
        panel.message = "MosaicPlay will execute the selected file with '-version' to verify it is a working FFmpeg binary."
        panel.prompt = "Select"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        if FileManager.default.fileExists(atPath: "/opt/homebrew/bin") {
            panel.directoryURL = URL(fileURLWithPath: "/opt/homebrew/bin")
        }
        return panel
    }

    private static func pickCustomFFmpegBinaryAsync(appIcon: NSImage?) async -> Bool {
        let panel = makeFFmpegOpenPanel()
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        let path = url.resolvingSymlinksInPath().path

        let isExec = FileManager.default.isExecutableFile(atPath: path)
        let ver = isExec ? await FFmpegTranscoder.readVersionAsync(at: path, timeoutSeconds: 5.0) : nil
        guard isExec, FFmpegTranscoder.isVerifiedVersionString(ver) else {
            showInvalidBinaryAlert(appIcon: appIcon)
            return false
        }

        UserDefaults.standard.set(path, forKey: FFmpegTranscoder.customPathDefaultsKey)
        return true
    }

    private static func showInvalidBinaryAlert(appIcon: NSImage?) {
        let err = NSAlert()
        err.alertStyle = .warning
        if let appIcon { err.icon = appIcon }
        err.messageText = "Not a Valid FFmpeg Executable"
        err.informativeText = "The selected file could not be verified as an executable FFmpeg binary."
        err.addButton(withTitle: "OK")
        err.runModal()
    }
}
