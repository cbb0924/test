import Combine
import Foundation
import CryptoKit
import SwiftSoup
#if canImport(UIKit)
import UIKit
#endif

public enum AudioPlayMode: Int, Codable, CaseIterable, Identifiable, Sendable {
    case listEndStop = 0
    case singleLoop = 1
    case random = 2
    case listLoop = 3

    public init(rawPreference: Int) {
        self = Self(rawValue: rawPreference) ?? .listEndStop
    }

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .listEndStop: "顺序播放"
        case .singleLoop: "单章循环"
        case .random: "随机播放"
        case .listLoop: "列表循环"
        }
    }

    public var systemImage: String {
        switch self {
        case .listEndStop: "list.number"
        case .singleLoop: "repeat.1"
        case .random: "shuffle"
        case .listLoop: "repeat"
        }
    }

    public func next() -> AudioPlayMode {
        Self(rawPreference: rawValue + 1)
    }

    /// Returns playable audio chapter indices in book order, excluding volume
    /// headings and standalone subtitle/lyric track entries.
    public static func playableChapterIndices(in chapters: [BookChapter]) -> [Int] {
        chapters.indices.filter { !chapters[$0].isVolume && !chapters[$0].isStandaloneAudioSubtitle }
    }

    /// The caller supplies playable chapter indices in book order, omitting volume headings.
    public func nextChapterIndex(
        current: Int, readableIndices: [Int], randomIndex: ((Int) -> Int)? = nil
    ) -> Int? {
        guard let first = readableIndices.first else { return nil }
        switch self {
        case .listEndStop:
            return readableIndices.first { $0 > current }
        case .singleLoop:
            if readableIndices.contains(current) { return current }
            return readableIndices.first { $0 > current } ?? first
        case .random:
            let alternatives = readableIndices.filter { $0 != current }
            guard !alternatives.isEmpty else { return first }
            let index = randomIndex?(alternatives.count) ?? Int.random(in: alternatives.indices)
            return alternatives[alternatives.indices.contains(index) ? index : 0]
        case .listLoop:
            return readableIndices.first { $0 > current } ?? first
        }
    }
}

public struct AudioStreamRequest: Hashable, Sendable {
    public let url: URL
    public let headers: [String: String]

    public init(url: URL, headers: [String: String] = [:]) {
        self.url = url
        self.headers = headers
    }
}

/// AVQueuePlayer reports time relative to its current item. Only cross a
/// segment boundary once its duration is known, even if later items load first.
struct AudioChapterTimeline: Sendable {
    private var lengths: [TimeInterval]

    init(count: Int = 0) {
        lengths = Array(repeating: 0, count: count)
    }

    var knownPrefix: TimeInterval { lengths.prefix(while: { $0 > 0 }).reduce(0, +) }
    var duration: TimeInterval? {
        guard !lengths.isEmpty, !lengths.contains(0) else { return nil }
        return lengths.reduce(0, +)
    }

    @discardableResult
    mutating func measure(_ seconds: TimeInterval, at index: Int) -> Bool {
        guard lengths.indices.contains(index), seconds.isFinite, seconds > 0, lengths[index] != seconds else { return false }
        lengths[index] = seconds
        return true
    }

    func length(at index: Int) -> TimeInterval { lengths[index] }

    func chapterTime(segment: Int, offset: TimeInterval) -> TimeInterval {
        lengths.prefix(segment).reduce(0, +) + max(0, offset)
    }

    func location(at seconds: TimeInterval) -> (index: Int, offset: TimeInterval)? {
        guard seconds.isFinite, !lengths.isEmpty else { return nil }
        var offset = max(0, seconds)
        for (index, length) in lengths.enumerated() {
            if length == 0 || offset < length { return (index, offset) }
            if index == lengths.count - 1 { return (index, length) }
            offset -= length
        }
        return nil
    }
}

public extension BookChapter {
    var audioLyric: String? {
        guard let variable, case .object(let fields) = try? JSONValue.decode(data: Data(variable.utf8)),
              case .string(let lyric) = fields["lyric"],
              !lyric.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return lyric
    }

