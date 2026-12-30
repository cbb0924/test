import CryptoKit
import Foundation
import Testing
@testable import LegadoCore

private struct MediaTestTransport: StreamingHTTPTransport, Sendable {
    let payload: Data
    let contentType: String

    func data(for request: URLRequest) async throws -> HTTPResponse {
        let url = try #require(request.url)
        return .init(data: payload, statusCode: 200, headers: ["Content-Type": contentType], finalURL: url)
    }

    func stream(for request: URLRequest) async throws -> HTTPStreamResponse {
        let url = try #require(request.url)
        let payload = payload
        let headers = ["Content-Type": contentType]
        let chunks = AsyncThrowingStream<Data, Error> { continuation in
            continuation.yield(payload)
            continuation.finish()
        }
        return .init(statusCode: 200, headers: headers, finalURL: url,
                     expectedContentLength: Int64(payload.count), chunks: chunks)
    }
}

@MainActor
struct MediaLibraryTests {
    @Test func foldersSupportPinningRenamingMovingAndDefaultFallback() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MediaLibraryStore(root: root)
        store.loadIfNeeded()
        #expect(store.folders(for: .music).map(\.name) == ["我的歌单"])

        let commute = try store.createFolder(kind: .music, name: "通勤")
        let bedtime = try store.createFolder(kind: .music, name: "睡前")
        #expect(store.folders(for: .music).map(\.name) == ["我的歌单", "通勤", "睡前"])

        // 置顶的文件夹排在最前，取消置顶后回到原顺序。
        try store.togglePinFolder(id: bedtime.id)
        #expect(store.folders(for: .music).first?.id == bedtime.id)
        #expect(store.folders(for: .music).first?.isPinned == true)
        try store.togglePinFolder(id: bedtime.id)
        #expect(store.folders(for: .music).first?.id != bedtime.id)

        try store.renameFolder(id: commute.id, name: "路上")
        #expect(store.folders(for: .music).contains { $0.name == "路上" })

        let first = try store.addItem(kind: .music, folderID: commute.id, title: "第一首", subtitle: "测试", identity: "a")
        let updated = try store.addItem(kind: .music, folderID: commute.id, title: "第一首（更新）", subtitle: "测试", identity: "a")
        #expect(first.id == updated.id)
        let second = try store.addItem(kind: .music, folderID: commute.id, title: "第二首", identity: "b")
        #expect(store.items(inFolder: commute.id).map(\.title) == ["第一首（更新）", "第二首"])

        // 置顶条目永远排在未置顶条目前，上移不会越过置顶分组。
        try store.togglePinItem(id: second.id)
        #expect(store.items(inFolder: commute.id).map(\.title) == ["第二首", "第一首（更新）"])
        try store.moveItem(id: first.id, direction: -1)
        #expect(store.items(inFolder: commute.id).map(\.title) == ["第二首", "第一首（更新）"])

        // 移动到其他文件夹后条目从原文件夹移除，并保留在新文件夹。
        try store.moveItem(id: second.id, toFolder: bedtime.id)
        #expect(store.items(inFolder: commute.id).map(\.title) == ["第一首（更新）"])
        #expect(store.items(inFolder: bedtime.id).map(\.title) == ["第二首"])

        // 持久化后重新加载应保留文件夹与条目。
        let reloaded = MediaLibraryStore(root: root)
        reloaded.loadIfNeeded()
        #expect(reloaded.folders(for: .music).count == 3)
        #expect(reloaded.items(inFolder: bedtime.id).map(\.title) == ["第二首"])

