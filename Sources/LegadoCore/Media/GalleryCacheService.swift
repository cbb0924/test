import Foundation
import ImageIO

/// 图片缓存服务：把图片/漫画书源的章节图片下载到图库文件夹，按书自动建文件夹并逐张入库，
/// 供「整书离线」与「图库」查看、置顶和导出。
@MainActor
public final class GalleryCacheService {
    public struct Result: Sendable {
        public let folderID: String
        public let folderName: String
        public let imageCount: Int
        public let failedCount: Int
    }

    public static let shared = GalleryCacheService()

    private let store: MediaLibraryStore
    private let coordinator: ChapterContentCoordinator
    private let loader: ChapterImageLoader

    public init(store: MediaLibraryStore = .shared,
                coordinator: ChapterContentCoordinator = .init(),
                loader: ChapterImageLoader = .init()) {
        self.store = store
        self.coordinator = coordinator
        self.loader = loader
    }

    public func cacheImages(
        book: Book,
        chapters: [BookChapter],
        source: BookSource,
        folderID: String? = nil,
        folderName: String? = nil,
        onProgress: @escaping @MainActor (Double, Int) -> Void
    ) async throws -> Result {
        let targetName = (folderName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? (book.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "图库缓存" : book.name)
        let folder: MediaFolder
        if let folderID, let existing = store.folder(id: folderID) {
            folder = existing
        } else if let existing = store.folders(for: .image).first(where: { $0.name == targetName }) {
            folder = existing
        } else {
            folder = try store.createFolder(kind: .image, name: targetName)
        }
        let list = chapters.filter { !$0.isVolume }
        guard !list.isEmpty else {
            return Result(folderID: folder.id, folderName: folder.name, imageCount: 0, failedCount: 0)
        }
        let activityID = book.bookUrl.isEmpty ? folder.id : book.bookUrl
        CacheActivityCenter.shared.update(kind: .image, id: activityID, title: targetName, detail: "图片缓存", progress: 0)
        defer { CacheActivityCenter.shared.finish(kind: .image, id: activityID) }
        var saved = 0
        var failed = 0
        var imageIndex = 0
        for (offset, chapter) in list.enumerated() {
            try Task.checkCancellation()
            let chapterFraction = Double(offset) / Double(list.count)
            onProgress(chapterFraction, saved)
            CacheActivityCenter.shared.update(kind: .image, id: activityID, title: targetName,
                                              detail: "\(saved) 张", progress: chapterFraction)
            let report = await coordinator.load(book: book, chapter: chapter, source: source,
                                                nextChapterURL: nil, forceRefresh: false).report
            try Task.checkCancellation()
            let body = [report.content, source.bookSourceType == 0 ? report.supplementalContent : nil]
                .compactMap { $0 }.joined(separator: "\n")
            let addresses = Self.imageAddresses(in: body, chapter: chapter, source: source)
            for address in addresses {
                try Task.checkCancellation()
                do {
                    let data = try await loader.load(address, source: source, book: book, chapter: chapter)
                    guard Self.isImage(data) else { failed += 1; continue }
                    imageIndex += 1
                    let ext = URL(string: address)?.pathExtension.lowercased() ?? ""
                    let safeExt = ["jpg", "jpeg", "png", "gif", "webp", "heic", "bmp"].contains(ext) ? ext : "jpg"
                    _ = try store.storeImage(data: data, preferredName: "image-\(imageIndex).\(safeExt)",
                                             title: "\(chapter.title) · \(imageIndex)", folderID: folder.id,
                                             bookURL: book.bookUrl, bookName: book.name,
                                             origin: book.origin == "local" ? nil : book.origin)
                    saved += 1
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    failed += 1
                }
            }
            let finishedFraction = Double(offset + 1) / Double(list.count)
            onProgress(finishedFraction, saved)
            CacheActivityCenter.shared.update(kind: .image, id: activityID, title: targetName,
                                              detail: "\(saved) 张", progress: finishedFraction)
        }
        return Result(folderID: folder.id, folderName: folder.name, imageCount: saved, failedCount: failed)
    }

    /// 与整书离线相同的图片地址提取规则，兼容混合图文与 FULL 图片样式。
    private static func imageAddresses(in body: String, chapter: BookChapter, source: BookSource) -> [String] {
        guard body.contains("://") || body.contains("<") || source.bookSourceType == 2 || body.contains("/") else { return [] }
        let base = URL(string: chapter.baseUrl.isEmpty ? chapter.url : chapter.baseUrl)
        let blocks = ChapterImageParser().blocks(
            in: body, baseURL: base,
            allowBareURLs: source.bookSourceType == 2 || source.ruleContent?.imageStyle?.uppercased() == "FULL"
        )
        let inline = ChapterInlineMedia(body, baseURL: base)
        let imageStyle = source.ruleContent?.imageStyle?.uppercased()
        let mixed = source.bookSourceType != 2
            && blocks.contains { if case .text = $0.content { return true }; return false }
            && (imageStyle != "FULL" || inline.items.contains(where: \.isCard))
        let requests = mixed ? inline.items.map(\.request) : blocks.compactMap { block -> String? in
            if case .image(let address) = block.content { return address }
            return nil
        }
        var seen = Set<String>()
        return requests.filter { !$0.lowercased().hasPrefix("data:") && seen.insert($0).inserted }
    }

    private static func isImage(_ data: Data) -> Bool {
        if let image = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(image) > 0 { return true }
        let start = String(decoding: data.prefix(4096), as: UTF8.self).lowercased()
        return start.contains("<svg") && !start.contains("<html")
    }
}