    /// True when the chapter URL directly points to a standalone subtitle/lyric
    /// file (such as `.vtt`, `.srt`, `.lrc`) rather than an audio stream.
    var isStandaloneAudioSubtitle: Bool {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let address = LegadoURLBuilder().splitOptions(trimmed).first?.url ?? trimmed
        let base = URL(string: baseUrl.isEmpty ? "https://audio.invalid/" : baseUrl)
        guard let parsed = URL(string: address, relativeTo: base)?.absoluteURL else { return false }
        return AudioBookSourceResolver.isStandaloneSubtitleURL(parsed)
    }
}

public struct AudioBookSourceResolver: Sendable {
    private static let subtitleExtensions: Set<String> = ["vtt", "srt", "lrc", "ass", "ssa", "ttml"]

    public init() {}

    public static func isStandaloneSubtitleURL(_ url: URL) -> Bool {
        subtitleExtensions.contains(url.pathExtension.lowercased())
    }

    public func resolveStreams(rawContent: String, chapter: BookChapter, source: BookSource) -> [AudioStreamRequest] {
        let trimmed = rawContent.trimmingCharacters(in: .whitespacesAndNewlines)
        let content = trimmed.isEmpty ? chapter.url.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
        let origin = httpURL(source.bookSourceUrl, relativeTo: nil)
        let base = httpURL(chapter.baseUrl, relativeTo: nil) ?? origin
        let defaults = (try? BookSourceHeaderResolver().resolve(source, includeLoginHeader: false)) ?? [:]
        let login = BookSourceRuntimeStore.shared.loginHeaders(sourceID: source.id)
        let userAgent = ApplicationSettingsStore.shared.settings.effectiveUserAgent
        let builder = LegadoURLBuilder()
        return addresses(in: content).compactMap { address in
            // These are rule results. Decode request options without evaluating the
            // returned URLs as new JavaScript or URL templates.
            for candidate in builder.splitOptions(address) {
                guard let url = httpURL(candidate.url, relativeTo: base),
                      !Self.isStandaloneSubtitleURL(url),
                      let overrides = inlineHeaders(candidate.options) else { continue }
                // Explicit source and segment headers can target a CDN. Login
                // state belongs only to the source that supplied it.
                let sameOrigin = origin.map { ReviewPageAddress.sameOrigin(url, $0) } == true
                var headers = ["User-Agent": userAgent]
                for layer in [defaults, sameOrigin ? login : [:], overrides] {
                    for (name, value) in layer {
                        if let key = headers.keys.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                            headers.removeValue(forKey: key)
                        }
                        headers[name] = value
                    }
                }
                return AudioStreamRequest(url: url, headers: headers)
            }
            return nil
        }
    }

    /// AVPlayer does not use the source's URLSession. Resolve cookie-jar
    /// entries for each segment's own URL just before handing it to the player.
    func playbackStreams(rawContent: String, chapter: BookChapter, source: BookSource,
                         policy: SourceNetworkPolicy = .shared) async -> [AudioStreamRequest] {
        var requests = resolveStreams(rawContent: rawContent, chapter: chapter, source: source)
        guard source.enabledCookieJar == true else { return requests }
        for index in requests.indices {
            guard !Task.isCancelled else { return [] }
            let request = requests[index]
            var headers = request.headers
            guard !headers.keys.contains(where: { $0.caseInsensitiveCompare("Cookie") == .orderedSame }) else { continue }
            let cookies = await policy.cookieHeader(sourceID: source.id, url: request.url)
            if !cookies.isEmpty {
                headers["Cookie"] = cookies
                requests[index] = AudioStreamRequest(url: request.url, headers: headers)
            }
        }
        return requests
    }

    /// 从音乐播放页提取 Base64 或 `<audio>` 标签中的直链，兼容书源规则变量名变更。
    public static func extractEmbeddedAudioURL(fromHTML html: String) -> String? {
        guard !html.isEmpty else { return nil }
        let fullRange = NSRange(html.startIndex..<html.endIndex, in: html)
        // 音乐站经常把变量从 let code 改为 const encodedUrl，且 Base64 中的 / 会被转义成 \/。
        let patterns = [
            #"(?i)(?:const|let|var)\s+(?:encodedUrl|code|audioUrl|playUrl|musicUrl)\s*=\s*["']((?:\\.|[^"'\\]){16,})["']"#,
            #"(?i)(?:encodedUrl|audioUrl|playUrl|musicUrl)\s*:\s*["']((?:\\.|[^"'\\]){16,})["']"#
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(in: html, range: fullRange) {
                guard let valueRange = Range(match.range(at: 1), in: html) else { continue }
                let unescaped = unescapeJavaScriptString(String(html[valueRange]))
                let cleaned = unescaped.filter { !$0.isWhitespace }
                if let decoded = decodeBase64URL(cleaned) { return decoded }
            }
        }
        let markup = extractAudioMarkup(html)
        if markup != html {
            return markup.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { $0.lowercased().hasPrefix("http://") || $0.lowercased().hasPrefix("https://") }
        }
        return nil
    }

    private static func unescapeJavaScriptString(_ value: String) -> String {
        guard value.contains("\\") else { return value }
        var result = ""
        let characters = Array(value)
        var index = 0
        while index < characters.count {
            let current = characters[index]
            guard current == "\\", index + 1 < characters.count else {
                result.append(current)
                index += 1
                continue
            }
            let next = characters[index + 1]
            switch next {
            case "/": result.append("/"); index += 2
            case "\\": result.append("\\"); index += 2
            case "\"": result.append("\""); index += 2
            case "'": result.append("'"); index += 2
            case "u" where index + 5 < characters.count:
                let hex = String(characters[(index + 2)...(index + 5)])
                if let scalar = UInt32(hex, radix: 16), let unicode = UnicodeScalar(scalar) {
                    result.unicodeScalars.append(unicode)
                    index += 6
                } else {
                    result.append(next)
                    index += 2
                }
            case "x" where index + 3 < characters.count:
                let hex = String(characters[(index + 2)...(index + 3)])
                if let scalar = UInt32(hex, radix: 16), let unicode = UnicodeScalar(scalar) {
                    result.unicodeScalars.append(unicode)
                    index += 4
                } else {
                    result.append(next)
                    index += 2
                }
            default:
                result.append(next)
                index += 2
            }
        }
        return result
    }

    private static func decodeBase64URL(_ value: String) -> String? {
        var normalized = value
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while normalized.count % 4 != 0 { normalized += "=" }
        guard let data = Data(base64Encoded: normalized),
              let decoded = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !decoded.contains(where: \.isNewline) else { return nil }
        var text = decoded
        if text.hasPrefix("//") { text = "https:" + text }
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else { return nil }
        return text
    }

    static func extractAudioMarkup(_ content: String) -> String {
        guard content.contains("<"),
              content.range(of: #"(?i)<(?:audio|source)\b"#, options: .regularExpression) != nil,
              let elements = try? SwiftSoup.parseBodyFragment(content).select("audio[src], source[src]").array() else {
            return content
        }
        return elements.compactMap { try? $0.attr("src") }.joined(separator: "\n")
    }

    private func addresses(in content: String) -> [String] {
        // Legado also represents a concatenated chapter as a JSON array of URLs.
        if content.hasPrefix("["), case .array(let segments) = try? JSONValue.decode(data: Data(content.utf8)) {
            return segments.compactMap {
                if case .string(let address) = $0 { return address }
                return nil
            }
        }
        return Self.extractAudioMarkup(content).split(whereSeparator: \.isNewline).map(String.init)
    }

    private func inlineHeaders(_ options: String) -> [String: String]? {
        if options.isEmpty { return [:] }
        guard case .object(let fields) = try? LegadoURLBuilder.decodeLenientJSON(options) else { return nil }
        guard var headers = fields["headers"] else { return [:] }
        if case .string(let json) = headers {
            guard let value = try? LegadoURLBuilder.decodeLenientJSON(json) else { return nil }
            headers = value
        }
        guard case .object(let values) = headers else { return nil }
        return values.mapValues(\.stringValue)
    }

    private func httpURL(_ address: String, relativeTo base: URL?) -> URL? {
        // URL(string:relativeTo:) accepts arbitrary prose as a relative path.
        guard !address.isEmpty, !address.hasPrefix("#"),
              address.contains("/") || address.contains(".") || address.contains("?"),
              !address.contains(where: { $0.isWhitespace || "<>\"{}\\".contains($0) }) else { return nil }
        var allowed = CharacterSet.urlFragmentAllowed
        allowed.insert(charactersIn: "%")
        let target = URL(string: address, relativeTo: base)
            ?? address.addingPercentEncoding(withAllowedCharacters: allowed).flatMap { URL(string: $0, relativeTo: base) }
        guard let url = target?.absoluteURL, let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host?.isEmpty == false else { return nil }
        return url
    }
}

