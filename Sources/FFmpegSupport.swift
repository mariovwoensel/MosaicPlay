import AppKit
import AVFoundation
import CryptoKit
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

    func cancel() {
        lock.lock()
        cancelled = true
        let proc = process
        lock.unlock()
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }
}

/// Deduplicates concurrent FFmpeg conversions of the exact same cache key while still propagating cancellation when all waiters cancel.
actor FFmpegInFlightCoordinator {
    static let shared = FFmpegInFlightCoordinator()

    private struct Entry {
        let task: Task<URL, Error>
        var waiters: Set<UUID>
    }

    private var active: [String: Entry] = [:]

    func run(key: String, operation: @escaping @Sendable () async throws -> URL) async throws -> URL {
        let waiterId = UUID()
        let task: Task<URL, Error>
        if var existing = active[key] {
            existing.waiters.insert(waiterId)
            active[key] = existing
            task = existing.task
        } else {
            let newTask = Task<URL, Error> {
                try await operation()
            }
            active[key] = Entry(task: newTask, waiters: [waiterId])
            task = newTask
        }

        return try await withTaskCancellationHandler {
            do {
                let result = try await task.value
                releaseWaiter(waiterId, for: key, task: task, cancelIfLast: false)
                return result
            } catch {
                releaseWaiter(waiterId, for: key, task: task, cancelIfLast: false)
                throw error
            }
        } onCancel: {
            Task {
                await self.releaseWaiter(waiterId, for: key, task: task, cancelIfLast: true)
            }
        }
    }

    private func releaseWaiter(_ waiterId: UUID, for key: String, task: Task<URL, Error>, cancelIfLast: Bool) {
        guard var entry = active[key], entry.task == task else { return }
        entry.waiters.remove(waiterId)
        if entry.waiters.isEmpty {
            active.removeValue(forKey: key)
            if cancelIfLast {
                entry.task.cancel()
            }
        } else {
            active[key] = entry
        }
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

    /// Runs `ffmpeg -version` directly (no shell) while draining stdout asynchronously to prevent pipe deadlocks.
    static func readVersion(at ffmpegPath: String) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpegPath)
        proc.arguments = ["-nostdin", "-version"]
        let pipe = Pipe()
        let collector = BoundedPipeCollector(limit: 16_384)
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            collector.startReading(from: pipe)
            proc.waitUntilExit()
            let data = collector.waitAndFinish()
            guard proc.terminationStatus == 0 else { return nil }
            guard let text = String(data: data, encoding: .utf8) else { return nil }
            return text.split(separator: "\n").first.map(String.init)
        } catch {
            return nil
        }
    }

    /// Computes a deterministic SHA-256 cache key from standardized path, file size, and modification date.
    static func cacheKey(for sourcePath: String) -> String {
        let normalized = URL(fileURLWithPath: sourcePath).standardizedFileURL.path
        let fm = FileManager.default
        var fingerprint = normalized
        if let attrs = try? fm.attributesOfItem(atPath: normalized) {
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            fingerprint += "|\(size)|\(Int64(mtime))"
        }
        let digest = SHA256.hash(data: Data(fingerprint.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    static func cachedPlayableURL(for sourcePath: String) -> URL? {
        let url = cacheDirectory.appendingPathComponent("\(cacheKey(for: sourcePath)).mp4")
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? NSNumber,
           size.int64Value > 1024 {
            // Touch access/modification date so frequently used clips stay cached
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            return url
        }
        return nil
    }

    /// Removes cached files older than `maxAgeDays` and keeps total cache under `maxTotalBytes`.
    static func pruneCache(maxAgeDays: Double = 7, maxTotalBytes: Int64 = 2 * 1024 * 1024 * 1024) {
        let fm = FileManager.default
        let dir = cacheDirectory
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let now = Date()
        let cutoff = now.addingTimeInterval(-maxAgeDays * 86400)
        // Only remove stale .part.mp4 leftovers older than 1 hour so concurrent conversions are never deleted mid-write
        let stalePartCutoff = now.addingTimeInterval(-3600)
        var kept: [(url: URL, size: Int64, date: Date)] = []

        for url in urls {
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let mdate = vals?.contentModificationDate ?? Date.distantPast
            let size = Int64(vals?.fileSize ?? 0)
            let isPart = url.lastPathComponent.hasSuffix(".part.mp4")
            if isPart {
                if mdate < stalePartCutoff {
                    try? fm.removeItem(at: url)
                }
            } else if mdate < cutoff {
                try? fm.removeItem(at: url)
            } else {
                kept.append((url, size, mdate))
            }
        }

        // Oldest first if exceeding total cache budget
        kept.sort { $0.date < $1.date }
        var total = kept.reduce(Int64(0)) { $0 + $1.size }
        for item in kept where total > maxTotalBytes {
            try? fm.removeItem(at: item.url)
            total -= item.size
        }
    }

    static func cacheStats() -> (fileCount: Int, totalBytes: Int64) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return (0, 0) }
        var total: Int64 = 0
        for u in urls {
            let sz = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            total += Int64(sz)
        }
        return (urls.count, total)
    }

    @discardableResult
    static func clearCache() -> Int {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil) else { return 0 }
        var removed = 0
        for u in urls {
            if (try? fm.removeItem(at: u)) != nil { removed += 1 }
        }
        return removed
    }

    /// Converts/remuxes an unsupported video container or codec into a cached AVFoundation-playable `.mp4`.
    /// Security: invokes FFmpeg directly without a shell, enforces `-protocol_whitelist file`, and prefixes `file:` on the standardized absolute path.
    static func convertToPlayableMP4(sourcePath: String, ffmpegPath: String) async throws -> URL {
        let absSourcePath = URL(fileURLWithPath: sourcePath).standardizedFileURL.path
        if let existing = cachedPlayableURL(for: absSourcePath) {
            return existing
        }

        let key = cacheKey(for: absSourcePath)
        return try await FFmpegInFlightCoordinator.shared.run(key: key) {
            try await performConversion(absSourcePath: absSourcePath, cacheKey: key, ffmpegPath: ffmpegPath)
        }
    }

    private static let minFreeDiskBytes: Int64 = 200 * 1024 * 1024 // 200 MB safety floor
    private static let processTimeoutSeconds: TimeInterval = 300   // 5-minute safety timeout

    private static func hasSufficientDiskSpace(at directory: URL) -> Bool {
        if let vals = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) {
            if let important = vals.volumeAvailableCapacityForImportantUsage, important > 0 {
                return important >= minFreeDiskBytes
            }
            if let basic = vals.volumeAvailableCapacity, basic > 0 {
                return Int64(basic) >= minFreeDiskBytes
            }
        }
        return true
    }

    private static func performConversion(absSourcePath: String, cacheKey key: String, ffmpegPath: String) async throws -> URL {
        if let existing = cachedPlayableURL(for: absSourcePath) {
            return existing
        }

        let fm = FileManager.default
        try fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)

        guard hasSufficientDiskSpace(at: cacheDirectory) else {
            throw FFmpegError.conversionFailed("Not enough free disk space to convert this video.")
        }

        let finalURL = cacheDirectory.appendingPathComponent("\(key).mp4")
        let partURL = cacheDirectory.appendingPathComponent("\(key)-\(UUID().uuidString).part.mp4")

        defer {
            if fm.fileExists(atPath: partURL.path) {
                try? fm.removeItem(at: partURL)
            }
        }

        let baseArgs = [
            "-nostdin",
            "-y",
            "-loglevel", "error",
            "-protocol_whitelist", "file",
            "-i", "file:\(absSourcePath)",
            "-map", "0:v:0",
            "-map", "0:a:0?"
        ]

        // 1) Fast lossless remux (works instantly for H.264/HEVC inside .mkv/.ts/.flv)
        let remuxArgs = baseArgs + [
            "-c:v", "copy",
            "-c:a", "aac",
            "-b:a", "192k",
            "-movflags", "+faststart",
            partURL.path
        ]

        if try await runAndValidate(ffmpegPath: ffmpegPath, arguments: remuxArgs, outputURL: partURL) {
            try finalizeCacheFile(partURL: partURL, finalURL: finalURL)
            pruneCache()
            return finalURL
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
            try finalizeCacheFile(partURL: partURL, finalURL: finalURL)
            pruneCache()
            return finalURL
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

        let (ok, errText) = try await runProcess(ffmpegPath: ffmpegPath, arguments: swArgs)
        if ok, await isAVFoundationPlayable(url: partURL) {
            try finalizeCacheFile(partURL: partURL, finalURL: finalURL)
            pruneCache()
            return finalURL
        }

        throw FFmpegError.conversionFailed(errText)
    }

    private static func finalizeCacheFile(partURL: URL, finalURL: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: finalURL.path) {
            _ = try fm.replaceItemAt(finalURL, withItemAt: partURL, backupItemName: nil, options: [])
        } else {
            try fm.moveItem(at: partURL, to: finalURL)
        }
    }

    private static func runAndValidate(ffmpegPath: String, arguments: [String], outputURL: URL) async throws -> Bool {
        let (ok, _) = try await runProcess(ffmpegPath: ffmpegPath, arguments: arguments)
        guard ok else { return false }
        return await isAVFoundationPlayable(url: outputURL)
    }

    private static func runProcess(ffmpegPath: String, arguments: [String]) async throws -> (Bool, String) {
        try Task.checkCancellation()
        let box = FFmpegProcessBox()
        let timedOutFlag = TimedOutFlag()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: ffmpegPath)
                    proc.arguments = arguments
                    let errPipe = Pipe()
                    let collector = BoundedPipeCollector(limit: 65_536)
                    proc.standardOutput = FileHandle.nullDevice
                    proc.standardError = errPipe

                    let timeoutWork = DispatchWorkItem {
                        timedOutFlag.markTimedOut()
                        box.cancel()
                    }
                    DispatchQueue.global(qos: .utility).asyncAfter(
                        deadline: .now() + processTimeoutSeconds,
                        execute: timeoutWork
                    )

                    do {
                        let launched = try box.start(proc)
                        guard launched else {
                            timeoutWork.cancel()
                            continuation.resume(throwing: FFmpegError.cancelled)
                            return
                        }
                        collector.startReading(from: errPipe)
                        proc.waitUntilExit()
                        timeoutWork.cancel()
                        let errData = collector.waitAndFinish()
                        let errText = String(data: errData, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        if timedOutFlag.isTimedOut {
                            continuation.resume(throwing: FFmpegError.conversionFailed("FFmpeg conversion timed out."))
                        } else if Task.isCancelled {
                            continuation.resume(throwing: FFmpegError.cancelled)
                        } else {
                            continuation.resume(returning: (proc.terminationStatus == 0, errText))
                        }
                    } catch {
                        timeoutWork.cancel()
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            box.cancel()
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
    /// Shows FFmpeg installation status, setup instructions, binary picker, and cache controls.
    /// Returns `true` if the user newly located/configured a valid FFmpeg binary.
    @discardableResult
    static func show(missingFormatHint: String? = nil, appIcon: NSImage?) -> Bool {
        let detectedPath = FFmpegTranscoder.locateFFmpeg()
        let alert = NSAlert()
        alert.alertStyle = .informational
        if let appIcon { alert.icon = appIcon }

        if let ffmpegPath = detectedPath {
            let versionLine = FFmpegTranscoder.readVersion(at: ffmpegPath) ?? "Detected executable"
            let stats = FFmpegTranscoder.cacheStats()
            let mb = String(format: "%.1f MB", Double(stats.totalBytes) / (1024.0 * 1024.0))

            alert.messageText = "Optional FFmpeg Support: Active"
            alert.informativeText = """
            MosaicPlay plays .mp4, .mov, and .m4v natively, and automatically uses your installed FFmpeg to play .mkv, .webm, .avi, .wmv, .flv, .ts, and other formats.

            Binary: \(ffmpegPath)
            Version: \(versionLine)
            Converted Cache: \(stats.fileCount) file\(stats.fileCount == 1 ? "" : "s") (\(mb))
            """
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Change FFmpeg Location…")
            if stats.fileCount > 0 {
                alert.addButton(withTitle: "Clear Cache")
            }

            let resp = alert.runModal()
            if resp == .alertSecondButtonReturn {
                return pickCustomFFmpegBinary(appIcon: appIcon)
            } else if resp == .alertThirdButtonReturn {
                FFmpegTranscoder.clearCache()
            }
            return false
        } else {
            alert.messageText = missingFormatHint != nil
                ? "Install Optional FFmpeg to Play \(missingFormatHint!)"
                : "Optional FFmpeg Support: Not Installed"
            alert.informativeText = """
            MosaicPlay plays .mp4, .mov, .m4v, and .3gp natively with Apple AVFoundation.

            To also play .mkv, .webm, .avi, .wmv, .flv, .ts, and other formats, install FFmpeg via Homebrew in Terminal:
              brew install ffmpeg

            Or if you already downloaded a standalone ffmpeg binary, click "Locate ffmpeg…" below.
            """
            alert.addButton(withTitle: "Copy \"brew install ffmpeg\"")
            alert.addButton(withTitle: "Locate ffmpeg…")
            alert.addButton(withTitle: "OK")

            let resp = alert.runModal()
            if resp == .alertFirstButtonReturn {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString("brew install ffmpeg", forType: .string)
                return false
            } else if resp == .alertSecondButtonReturn {
                return pickCustomFFmpegBinary(appIcon: appIcon)
            }
            return false
        }
    }

    private static func pickCustomFFmpegBinary(appIcon: NSImage?) -> Bool {
        let panel = NSOpenPanel()
        panel.title = "Locate ffmpeg Executable"
        panel.prompt = "Select"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        if FileManager.default.fileExists(atPath: "/opt/homebrew/bin") {
            panel.directoryURL = URL(fileURLWithPath: "/opt/homebrew/bin")
        }

        guard panel.runModal() == .OK, let url = panel.url else { return false }
        let path = url.path

        guard FileManager.default.isExecutableFile(atPath: path),
              let ver = FFmpegTranscoder.readVersion(at: path),
              ver.lowercased().hasPrefix("ffmpeg version") else {
            let err = NSAlert()
            err.alertStyle = .warning
            if let appIcon { err.icon = appIcon }
            err.messageText = "Not a Valid FFmpeg Executable"
            err.informativeText = "The selected file could not be verified as an executable ffmpeg binary."
            err.addButton(withTitle: "OK")
            err.runModal()
            return false
        }

        UserDefaults.standard.set(path, forKey: FFmpegTranscoder.customPathDefaultsKey)
        return true
    }
}
