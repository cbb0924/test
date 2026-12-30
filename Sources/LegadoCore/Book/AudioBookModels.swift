import Foundation
import CryptoKit
import SwiftSoup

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

/// 将当前音乐/听书章节的音频流缓存到本地，供播放页离线复用；缓存按书籍与章节地址区分。
@MainActor
public final class AudioTrackCache {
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

    private let baseDirectory: URL
    private let transport: any StreamingHTTPTransport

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
        let directory = cacheDirectory(forKey: key)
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

    public func remove(forKey key: String) {
        try? FileManager.default.removeItem(at: cacheDirectory(forKey: key))
    }

    public func store(
        streams: [AudioStreamRequest],
        forKey key: String,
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