public struct AudioCreditsPolicy: Sendable {
    public init() {}

    private func canSkipCredits(duration: Double, openCredits: Int, closeCredits: Int) -> Bool {
        duration.isFinite && duration > Double(max(0, openCredits)) + Double(max(0, closeCredits)) + 3
    }

    public func initialPlaybackSeconds(
        savedMilliseconds: Int, durationSeconds: Double?, openCredits: Int, closeCredits: Int
    ) -> Double {
        let saved = Double(max(0, savedMilliseconds)) / 1_000
        let opening = Double(max(0, openCredits))
        guard let duration = durationSeconds, duration.isFinite else { return saved > 0 ? saved : opening }
        let canSkip = canSkipCredits(duration: duration, openCredits: openCredits, closeCredits: closeCredits)
        let end = canSkip ? duration - Double(max(0, closeCredits)) : duration
        if saved > 0, saved < end { return saved }
        return canSkip ? opening : 0
    }

    public func shouldFinishEarly(
        currentSeconds: Double, durationSeconds: Double, openCredits: Int, closeCredits: Int
    ) -> Bool {
        guard closeCredits > 0, currentSeconds.isFinite,
              canSkipCredits(duration: durationSeconds, openCredits: openCredits, closeCredits: closeCredits) else { return false }
        return durationSeconds - currentSeconds <= Double(closeCredits)
    }
}

