import Combine
import CommonCrypto
import CryptoKit
import Foundation
import Network
#if canImport(UIKit)
import UIKit
#endif

public enum VideoCacheError: Error, LocalizedError, Sendable {
    case emptyStream
    case invalidContent
    case invalidPlaylist
    case encryptedPlaylist
    case decryptionFailed
    case byteRangeUnsupported
    case missingCachedFile
    case writeFailed

    public var errorDescription: String? {
        switch self {
        case .emptyStream: "当前没有可缓存的视频地址。"
        case .invalidContent: "服务器返回的不是视频内容。"
        case .invalidPlaylist: "视频播放列表无法解析。"
        case .encryptedPlaylist: "该视频使用 DRM 加密（SAMPLE-AES / FairPlay），暂不支持离线缓存。"
        case .decryptionFailed: "加密视频解密失败，可能密钥无效或已过期。"
        case .byteRangeUnsupported: "按分片范围索引的视频暂不支持离线缓存。"
        case .missingCachedFile: "缓存文件不存在，可能已被系统清理。"
        case .writeFailed: "无法写入视频缓存文件。"
        }
    }
}

/// 正在后台执行的视频缓存任务；退出视频页不会取消，可在「整书离线」查看或取消。
public struct VideoCacheTask: Identifiable, Equatable, Sendable {
    public let id: String
    public let bookURL: String
    public let bookName: String
    public let chapterURL: String
    public let chapterTitle: String
    public var progress: Double
    public let startedAt: TimeInterval

    public var displayTitle: String {
        if chapterTitle.isEmpty { return bookName }
        return chapterTitle
    }

    public var displaySubtitle: String {
        bookName.isEmpty ? chapterTitle : bookName
    }

    public init(id: String, bookURL: String, bookName: String, chapterURL: String, chapterTitle: String,
                progress: Double = 0, startedAt: TimeInterval = 0) {
        self.id = id
        self.bookURL = bookURL
        self.bookName = bookName
        self.chapterURL = chapterURL
        self.chapterTitle = chapterTitle
        self.progress = progress
        self.startedAt = startedAt
    }
}

public struct VideoCacheRecord: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let bookURL: String
    public let bookName: String
    public let origin: String?
    public let chapterURL: String
    public let chapterTitle: String
    public let relativePath: String
    public let isHLS: Bool
    public let byteCount: Int64
    public let fileCount: Int
    public let createdAt: TimeInterval

    public var displayTitle: String {
        if chapterTitle.isEmpty { return bookName }
        return chapterTitle
    }

    public var displaySubtitle: String {
        bookName.isEmpty ? chapterTitle : bookName
    }
}

/// 视频离线缓存：直链视频保存为本地文件；HLS（m3u8）下载全部分片并重写清单，
/// 播放时通过仅监听 127.0.0.1 的临时 HTTP 服务提供本地分片，避免 AVPlayer 不支持本地 m3u8 的限制。
@MainActor
public final class VideoCacheStore: ObservableObject {
    public static let shared = VideoCacheStore()

    @Published public private(set) var records: [VideoCacheRecord] = []
    @Published public private(set) var tasks: [VideoCacheTask] = []

    public let baseDirectory: URL
    private var loaded = false
    private var server: LocalHTTPServer?
    private var serverPort: UInt16?
    private var runningJobs: [String: RunningJob] = [:]
    private var taskErrors: [String: String] = [:]
#if canImport(UIKit)
    private var backgroundAssertion: UIBackgroundTaskIdentifier = .invalid
#endif

    private struct RunningJob {
        let worker: Task<TransferResult, Error>
        let monitor: Task<Void, Never>
    }

    private struct IndexFile: Codable {
        var records: [VideoCacheRecord] = []
    }

