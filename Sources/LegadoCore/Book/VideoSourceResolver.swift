import Foundation

/// A playable video stream resolved from a `bookSourceType == 4` source.
public struct ResolvedVideoStream: Sendable, Equatable {
    public let url: URL
    public let headers: [String: String]
    /// Optional poster image supplied by the source (subContent / `image`).
    public let posterURL: URL?
    /// Non-fatal hint shown to the reader, e.g. a live stream without an end time.
    public let notice: String?

    public init(url: URL, headers: [String: String] = [:], posterURL: URL? = nil, notice: String? = nil) {
        self.url = url
        self.headers = headers
        self.posterURL = posterURL
        self.notice = notice
    }
}

public enum VideoSourceError: Error, Equatable, LocalizedError, Sendable {
    case empty
    case unsupportedManifest(String)
    case unsupportedScheme(String)
    case localFile(String)
    case parserPage(String)
    case invalidURL(String)

    public var errorDescription: String? {
        switch self {
        case .empty:
            "书源未返回视频地址。"
        case .unsupportedManifest(let detail):
            "该视频为 DASH（mpd）清单，iOS 原生播放器不支持，无法播放。\(detail)"
        case .unsupportedScheme(let value):
            "iOS 原生播放器不支持 RTMP/RTSP 地址，请使用 HLS（m3u8）直播源。\(value)"
        case .localFile(let path):
            "该视频依赖安卓本地文件：\(path)，iOS 无法播放。"
        case .parserPage(let value):
            "该视频需要第三方解析网页才能得到播放地址，iOS 无法直接播放：\(value)"
        case .invalidURL(let value):
            "无法解析视频地址：\(value)"
        }
    }
}

/// Turns a video chapter's raw `ruleContent.content` result into a stream URL plus
/// request headers, mirroring Android's `VideoPlay` / `AnalyzeUrl` pipeline:
/// - `<mpd>` XML is DASH (unsupported by AVPlayer);
/// - `file://` paths are Android local downloads (unsupported);
/// - `url🧧{headers}` is the split format several short-drama sources return;
/// - `{"url": ...}` JSON payloads are accepted;
/// - `url,{options}` (method/headers/body) is parsed by `LegadoURLBuilder`.
public struct VideoSourceResolver: Sendable {
    static let headerSeparator = "\u{1F9E7}"

    public init() {}

    public func resolve(
        rawContent: String,
        chapter: BookChapter,
        book: Book,
        source: BookSource,
        posterURL: String? = nil
    ) async throws -> ResolvedVideoStream {
        let baseURL = URL(string: chapter.baseUrl)
            ?? URL(string: chapter.url)
            ?? URL(string: source.bookSourceUrl)
        let context = URLTemplateContext(source: source, book: book, chapter: chapter)
        let defaultHeaders = (try? BookSourceHeaderResolver().resolve(source)) ?? [:]
        return try resolve(
            rawContent: rawContent,
            baseURL: baseURL,
            source: source,
            context: context,
            defaultHeaders: defaultHeaders,
            posterURL: posterURL
        )
    }

    /// Mirrors Android's `VideoPlay` RSS branch: `ruleContent` may be empty
    /// (the article link is the stream URL) or resolve to a stream/JSON address.
    public func resolveRSS(
        rawContent: String,
        baseURL: URL?,
        article: RssArticle,
        source: RssSource,
        posterURL: String? = nil
    ) throws -> ResolvedVideoStream {
        let adapter = source.bookSourceAdapter
        let resolvedBase = baseURL
            ?? URL(string: article.link)
            ?? URL(string: article.origin)
            ?? URL(string: source.sourceUrl)
        let context = URLTemplateContext(source: adapter, rssArticle: article)
        let defaultHeaders = (try? BookSourceHeaderResolver().resolve(adapter)) ?? [:]
        return try resolve(
            rawContent: rawContent,
            baseURL: resolvedBase,
            source: adapter,
            context: context,
            defaultHeaders: defaultHeaders,
            posterURL: posterURL
        )
    }