public struct LRCLyricLine: Hashable, Identifiable, Sendable {
    public let id: Int
    public let time: TimeInterval
    public let text: String

    public init(id: Int, time: TimeInterval, text: String) {
        self.id = id
        self.time = time
        self.text = text
    }
}

public struct LRCLyricParser: Sendable {
    private static let timestamp = try! NSRegularExpression(
        pattern: #"\[(?:([0-9]+):)?([0-9]+):([0-5][0-9](?:\.[0-9]{1,3})?)\]"#
    )

    public init() {}

    public func parse(_ raw: String) -> [LRCLyricLine] {
        var lines: [LRCLyricLine] = []
        for row in raw.split(whereSeparator: \.isNewline) {
            let line = String(row)
            let matches = Self.timestamp.matches(in: line, range: NSRange(line.startIndex..., in: line))
            guard let last = matches.last, let range = Range(last.range, in: line) else { continue }
            let text = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            for match in matches {
                func number(_ index: Int) -> Double {
                    guard let range = Range(match.range(at: index), in: line) else { return 0 }
                    return Double(line[range]) ?? 0
                }
                let time = number(1) * 3_600 + number(2) * 60 + number(3)
                if time.isFinite { lines.append(.init(id: lines.count, time: time, text: text)) }
            }
        }
        return lines.sorted { $0.time < $1.time }
    }

    public func activeIndex(at seconds: TimeInterval, in lines: [LRCLyricLine]) -> Int? {
        guard seconds.isFinite else { return nil }
        var low = 0
        var high = lines.count
        while low < high {
            let middle = low + (high - low) / 2
            if lines[middle].time <= seconds { low = middle + 1 }
            else { high = middle }
        }
        return low == 0 ? nil : low - 1
    }
}