    public init(baseDirectory: URL? = nil) {
        let base = baseDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado", isDirectory: true)
            .appendingPathComponent("VideoCache", isDirectory: true)
        self.baseDirectory = base
        loadIfNeeded()
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        let file = baseDirectory.appendingPathComponent("index.json")
        guard let data = try? Data(contentsOf: file),
              let index = try? JSONDecoder().decode(IndexFile.self, from: data) else { return }
        records = index.records.sorted { $0.createdAt > $1.createdAt }
    }

    private func persist() throws {
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(IndexFile(records: records))
        try data.write(to: baseDirectory.appendingPathComponent("index.json"), options: .atomic)
    }

    public func record(bookURL: String, chapterURL: String) -> VideoCacheRecord? {
        loadIfNeeded()
        let id = Self.recordID(bookURL: bookURL, chapterURL: chapterURL)
        return records.first { $0.id == id }
    }

    public func totalBytes(for records: [VideoCacheRecord]) -> Int64 {
        records.reduce(0) { $0 + $1.byteCount }
    }

    public func task(bookURL: String, chapterURL: String) -> VideoCacheTask? {
        let id = Self.recordID(bookURL: bookURL, chapterURL: chapterURL)
        return tasks.first { $0.id == id }
    }

    public func taskError(bookURL: String, chapterURL: String) -> String? {
        taskErrors[Self.recordID(bookURL: bookURL, chapterURL: chapterURL)]
    }

    public func clearTaskError(bookURL: String, chapterURL: String) {
        taskErrors.removeValue(forKey: Self.recordID(bookURL: bookURL, chapterURL: chapterURL))
    }

    /// 在后台开始缓存视频；任务由缓存仓库持有，离开视频播放页不会中断，进度同步到状态条与「整书离线」页。
    @discardableResult
    public func enqueue(stream: ResolvedVideoStream, book: Book, chapter: BookChapter) throws -> VideoCacheTask? {
        loadIfNeeded()
        guard stream.url.scheme?.lowercased() == "http" || stream.url.scheme?.lowercased() == "https" else {
            throw VideoCacheError.emptyStream
        }
        let id = Self.recordID(bookURL: book.bookUrl, chapterURL: chapter.url)
        if records.contains(where: { $0.id == id }) { return nil }
        if let existing = tasks.first(where: { $0.id == id }) { return existing }
        taskErrors.removeValue(forKey: id)
        let descriptor = VideoCacheTask(
            id: id, bookURL: book.bookUrl, bookName: book.name,
            chapterURL: chapter.url, chapterTitle: chapter.title,
            progress: 0, startedAt: Date().timeIntervalSince1970
        )
        tasks.insert(descriptor, at: 0)
        CacheActivityCenter.shared.update(
            kind: .video, id: id, title: descriptor.displayTitle,
            detail: "视频缓存", progress: 0
        )
        let base = baseDirectory
        let relay: @Sendable (Double) -> Void = { [weak self] value in
            Task { @MainActor in self?.updateTaskProgress(id: id, value: value) }
        }
        let worker = Task.detached(priority: .utility) {
            try await Self.transfer(stream: stream, id: id, baseDirectory: base, onProgress: relay)
        }
        let monitor = Task { @MainActor [weak self] in
            do {
                let result = try await worker.value
                try Task.checkCancellation()
                guard let self, self.runningJobs[id] != nil else { return }
                let record = VideoCacheRecord(
                    id: id, bookURL: book.bookUrl, bookName: book.name, origin: book.origin,
                    chapterURL: chapter.url, chapterTitle: chapter.title,
                    relativePath: result.relativePath, isHLS: result.isHLS,
                    byteCount: result.byteCount, fileCount: result.fileCount,
                    createdAt: Date().timeIntervalSince1970
                )
                self.runningJobs[id] = nil
                self.tasks.removeAll { $0.id == id }
                self.records.removeAll { $0.id == id }
                self.records.insert(record, at: 0)
                try? self.persist()
                CacheActivityCenter.shared.finish(kind: .video, id: id)
                self.endBackgroundAssertionIfNeeded()
            } catch {
                guard let self else { return }
                let cancelled = Task.isCancelled || error is CancellationError
                if self.runningJobs[id] != nil {
                    self.runningJobs[id] = nil
                    if !cancelled { self.taskErrors[id] = error.localizedDescription }
                } else if !cancelled {
                    self.taskErrors[id] = error.localizedDescription
                }
                self.tasks.removeAll { $0.id == id }
                CacheActivityCenter.shared.finish(kind: .video, id: id)
                self.endBackgroundAssertionIfNeeded()
            }
        }
        runningJobs[id] = RunningJob(worker: worker, monitor: monitor)
        beginBackgroundAssertionIfNeeded()
        return descriptor
    }