        // 删除该类型全部文件夹后自动补回默认文件夹。
        try store.deleteFolder(id: commute.id)
        try store.deleteFolder(id: bedtime.id)
        let remaining = try #require(store.folders(for: .music).first)
        try store.deleteFolder(id: remaining.id)
        #expect(store.folders(for: .music).map(\.name) == ["我的歌单"])
        #expect(store.allItems(kind: .music).isEmpty)
    }

    @Test func galleryStoresImagesInNamedFolderAndExportsArchive() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MediaLibraryStore(root: root)
        store.loadIfNeeded()
        let payload = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let first = try store.storeImage(data: payload, preferredName: "page-1.png", title: "第 1 页", folderName: "测试图库")
        let second = try store.storeImage(data: payload, preferredName: "page-2.png", title: "第 2 页", folderName: "测试图库")
        #expect(first.folderID == second.folderID)
        #expect(store.folders(for: .image).contains { $0.name == "测试图库" })
        let items = store.items(inFolder: first.folderID)
        #expect(items.count == 2)
        let fileURL = try #require(store.localFileURL(for: items[0]))
        #expect(try Data(contentsOf: fileURL) == payload)

        let exported = try MediaArchive.zip(files: items.compactMap { item in
            store.localFileURL(for: item).map { (name: item.title + ".png", url: $0) }
        }, title: "测试图库")
        #expect(FileManager.default.fileExists(atPath: exported.path))

        try store.removeItem(id: first.id)
        #expect(store.items(inFolder: first.folderID).count == 1)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test func audioCacheIndexesEntriesForListingAndExport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = Data([0x49, 0x44, 0x33, 0x01, 0x02, 0x03])
        let cache = AudioTrackCache(directory: root, transport: MediaTestTransport(payload: payload, contentType: "audio/mpeg"))
        #expect(cache.entries().isEmpty)

        let key = "https://book.test/b|https://book.test/chapter/1"
        let stream = AudioStreamRequest(url: URL(string: "https://cdn.test/song.mp3")!)
        _ = try await cache.store(streams: [stream], forKey: key, title: "第一首",
                                  bookName: "测试专辑", chapterTitle: "第一首") { _ in }

        let entries = cache.entries()
        #expect(entries.count == 1)
        let entry = try #require(entries.first)
        #expect(entry.displayTitle == "第一首")
        #expect(entry.bookName == "测试专辑")
        #expect(entry.byteCount == Int64(payload.count))
        #expect(entry.fileCount == 1)
        #expect(cache.entry(forKey: key)?.id == entry.id)
        #expect(cache.totalBytes() == Int64(payload.count))

        let exported = try cache.exportURL(for: entry)
        #expect(FileManager.default.fileExists(atPath: exported.path))

        cache.remove(entryID: entry.id)
        #expect(cache.entries().isEmpty)
        #expect(cache.cachedStreams(forKey: key) == nil)
    }

    @Test func videoCachePersistsRecordsAndExportsLocalFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bookURL = "https://video.test/book"
        let chapterURL = "https://video.test/episode/1"
        let digest = SHA256.hash(data: Data("\(bookURL)|\(chapterURL)".utf8))
            .prefix(24).map { String(format: "%02x", $0) }.joined()
        let directory = root.appendingPathComponent(digest, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let payload = Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70])
        try payload.write(to: directory.appendingPathComponent("video.mp4"))
        let record: [String: Any] = [
            "id": digest, "bookURL": bookURL, "bookName": "测试视频书", "chapterURL": chapterURL,
            "chapterTitle": "第一集", "relativePath": "video.mp4", "isHLS": false,
            "byteCount": payload.count, "fileCount": 1, "createdAt": 1_700_000_000
        ]
        let index = try JSONSerialization.data(withJSONObject: ["records": [record]], options: [.sortedKeys])
        try index.write(to: root.appendingPathComponent("index.json"))

        let store = VideoCacheStore(baseDirectory: root)
        let stored = try #require(store.record(bookURL: bookURL, chapterURL: chapterURL))
        #expect(stored.displayTitle == "第一集")
        #expect(stored.displaySubtitle == "测试视频书")
        #expect(store.totalBytes(for: store.records) == Int64(payload.count))

        let exported = try store.exportURL(for: stored)
        #expect(FileManager.default.fileExists(atPath: exported.path))
        #expect(exported.pathExtension == "mp4")
        #expect(try Data(contentsOf: exported) == payload)

        store.remove(id: digest)
        #expect(store.records.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test @MainActor func cacheActivityCenterAggregatesProgressAndCounts() {
        let center = CacheActivityCenter()
        center.update(kind: .video, id: "episode-1", title: "第一集", detail: "视频缓存", progress: 0.25)
        center.update(kind: .music, id: "track-1", title: "主题曲", detail: "音频缓存", progress: 0.75)
        #expect(center.activeCount == 2)
        #expect(abs(center.overallProgress - 0.5) < 0.0001)
        #expect(center.summary == "缓存 2 项 · 50%")
        center.update(kind: .video, id: "episode-1", title: "第一集", detail: "视频缓存", progress: 1.2)
        #expect(center.items.first(where: { $0.id == "video|episode-1" })?.progress == 1)
        center.finish(kind: .video, id: "episode-1")
        #expect(center.activeCount == 1)
        center.clear(.music)
        #expect(center.items.isEmpty)
        #expect(center.summary.isEmpty)
    }
}