/// 一条已缓存的音频记录；用于「整书离线」页统一展示与导出。
public struct AudioCacheEntry: Codable, Hashable, Identifiable, Sendable {
    /// 缓存目录名（缓存键的 SHA256 摘要）。
    public let id: String
    /// 原始缓存键（书 URL|章节 URL）；旧版未索引目录与摘要相同。
    public let key: String
    public var title: String
    public var bookName: String
    public var chapterTitle: String
    public var byteCount: Int64
    public var fileCount: Int
    public var createdAt: TimeInterval

    public var displayTitle: String {
        if !title.isEmpty { return title }
        if !chapterTitle.isEmpty { return chapterTitle }
        return bookName.isEmpty ? "音频缓存" : bookName
    }

    public var displaySubtitle: String {
        if !bookName.isEmpty, bookName != displayTitle { return bookName }
        return "\(fileCount) 个音频文件"
    }

    public init(id: String, key: String, title: String = "", bookName: String = "", chapterTitle: String = "",
                byteCount: Int64 = 0, fileCount: Int = 0, createdAt: TimeInterval = 0) {
        self.id = id
        self.key = key
        self.title = title
        self.bookName = bookName
        self.chapterTitle = chapterTitle
        self.byteCount = byteCount
        self.fileCount = fileCount
        self.createdAt = createdAt
    }
}

/// 正在后台执行的音频缓存任务；退出音乐播放页不会中断。
public struct AudioCacheTask: Identifiable, Equatable, Sendable {
    public let id: String
    public let key: String
    public let title: String
    public let bookName: String
    public let chapterTitle: String
    public var progress: Double
    public let startedAt: TimeInterval

    public var displayTitle: String {
        if !title.isEmpty { return title }
        if !chapterTitle.isEmpty { return chapterTitle }
        return bookName.isEmpty ? "音频缓存" : bookName
    }

    public var displaySubtitle: String {
        bookName.isEmpty ? "音频缓存" : bookName
    }

    public init(id: String, key: String, title: String, bookName: String, chapterTitle: String,
                progress: Double = 0, startedAt: TimeInterval = 0) {
        self.id = id
        self.key = key
        self.title = title
        self.bookName = bookName
        self.chapterTitle = chapterTitle
        self.progress = progress
        self.startedAt = startedAt
    }
}

/// 将当前音乐/听书章节的音频流缓存到本地，供播放页离线复用；缓存按书籍与章节地址区分。
@MainActor
public final class AudioTrackCache: ObservableObject {
    public enum CacheError: LocalizedError, Sendable {
        case emptyStreams
        case invalidAudio
        case emptyFile
        case writeFailed

        public var errorDescription: String? {
            switch self {
            case .emptyStreams: "当前没有可缓存的音频地址。"
            case .invalidAudio: "服务器返回的不是音频内容。"
            case .emptyFile: "缓存的音频文件为空。"
            case .writeFailed: "无法写入音频缓存文件。"
            }
        }
    }

    public static let shared = AudioTrackCache()

    @Published public private(set) var tasks: [AudioCacheTask] = []
    @Published public private(set) var taskErrors: [String: String] = [:]

    private let baseDirectory: URL
    private let transport: any StreamingHTTPTransport
    private var indexEntries: [AudioCacheEntry]?
    private var running: [String: Task<Void, Never>] = [:]
#if canImport(UIKit)
    private var backgroundAssertion: UIBackgroundTaskIdentifier = .invalid
#endif

    private var indexFile: URL { baseDirectory.appendingPathComponent("index.json") }

    public init(
        directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado", isDirectory: true)
            .appendingPathComponent("AudioCache", isDirectory: true),
        transport: any StreamingHTTPTransport = URLSessionHTTPTransport.shared
    ) {
        baseDirectory = directory
        self.transport = transport
    }

    public func cachedStreams(forKey key: String) -> [AudioStreamRequest]? {
        cachedStreams(inDirectory: cacheDirectory(forKey: key))
    }