    public func cancel(id: String) {
        if let job = runningJobs.removeValue(forKey: id) {
            job.worker.cancel()
            job.monitor.cancel()
        }
        tasks.removeAll { $0.id == id }
        taskErrors.removeValue(forKey: id)
        CacheActivityCenter.shared.finish(kind: .video, id: id)
        endBackgroundAssertionIfNeeded()
    }

    public func cancel(bookURL: String, chapterURL: String) {
        cancel(id: Self.recordID(bookURL: bookURL, chapterURL: chapterURL))
    }

    /// 切换模块时停止全部后台视频缓存任务。
    public func cancelAll() {
        for id in Array(runningJobs.keys) { cancel(id: id) }
    }

    private func updateTaskProgress(id: String, value: Double) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        let progress = min(max(value, 0), 1)
        tasks[index].progress = progress
        let task = tasks[index]
        CacheActivityCenter.shared.update(
            kind: .video, id: id, title: task.displayTitle,
            detail: "视频缓存", progress: progress
        )
    }

    public func cache(
        stream: ResolvedVideoStream,
        book: Book,
        chapter: BookChapter,
        progress: @escaping @MainActor @Sendable (Double) -> Void
    ) async throws -> VideoCacheRecord {
        loadIfNeeded()
        guard stream.url.scheme?.lowercased() == "http" || stream.url.scheme?.lowercased() == "https" else {
            throw VideoCacheError.emptyStream
        }
        let id = Self.recordID(bookURL: book.bookUrl, chapterURL: chapter.url)
        let base = baseDirectory
        let relay: @Sendable (Double) -> Void = { value in
            Task { @MainActor in progress(value) }
        }
        let result = try await Task.detached(priority: .utility) {
            try await Self.transfer(stream: stream, id: id, baseDirectory: base, onProgress: relay)
        }.value
        guard !Task.isCancelled else { throw CancellationError() }
        let record = VideoCacheRecord(
            id: id, bookURL: book.bookUrl, bookName: book.name, origin: book.origin,
            chapterURL: chapter.url, chapterTitle: chapter.title,
            relativePath: result.relativePath, isHLS: result.isHLS,
            byteCount: result.byteCount, fileCount: result.fileCount,
            createdAt: Date().timeIntervalSince1970
        )
        records.removeAll { $0.id == id }
        records.insert(record, at: 0)
        try persist()
        progress(1)
        return record
    }

    public func remove(id: String) {
        loadIfNeeded()
        cancel(id: id)
        records.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: baseDirectory.appendingPathComponent(id))
        try? persist()
    }

    public func remove(bookURL: String, chapterURL: String) {
        remove(id: Self.recordID(bookURL: bookURL, chapterURL: chapterURL))
    }

    /// 返回可直接交给 AVPlayer 的本地播放地址；HLS 缓存通过本地回环地址提供并支持 Range 请求。
    public func localStream(bookURL: String, chapterURL: String) async -> ResolvedVideoStream? {
        guard let record = record(bookURL: bookURL, chapterURL: chapterURL) else { return nil }
        return await localStream(for: record)
    }

    public func localStream(for record: VideoCacheRecord) async -> ResolvedVideoStream? {
        let directory = baseDirectory.appendingPathComponent(record.id, isDirectory: true)
        let file = directory.appendingPathComponent(record.relativePath)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        if !record.isHLS {
            return ResolvedVideoStream(url: file)
        }
        do {
            let port = try await ensureServer()
            guard let url = URL(string: "http://127.0.0.1:\(port)/cached/\(record.id)/\(record.relativePath)") else { return nil }
            return ResolvedVideoStream(url: url)
        } catch {
            return nil
        }
    }

    public func exportURL(for record: VideoCacheRecord) throws -> URL {
        let directory = baseDirectory.appendingPathComponent(record.id, isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else { throw VideoCacheError.missingCachedFile }
        let title = record.chapterTitle.isEmpty ? record.bookName : record.chapterTitle
        if record.isHLS {
            return try MediaArchive.zipDirectory(directory, title: title)
        }
        let source = directory.appendingPathComponent(record.relativePath)
        guard FileManager.default.fileExists(atPath: source.path) else { throw VideoCacheError.missingCachedFile }
        let exportDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LegadoVideoExport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        let ext = source.pathExtension
        let name = MediaArchive.sanitizedFilename(title, fallback: "视频") + (ext.isEmpty ? "" : "." + ext)
        let destination = exportDir.appendingPathComponent(name)
        try FileManager.default.copyItem(at: source, to: destination)
        return destination
    }

    private func beginBackgroundAssertionIfNeeded() {
#if canImport(UIKit)
        guard backgroundAssertion == .invalid, !runningJobs.isEmpty else { return }
        backgroundAssertion = UIApplication.shared.beginBackgroundTask(withName: "VideoCache") { [weak self] in
            Task { @MainActor in self?.endBackgroundAssertion() }
        }
#endif
    }

    private func endBackgroundAssertionIfNeeded() {
        guard runningJobs.isEmpty else { return }
#if canImport(UIKit)
        endBackgroundAssertion()
#endif
    }

#if canImport(UIKit)
    private func endBackgroundAssertion() {
        guard backgroundAssertion != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundAssertion)
        backgroundAssertion = .invalid
    }