    private func resolve(
        rawContent: String,
        baseURL: URL?,
        source: BookSource,
        context: URLTemplateContext,
        defaultHeaders: [String: String],
        posterURL: String?
    ) throws -> ResolvedVideoStream {
        var text = rawContent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw VideoSourceError.empty }
        if text.hasPrefix("\"") && text.hasSuffix("\"") && text.count > 2 {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // DASH manifest XML (starts with `<`, e.g. `<?xml ...><MPD>`).
        if text.hasPrefix("<") {
            if let range = text.range(of: "<MPD", options: .caseInsensitive) {
                throw VideoSourceError.unsupportedManifest(String(text[range.lowerBound...].prefix(36)))
            }
            // 其他 XML / HTML 通常意味着返回了网页而不是播放地址。
            throw VideoSourceError.parserPage(String(text.prefix(60)))
        }

        var extraHeaders: [String: String] = [:]
        var candidate = text

        if let separator = text.range(of: Self.headerSeparator) {
            candidate = String(text[..<separator.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let tail = String(text[separator.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            extraHeaders.merge(Self.headers(fromJSON: tail)) { _, new in new }
        } else if text.hasPrefix("{"), let object = Self.jsonObject(from: text) {
            let urlKeys = ["url", "playUrl", "videoUrl", "video_url", "src", "m3u8", "link", "playURL"]
            if let value = urlKeys.lazy.compactMap({ object[$0] as? String }).first(where: { !$0.isEmpty }) {
                candidate = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if let nested = (object["headers"] ?? object["header"]) {
                    extraHeaders.merge(Self.headers(fromJSONValue: nested)) { _, new in new }
                }
            }
        }

        // Only the first line is a URL when a rule returns URL plus trailing metadata.
        if !candidate.hasPrefix("{"), let newline = candidate.firstIndex(where: \.isNewline) {
            let firstLine = String(candidate[..<newline]).trimmingCharacters(in: .whitespacesAndNewlines)
            let remainder = String(candidate[newline...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if firstLine.lowercased().hasPrefix("http") || firstLine.lowercased().hasPrefix("file:") {
                candidate = firstLine
                if remainder.hasPrefix("{") {
                    extraHeaders.merge(Self.headers(fromJSON: remainder)) { _, new in new }
                }
            }
        }

        guard !candidate.isEmpty else { throw VideoSourceError.empty }
        let lower = candidate.lowercased()
        if lower.hasPrefix("file://") {
            throw VideoSourceError.localFile(candidate)
        }
        if lower.hasPrefix("rtmp://") || lower.hasPrefix("rtmps://") || lower.hasPrefix("rtsp://") {
            throw VideoSourceError.unsupportedScheme(candidate)
        }
        if !lower.hasPrefix("http://") && !lower.hasPrefix("https://") {
            // 解析页 URL：仅当路径指向播放器页面且无法直接作为媒体地址时给出明确提示。
            if lower.contains("dplayer") || lower.contains("jx.") || lower.contains("parse") || lower.contains(".html") {
                throw VideoSourceError.parserPage(candidate)
            }
            let looksRelative = candidate.hasPrefix("/") || candidate.hasPrefix("./") || candidate.hasPrefix("../")
                || candidate.contains("/") || candidate.contains(".") || candidate.contains("?")
            guard looksRelative, let baseURL,
                  let absolute = URL(string: candidate, relativeTo: baseURL)?.absoluteURL,
                  let scheme = absolute.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
                throw VideoSourceError.invalidURL(candidate)
            }
            candidate = absolute.absoluteString
        }

        var preparedURL: URL
        var preparedHeaders: [String: String]
        do {
            let prepared = try LegadoURLBuilder().prepare(
                candidate,
                context: context,
                baseURL: baseURL,
                defaultHeaders: defaultHeaders
            )
            preparedURL = prepared.url
            preparedHeaders = prepared.headers
        } catch {
            // `url,{options}` 解析失败时退回原始 URL，保证纯直链仍可播放。
            guard let fallback = URL(string: candidate, relativeTo: baseURL)?.absoluteURL else {
                throw VideoSourceError.invalidURL(candidate)
            }
            preparedURL = fallback
            preparedHeaders = defaultHeaders
        }
        for (key, value) in extraHeaders {
            for existing in Array(preparedHeaders.keys) where existing.caseInsensitiveCompare(key) == .orderedSame {
                preparedHeaders.removeValue(forKey: existing)
            }
            preparedHeaders[key] = value
        }
        // AVPlayer 不接受 UA 为空的 null 覆盖；统一补齐移动端 UA。
        if preparedHeaders["User-Agent"] == nil {
            preparedHeaders["User-Agent"] = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        }
        let cookie = LegadoCookieStore.shared.cookieHeader(for: preparedURL.absoluteString)
        if !cookie.isEmpty, !preparedHeaders.keys.contains(where: { $0.caseInsensitiveCompare("Cookie") == .orderedSame }) {
            preparedHeaders["Cookie"] = cookie
        }
        if preparedURL.pathExtension.lowercased() == "mpd" {
            throw VideoSourceError.unsupportedManifest(preparedURL.absoluteString)
        }
        let poster = posterURL.flatMap { value -> URL? in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("<") else { return nil }
            return URL(string: trimmed, relativeTo: baseURL)?.absoluteURL
        }
        return ResolvedVideoStream(url: preparedURL, headers: preparedHeaders, posterURL: poster)
    }

    /// 从播放页脚本中的 `player_aaaa` 配置提取当前集直链，兼容只调用 `startBrowserAwait` 的旧式视频书源。
    public static func extractEmbeddedPlaybackURL(fromHTML html: String) -> String? {
        guard !html.isEmpty else { return nil }
        let fullRange = NSRange(html.startIndex..<html.endIndex, in: html)
        if let regex = try? NSRegularExpression(pattern: #"player_aaaa\s*=\s*(\{[\s\S]*?\})\s*;?\s*</script>"#),
           let match = regex.firstMatch(in: html, range: fullRange),
           let jsonRange = Range(match.range(at: 1), in: html),
           let object = jsonObject(from: String(html[jsonRange])) {
            for key in ["url", "playUrl", "videoUrl", "video_url", "m3u8"] {
                if let value = object[key] as? String, let url = normalizedEmbeddedURL(value) {
                    return url
                }
            }
        }
        if let regex = try? NSRegularExpression(pattern: #""(?:url|playUrl|videoUrl|video_url)"\s*:\s*"((?:https?:)?\\?/\\?/[^"]+?(?:\.m3u8|\.mp4|\.flv)(?:\?[^"]*)?)""#),
           let match = regex.firstMatch(in: html, range: fullRange),
           let valueRange = Range(match.range(at: 1), in: html) {
            let value = String(html[valueRange]).replacingOccurrences(of: #"\/"#, with: "/")
            return normalizedEmbeddedURL(value)
        }
        return nil
    }

    /// 判断规则结果是否已经是可直接播放的媒体地址，避免覆盖书源自己解析出的有效地址。
    public static func looksLikePlayableContent(_ content: String) -> Bool {
        let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: \.isNewline), !text.hasPrefix("<") else { return false }
        if text.hasPrefix("{") { return true }
        let lower = text.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return false }
        return lower.contains(".m3u8") || lower.contains(".mp4") || lower.contains(".flv")
            || lower.contains(".mpd") || lower.contains("m3u8")
    }

    private static func normalizedEmbeddedURL(_ value: String) -> String? {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("//") { text = "https:" + text }
        guard !text.contains(where: \.isNewline),
              let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else { return nil }
        return text
    }

    private static func headers(fromJSON tail: String) -> [String: String] {
        guard let object = jsonObject(from: tail) else { return [:] }
        return headers(fromJSONValue: object)
    }

    private static func headers(fromJSONValue value: Any) -> [String: String] {
        var result: [String: String] = [:]
        if let dictionary = value as? [String: Any] {
            for (key, raw) in dictionary {
                if let text = raw as? String { result[key] = text }
                else if let number = raw as? NSNumber { result[key] = number.stringValue }
            }
        } else if let text = value as? String, let nested = jsonObject(from: text) {
            result = headers(fromJSONValue: nested)
        }
        return result
    }

    private static func jsonObject(from text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any] else { return nil }
        return dictionary
    }
}