    /// 按缓存目录名读取音频流，供旧版未索引目录直接播放。
    public func cachedStreams(inDirectory directory: URL) -> [AudioStreamRequest]? {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        let entries = urls.compactMap { url -> (Int, URL)? in
            guard let index = Int(url.deletingPathExtension().lastPathComponent), index >= 0 else { return nil }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true, (values?.fileSize ?? 0) > 0 else { return nil }
            return (index, url)
        }.sorted { $0.0 < $1.0 }
        guard !entries.isEmpty, entries.enumerated().allSatisfy({ $0.offset == $0.element.0 }) else { return nil }
        return entries.map { AudioStreamRequest(url: $0.1, headers: [:]) }
    }

    public func activeTask(forKey key: String) -> AudioCacheTask? {
        let id = Self.digest(key)
        return tasks.first { $0.id == id }
    }

    public func taskError(forKey key: String) -> String? {
        taskErrors[Self.digest(key)]
    }

    public func clearTaskError(forKey key: String) {
        taskErrors.removeValue(forKey: Self.digest(key))
    }

    /// 在后台开始缓存音频；任务由缓存仓库持有，退出播放页不会取消。
    public func startCaching(
        streams: [AudioStreamRequest],
        forKey key: String,
        title: String = "",
        bookName: String = "",
        chapterTitle: String = ""
    ) {
        guard !streams.isEmpty else { return }
        let id = Self.digest(key)
        if tasks.contains(where: { $0.id == id }) { return }
        taskErrors.removeValue(forKey: id)
        let descriptor = AudioCacheTask(
            id: id, key: key, title: title, bookName: bookName, chapterTitle: chapterTitle,
            progress: 0, startedAt: Date().timeIntervalSince1970
        )
        tasks.insert(descriptor, at: 0)
        CacheActivityCenter.shared.update(
            kind: .music, id: id, title: descriptor.displayTitle, detail: "音频缓存", progress: 0
        )
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await self.store(
                    streams: streams, forKey: key, title: title, bookName: bookName, chapterTitle: chapterTitle
                ) { [weak self] progress in
                    self?.updateTaskProgress(id: id, value: progress)
                }
                guard self.running[id] != nil else { return }
                self.running[id] = nil
                self.tasks.removeAll { $0.id == id }
                CacheActivityCenter.shared.finish(kind: .music, id: id)
                self.endBackgroundAssertionIfNeeded()
            } catch {
                guard self.running[id] != nil else { return }
                self.running[id] = nil
                self.tasks.removeAll { $0.id == id }
                CacheActivityCenter.shared.finish(kind: .music, id: id)
                self.endBackgroundAssertionIfNeeded()
                if !(error is CancellationError) && !Task.isCancelled {
                    self.taskErrors[id] = error.localizedDescription
                }
            }
        }
        running[id] = task
        beginBackgroundAssertionIfNeeded()
    }

    public func cancelCaching(forKey key: String) {
        let id = Self.digest(key)
        running.removeValue(forKey: id)?.cancel()
        tasks.removeAll { $0.id == id }
        taskErrors.removeValue(forKey: id)
        CacheActivityCenter.shared.finish(kind: .music, id: id)
        endBackgroundAssertionIfNeeded()
    }

    /// 切换模块时停止全部后台音频缓存任务。
    public func cancelAll() {
        for id in Array(running.keys) {
            if let task = tasks.first(where: { $0.id == id }) {
                cancelCaching(forKey: task.key)
            } else {
                running.removeValue(forKey: id)?.cancel()
            }
        }
        tasks.removeAll()
        taskErrors.removeAll()
        CacheActivityCenter.shared.clear(.music)
        endBackgroundAssertionIfNeeded()
    }

    private func updateTaskProgress(id: String, value: Double) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        let progress = min(max(value, 0), 1)
        tasks[index].progress = progress
        let task = tasks[index]
        CacheActivityCenter.shared.update(
            kind: .music, id: id, title: task.displayTitle, detail: "音频缓存", progress: progress
        )
    }

    private func beginBackgroundAssertionIfNeeded() {
#if canImport(UIKit)
        guard backgroundAssertion == .invalid, !running.isEmpty else { return }
        backgroundAssertion = UIApplication.shared.beginBackgroundTask(withName: "AudioCache") { [weak self] in
            Task { @MainActor in self?.endBackgroundAssertion() }
        }
#endif
    }

    private func endBackgroundAssertionIfNeeded() {
        guard running.isEmpty else { return }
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

    public func remove(forKey key: String) {
        cancelCaching(forKey: key)
        let id = Self.digest(key)
        try? FileManager.default.removeItem(at: cacheDirectory(forKey: key))
        var index = loadIndexIfNeeded()
        index.removeAll { $0.id == id }
        saveIndex(index)
    }

    /// 删除指定缓存目录（用于「整书离线」页移除单条音频缓存）。
    public func remove(entryID: String) {
        let safe = entryID.replacingOccurrences(of: "/", with: "")
        guard !safe.isEmpty, !safe.contains("..") else { return }
        if let task = tasks.first(where: { $0.id == safe }) {
            cancelCaching(forKey: task.key)
        } else {
            tasks.removeAll { $0.id == safe }
            CacheActivityCenter.shared.finish(kind: .music, id: safe)
        }
        try? FileManager.default.removeItem(at: baseDirectory.appendingPathComponent(safe, isDirectory: true))
        var index = loadIndexIfNeeded()
        index.removeAll { $0.id == safe }
        saveIndex(index)
    }

    /// 列出所有已缓存的音频记录，按时间倒序；同时兼容没有索引文件的旧缓存目录。
    public func entries() -> [AudioCacheEntry] {
        let manager = FileManager.default
        let index = loadIndexIfNeeded()
        let directories = (try? manager.contentsOfDirectory(
            at: baseDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        var result: [AudioCacheEntry] = []
        for directory in directories {
            let name = directory.lastPathComponent
            guard !name.hasPrefix("staging-"), !name.hasPrefix("."),
                  (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let sizes = ((try? manager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            )) ?? []).compactMap { url -> Int64? in
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values?.isRegularFile == true else { return nil }
                return Int64(values?.fileSize ?? 0)
            }
            guard !sizes.isEmpty else { continue }
            var entry = index.first { $0.id == name }
                ?? AudioCacheEntry(id: name, key: name, title: "音频缓存")
            entry.byteCount = sizes.reduce(0, +)
            entry.fileCount = sizes.count
            result.append(entry)
        }
        return result.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.id < $1.id
        }
    }

    public func totalBytes() -> Int64 {
        entries().reduce(0) { $0 + $1.byteCount }
    }

    /// 按缓存键查找已索引条目（用于导出或播放歌单中的已缓存曲目）。
    public func entry(forKey key: String) -> AudioCacheEntry? {
        let digest = Self.digest(key)
        return entries().first { $0.key == key || $0.id == digest }
    }

    /// 将一条音频缓存打包为 ZIP，供系统分享或存储到文件。
    public func exportURL(for entry: AudioCacheEntry) throws -> URL {
        let directory = baseDirectory.appendingPathComponent(entry.id, isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "缓存文件不存在，可能已被清理。"])
        }
        return try MediaArchive.zipDirectory(directory, title: entry.displayTitle)
    }

    private func loadIndexIfNeeded() -> [AudioCacheEntry] {
        if let indexEntries { return indexEntries }
        let decoded = (try? Data(contentsOf: indexFile))
            .flatMap { try? JSONDecoder().decode([AudioCacheEntry].self, from: $0) } ?? []
        indexEntries = decoded
        return decoded
    }

    private func saveIndex(_ entries: [AudioCacheEntry]) {
        indexEntries = entries
        try? FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: indexFile, options: .atomic)
        }
    }

    public func store(
        streams: [AudioStreamRequest],
        forKey key: String,
        title: String = "",
        bookName: String = "",
        chapterTitle: String = "",
        onProgress: @escaping @MainActor (Double) -> Void
    ) async throws -> [AudioStreamRequest] {
        guard !streams.isEmpty else { throw CacheError.emptyStreams }
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let staging = baseDirectory.appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: staging) }

        onProgress(0)
        var completed = 0
        var lastReported = 0.0
        for (index, stream) in streams.enumerated() {
            try Task.checkCancellation()
            var request = URLRequest(url: stream.url)
            request.httpMethod = "GET"
            request.cachePolicy = .reloadIgnoringLocalCacheData
            for (name, value) in stream.headers {
                request.setValue(value, forHTTPHeaderField: name)
            }
            let response = try await transport.stream(for: request)
            let contentType = response.headers.first {
                $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame
            }?.value.lowercased() ?? ""
            if contentType.contains("text/html") || contentType.contains("application/json") {
                throw CacheError.invalidAudio
            }
            let destination = staging.appendingPathComponent("\(index).\(Self.fileExtension(for: stream.url, contentType: contentType))")
            guard fileManager.createFile(atPath: destination.path, contents: nil) else {
                throw CacheError.writeFailed
            }
            let handle = try FileHandle(forWritingTo: destination)
            var received: Int64 = 0
            var checkedLeadingBytes = false
            do {
                for try await chunk in response.chunks {
                    try Task.checkCancellation()
                    guard !chunk.isEmpty else { continue }
                    if !checkedLeadingBytes {
                        checkedLeadingBytes = true
                        let leading = String(decoding: chunk.prefix(128), as: UTF8.self)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .lowercased()
                        if leading.hasPrefix("<!doctype") || leading.hasPrefix("<html") || leading.hasPrefix("{") {
                            throw CacheError.invalidAudio
                        }
                    }
                    try handle.write(contentsOf: chunk)
                    received += Int64(chunk.count)
                    let expected = response.expectedContentLength ?? 0
                    let fraction = expected > 0 ? min(1, Double(received) / Double(expected)) : 0
                    let progress = (Double(completed) + fraction) / Double(streams.count)
                    if progress - lastReported >= 0.01 || progress >= 1 {
                        lastReported = progress
                        onProgress(progress)
                    }
                }
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            guard received > 0 else { throw CacheError.emptyFile }
            completed += 1
            let progress = Double(completed) / Double(streams.count)
            if progress - lastReported >= 0.01 || progress >= 1 {
                lastReported = progress
                onProgress(progress)
            }
        }

        try Task.checkCancellation()
        let destination = cacheDirectory(forKey: key)
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        try fileManager.moveItem(at: staging, to: destination)
        // 记录缓存索引，供「整书离线」页展示标题、体积并导出。
        let digest = Self.digest(key)
        let files = (try? fileManager.contentsOfDirectory(at: destination, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let byteCount = files.reduce(Int64(0)) { total, url in
            total + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        var index = loadIndexIfNeeded()
        index.removeAll { $0.id == digest }
        index.append(AudioCacheEntry(id: digest, key: key, title: title.isEmpty ? chapterTitle : title,
                                     bookName: bookName, chapterTitle: chapterTitle, byteCount: byteCount,
                                     fileCount: files.count, createdAt: Date().timeIntervalSince1970))
        saveIndex(index)
        onProgress(1)
        return cachedStreams(forKey: key) ?? []
    }

    private func cacheDirectory(forKey key: String) -> URL {
        baseDirectory.appendingPathComponent(Self.digest(key), isDirectory: true)
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func fileExtension(for url: URL, contentType: String) -> String {
        let ext = url.pathExtension.lowercased()
        if ["mp3", "m4a", "aac", "flac", "wav", "ogg", "opus", "wma", "amr"].contains(ext) { return ext }
        if contentType.contains("mpeg") { return "mp3" }
        if contentType.contains("mp4") || contentType.contains("m4a") { return "m4a" }
        if contentType.contains("flac") { return "flac" }
        if contentType.contains("wav") { return "wav" }
        if contentType.contains("aac") { return "aac" }
        if contentType.contains("ogg") || contentType.contains("opus") { return "ogg" }
        return "mp3"
    }
}