#endif

    public func stopServer() async {
        let current = server
        server = nil
        serverPort = nil
        await current?.stop()
    }

    private func ensureServer() async throws -> UInt16 {
        if let port = serverPort, server != nil { return port }
        let root = baseDirectory
        let handler: LocalHTTPServer.Handler = { request in
            guard request.method == "GET" || request.method == "HEAD" else {
                return LocalHTTPResponse.empty(statusCode: 405)
            }
            let prefix = "/cached/"
            guard request.path.hasPrefix(prefix) else { return LocalHTTPResponse.empty(statusCode: 404) }
            let relative = String(request.path.dropFirst(prefix.count))
            guard !relative.isEmpty, !relative.split(separator: "/").contains(where: { $0 == ".." }) else {
                return LocalHTTPResponse.empty(statusCode: 404)
            }
            let file = root.appendingPathComponent(relative)
            guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else {
                return LocalHTTPResponse.empty(statusCode: 404)
            }
            let type = Self.mimeType(for: file.pathExtension.lowercased())
            var headers = ["Content-Type": type, "Accept-Ranges": "bytes"]
            if request.method == "HEAD" {
                headers["Content-Length"] = "\(data.count)"
                return LocalHTTPResponse(statusCode: 200, headers: headers, body: Data())
            }
            if let header = request.header("range"), let range = Self.parseRange(header, total: data.count) {
                headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(data.count)"
                return LocalHTTPResponse(statusCode: 206, headers: headers, body: data.subdata(in: range))
            }
            return LocalHTTPResponse(statusCode: 200, headers: headers, body: data)
        }
        let server = LocalHTTPServer(handler: handler)
        let port = try await server.start(port: 0, loopbackOnly: true)
        self.server = server
        serverPort = port
        return port
    }

    private nonisolated static func parseRange(_ header: String, total: Int) -> Range<Int>? {
        guard total > 0 else { return nil }
        let value = header.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard value.hasPrefix("bytes=") else { return nil }
        let spec = String(value.dropFirst("bytes=".count)).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        if parts[0].isEmpty {
            guard let suffix = Int(parts[1]), suffix > 0 else { return nil }
            let start = max(0, total - suffix)
            return start..<total
        }
        guard let start = Int(parts[0]), start >= 0, start < total else { return nil }
        let end = parts[1].isEmpty ? total - 1 : min(Int(parts[1]) ?? total - 1, total - 1)
        guard end >= start else { return nil }
        return start..<(end + 1)
    }

    private nonisolated static func mimeType(for ext: String) -> String {
        switch ext {
        case "m3u8": "application/vnd.apple.mpegurl"
        case "ts": "video/mp2t"
        case "m4s", "mp4": "video/mp4"
        case "mov": "video/quicktime"
        case "m4v": "video/x-m4v"
        case "aac": "audio/aac"
        case "mp3": "audio/mpeg"
        default: "application/octet-stream"
        }
    }

    private nonisolated static func recordID(bookURL: String, chapterURL: String) -> String {
        let digest = SHA256.hash(data: Data("\(bookURL)|\(chapterURL)".utf8))
        return digest.prefix(24).map { String(format: "%02x", $0) }.joined()
    }

    private struct TransferResult: Sendable {
        let relativePath: String
        let isHLS: Bool
        let byteCount: Int64
        let fileCount: Int
    }

    private nonisolated static func transfer(
        stream: ResolvedVideoStream,
        id: String,
        baseDirectory: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> TransferResult {
        let manager = FileManager.default
        try manager.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let staging = baseDirectory.appendingPathComponent(".staging-\(id)-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: staging) }
        let lower = stream.url.absoluteString.lowercased()
        let isHLS = stream.url.pathExtension.lowercased() == "m3u8" || lower.contains(".m3u8?") || lower.contains("/m3u8")
        let result: TransferResult
        if isHLS {
            let downloaded = try await downloadHLS(stream: stream, staging: staging, onProgress: onProgress)
            result = TransferResult(relativePath: "index.m3u8", isHLS: true,
                                    byteCount: downloaded.bytes, fileCount: downloaded.files)
        } else {
            var ext = stream.url.pathExtension.lowercased()
            if ext.isEmpty || ext.count > 5 { ext = "mp4" }
            let name = "video.\(ext)"
            let destination = staging.appendingPathComponent(name)
            let bytes = try await downloadFile(url: stream.url, headers: stream.headers, destination: destination) { fraction in
                onProgress(fraction)
            }
            result = TransferResult(relativePath: name, isHLS: false, byteCount: bytes, fileCount: 1)
        }
        try Task.checkCancellation()
        let final = baseDirectory.appendingPathComponent(id, isDirectory: true)
        if manager.fileExists(atPath: final.path) {
            try manager.removeItem(at: final)
        }
        try manager.moveItem(at: staging, to: final)
        onProgress(1)
        return result
    }

    private nonisolated static func downloadFile(
        url: URL,
        headers: [String: String],
        destination: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Int64 {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let response = try await URLSessionHTTPTransport.shared.stream(for: request)
        let contentType = response.headers.first { $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame }?
            .value.lowercased() ?? ""
        if contentType.contains("text/html") || contentType.contains("application/json") {
            throw VideoCacheError.invalidContent
        }
        let manager = FileManager.default
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard manager.createFile(atPath: destination.path, contents: nil) else { throw VideoCacheError.writeFailed }
        let handle = try FileHandle(forWritingTo: destination)
        var received: Int64 = 0
        var lastReported = -1.0
        do {
            for try await chunk in response.chunks {
                try Task.checkCancellation()
                guard !chunk.isEmpty else { continue }
                if received == 0 {
                    let leading = String(decoding: chunk.prefix(160), as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if leading.hasPrefix("<!doctype") || leading.hasPrefix("<html") {
                        throw VideoCacheError.invalidContent
                    }
                }
                try handle.write(contentsOf: chunk)
                received += Int64(chunk.count)
                let expected = response.expectedContentLength ?? 0
                if expected > 0 {
                    let fraction = min(0.99, Double(received) / Double(expected))
                    if fraction - lastReported >= 0.01 {
                        lastReported = fraction
                        onProgress(fraction)
                    }
                }
            }
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        guard received > 0 else { throw VideoCacheError.invalidContent }
        return received
    }

    /// 下载 HLS 媒体播放列表及其分片；支持 AES-128 加密（下载密钥后解密分片并重写为明文清单）。
    private nonisolated static func downloadHLS(
        stream: ResolvedVideoStream,
        staging: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> (bytes: Int64, files: Int) {
        var playlistURL = stream.url
        var text = try await fetchPlaylist(url: playlistURL, headers: stream.headers)
        // 主播放列表只负责列出清晰度，取带宽最高的一路再下载其媒体分片。
        if let variant = bestVariant(in: text, baseURL: playlistURL) {
            playlistURL = variant
            text = try await fetchPlaylist(url: playlistURL, headers: stream.headers)
        }
        guard text.contains("#EXTM3U") else { throw VideoCacheError.invalidPlaylist }
        let rawLines = text.components(separatedBy: .newlines)
        var mediaSequence = 0
        for line in rawLines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.uppercased().hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                let value = trimmed.split(separator: ":", maxSplits: 1).last.map(String.init) ?? ""
                mediaSequence = Int(value.trimmingCharacters(in: .whitespaces)) ?? 0
            }
            if trimmed.uppercased().hasPrefix("#EXT-X-BYTERANGE") { throw VideoCacheError.byteRangeUnsupported }
        }
        let segmentLines = rawLines.filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && !trimmed.hasPrefix("#")
        }
        let total = max(segmentLines.count, 1)
        let manager = FileManager.default
        let segmentsDirectory = staging.appendingPathComponent("segments", isDirectory: true)
        try manager.createDirectory(at: segmentsDirectory, withIntermediateDirectories: true)
        var output: [String] = []
        var segmentIndex = 0
        var initIndex = 0
        var downloaded = 0
        var bytes: Int64 = 0
        var lastReported = -1.0
        var pendingMap = true
        var keyCache: [String: Data] = [:]

        func downloadSegment(
            _ raw: String,
            name: String,
            key: HLSKey?,
            sequence: Int,
            lenient: Bool = false
        ) async throws {
            guard let resolved = URL(string: raw, relativeTo: playlistURL)?.absoluteURL else {
                throw VideoCacheError.invalidPlaylist
            }
            let scheme = resolved.scheme?.lowercased() ?? ""
            guard scheme == "http" || scheme == "https" else { throw VideoCacheError.invalidPlaylist }
            let destination = segmentsDirectory.appendingPathComponent(name)
            let size = try await downloadFile(url: resolved, headers: stream.headers, destination: destination) { _ in }
            if let key {
                let cacheKey = key.url.absoluteString
                let keyData: Data
                if let cached = keyCache[cacheKey] {
                    keyData = cached
                } else {
                    let fetched = try await fetchKeyData(key, headers: stream.headers)
                    keyCache[cacheKey] = fetched
                    keyData = fetched
                }
                let encrypted = try Data(contentsOf: destination)
                let iv = key.iv ?? sequenceIV(sequence)
                if let decrypted = try? decryptAES128(encrypted, key: keyData, iv: iv) {
                    try decrypted.write(to: destination, options: .atomic)
                    bytes += Int64(decrypted.count)
                } else if lenient {
                    // 部分流的初始化分片并不加密，解密失败时保留原始内容。
                    bytes += size
                } else {
                    throw VideoCacheError.decryptionFailed
                }
            } else {
                bytes += size
            }
            downloaded += 1
            let fraction = min(0.99, Double(downloaded) / Double(total + (pendingMap ? 1 : 0)))
            if fraction - lastReported >= 0.01 {
                lastReported = fraction
                onProgress(fraction)
            }
        }

        var currentKey: HLSKey?
        var segmentSequence = mediaSequence
        for line in rawLines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let upper = trimmed.uppercased()
            if upper.hasPrefix("#EXT-X-KEY:") {
                let attributes = parseHLSAttributes(trimmed)
                let method = (attributes["METHOD"] ?? "NONE").uppercased()
                if method == "NONE" {
                    currentKey = nil
                } else if method == "AES-128" {
                    guard let rawURI = attributes["URI"],
                          let keyURL = URL(string: rawURI, relativeTo: playlistURL)?.absoluteURL else {
                        throw VideoCacheError.invalidPlaylist
                    }
                    let iv = attributes["IV"].flatMap { hexData($0) }
                    currentKey = HLSKey(url: keyURL, iv: iv)
                } else {
                    // SAMPLE-AES / SAMPLE-AES-CTR 等 DRM 方案无法用普通 AES 密钥解密。
                    throw VideoCacheError.encryptedPlaylist
                }
                // 分片解密后清单不再需要密钥声明。
                continue
            }
            if upper.hasPrefix("#EXT-X-SESSION-KEY:") { continue }
            if upper.hasPrefix("#EXT-X-MAP:") {
                pendingMap = false
                let attributes = parseHLSAttributes(trimmed)
                if let raw = attributes["URI"] {
                    let ext = URL(string: raw)?.pathExtension.lowercased() ?? ""
                    let name = "segments/init-\(String(format: "%03d", initIndex)).\(ext.isEmpty ? "mp4" : ext)"
                    initIndex += 1
                    try await downloadSegment(raw, name: String(name.dropFirst("segments/".count)),
                                              key: currentKey, sequence: segmentSequence, lenient: true)
                    output.append(trimmed.replacingOccurrences(of: "URI=\"\(raw)\"", with: "URI=\"\(name)\""))
                    continue
                }
            }
            if trimmed.isEmpty { output.append(""); continue }
            if trimmed.hasPrefix("#") { output.append(trimmed); continue }
            guard let resolved = URL(string: trimmed, relativeTo: playlistURL)?.absoluteURL else {
                throw VideoCacheError.invalidPlaylist
            }
            let rawExt = resolved.pathExtension.lowercased()
            let ext = ["ts", "m4s", "mp4", "aac", "mp3"].contains(rawExt) ? rawExt : "ts"
            let name = "seg-\(String(format: "%05d", segmentIndex)).\(ext)"
            segmentIndex += 1
            try await downloadSegment(trimmed, name: name, key: currentKey, sequence: segmentSequence)
            segmentSequence += 1
            output.append("segments/\(name)")
        }
        let rewritten = output.joined(separator: "\n")
        try rewritten.write(to: staging.appendingPathComponent("index.m3u8"), atomically: true, encoding: .utf8)
        try Task.checkCancellation()
        return (bytes, downloaded + 1)
    }

    private struct HLSKey: Sendable {
        let url: URL
        let iv: Data?
    }

    private nonisolated static func parseHLSAttributes(_ line: String) -> [String: String] {
        guard let colon = line.firstIndex(of: ":") else { return [:] }
        let body = line[line.index(after: colon)...]
        var result: [String: String] = [:]
        var key = ""
        var value = ""
        var inQuotes = false
        var readingKey = true
        for ch in body {
            if readingKey {
                if ch == "=" {
                    readingKey = false
                    value = ""
                } else {
                    key.append(ch)
                }
            } else if ch == "\"" {
                inQuotes.toggle()
            } else if ch == "," && !inQuotes {
                result[key.trimmingCharacters(in: .whitespaces)] = value.trimmingCharacters(in: .whitespaces)
                key = ""
                value = ""
                readingKey = true
            } else {
                value.append(ch)
            }
        }
        if !readingKey {
            result[key.trimmingCharacters(in: .whitespaces)] = value.trimmingCharacters(in: .whitespaces)
        }
        return result
    }

    private nonisolated static func fetchKeyData(
        _ key: HLSKey,
        headers: [String: String]
    ) async throws -> Data {
        var request = URLRequest(url: key.url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let response = try await URLSessionHTTPTransport.shared.data(for: request)
        guard (200..<300).contains(response.statusCode) else { throw VideoCacheError.encryptedPlaylist }
        let raw = response.data
        let decoded: Data?
        if raw.count == 16 {
            decoded = raw
        } else {
            let text = String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            decoded = hexData(text) ?? Data(base64Encoded: text)
        }
        guard let keyData = decoded, keyData.count == 16 else { throw VideoCacheError.decryptionFailed }
        return keyData
    }

    private nonisolated static func hexData(_ raw: String) -> Data? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("0x") { text = String(text.dropFirst(2)) }
        guard text.count == 32 else { return nil }
        var data = Data(capacity: 16)
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }

    private nonisolated static func sequenceIV(_ sequence: Int) -> Data {
        var value = UInt64(max(sequence, 0)).bigEndian
        var data = Data(count: 16 - MemoryLayout<UInt64>.size)
        withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        return data
    }

    private nonisolated static func decryptAES128(_ data: Data, key: Data, iv: Data) throws -> Data {
        guard data.count > 0, data.count % 16 == 0, key.count == 16, iv.count == 16 else {
            throw VideoCacheError.decryptionFailed
        }
        func run(options: CCOptions) -> Data? {
            var output = Data(count: data.count + 16)
            var outLength = 0
            let keyBytes = [UInt8](key)
            let ivBytes = [UInt8](iv)
            let status: CCCryptorStatus = output.withUnsafeMutableBytes { outPtr in
                data.withUnsafeBytes { dataPtr in
                    CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), options,
                            keyBytes, 16, ivBytes,
                            dataPtr.baseAddress, data.count,
                            outPtr.baseAddress, outPtr.count, &outLength)
                }
            }
            guard status == kCCSuccess else { return nil }
            output.removeSubrange(outLength..<output.count)
            return output
        }
        if let decrypted = run(options: CCOptions(kCCOptionPKCS7Padding)) { return decrypted }
        if let decrypted = run(options: 0) { return decrypted }
        throw VideoCacheError.decryptionFailed
    }

    private nonisolated static func fetchPlaylist(url: URL, headers: [String: String]) async throws -> String {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let response = try await URLSessionHTTPTransport.shared.data(for: request)
        let text = response.decodedText
        guard text.contains("#EXTM3U") else { throw VideoCacheError.invalidPlaylist }
        return text
    }

    private nonisolated static func bestVariant(in text: String, baseURL: URL) -> URL? {
        let lines = text.components(separatedBy: .newlines)
        var best: (bandwidth: Int, url: URL)?
        var index = 0
        while index < lines.count {
            let line = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("#EXT-X-STREAM-INF:"), index + 1 < lines.count {
                var bandwidth = 0
                if let range = line.range(of: "BANDWIDTH=") {
                    let tail = line[range.upperBound...]
                    let digits = tail.prefix(while: \.isNumber)
                    bandwidth = Int(digits) ?? 0
                }
                var next = index + 1
                while next < lines.count, lines[next].trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#") || lines[next].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    next += 1
                }
                if next < lines.count,
                   let url = URL(string: lines[next].trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: baseURL)?.absoluteURL {
                    if best == nil || bandwidth > (best?.bandwidth ?? 0) { best = (bandwidth, url) }
                }
                index = next
            }
            index += 1
        }
        return best?.url
    }
}
