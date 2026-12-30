import Combine
import CryptoKit
import Foundation
import ZIPFoundation

/// 媒体收藏的类型：音乐歌单、视频播放单与图片图库共用同一套自定义文件夹与置顶模型。
public enum MediaCollectionKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case music, video, image

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .music: "音乐歌单"
        case .video: "视频播放单"
        case .image: "图库"
        }
    }

    public var defaultFolderName: String {
        switch self {
        case .music: "我的歌单"
        case .video: "我的播放单"
        case .image: "我的图库"
        }
    }

    public var systemImage: String {
        switch self {
        case .music: "music.note.list"
        case .video: "play.rectangle.on.rectangle"
        case .image: "photo.on.rectangle.angled"
        }
    }

    var directoryName: String {
        switch self {
        case .music: "audio"
        case .video: "video"
        case .image: "images"
        }
    }
}

public struct MediaFolder: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var kind: MediaCollectionKind
    public var name: String
    public var isPinned: Bool
    public var order: Int
    public var createdAt: TimeInterval

    public init(id: String = UUID().uuidString, kind: MediaCollectionKind, name: String,
                isPinned: Bool = false, order: Int = 0, createdAt: TimeInterval = Date().timeIntervalSince1970) {
        self.id = id
        self.kind = kind
        self.name = name
        self.isPinned = isPinned
        self.order = order
        self.createdAt = createdAt
    }
}

public struct MediaItem: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var kind: MediaCollectionKind
    public var folderID: String
    public var title: String
    public var subtitle: String
    /// 网络音乐 / 视频所属书籍；本地文件为空。
    public var bookURL: String?
    public var bookName: String?
    public var origin: String?
    public var chapterIndex: Int?
    public var chapterURL: String?
    public var chapterTitle: String?
    /// 音频缓存键（书 URL|章节 URL），命中时可直接离线播放。
    public var cacheKey: String?
    /// 存放在 MediaLibrary 根目录下的相对路径（图片、导入的本机文件）。
    public var localFileName: String?
    public var isPinned: Bool
    public var order: Int
    public var addedAt: TimeInterval

    public init(id: String, kind: MediaCollectionKind, folderID: String, title: String, subtitle: String = "",
                bookURL: String? = nil, bookName: String? = nil, origin: String? = nil,
                chapterIndex: Int? = nil, chapterURL: String? = nil, chapterTitle: String? = nil,
                cacheKey: String? = nil, localFileName: String? = nil,
                isPinned: Bool = false, order: Int = 0, addedAt: TimeInterval = Date().timeIntervalSince1970) {
        self.id = id
        self.kind = kind
        self.folderID = folderID
        self.title = title
        self.subtitle = subtitle
        self.bookURL = bookURL
        self.bookName = bookName
        self.origin = origin
        self.chapterIndex = chapterIndex
        self.chapterURL = chapterURL
        self.chapterTitle = chapterTitle
        self.cacheKey = cacheKey
        self.localFileName = localFileName
        self.isPinned = isPinned
        self.order = order
        self.addedAt = addedAt
    }

    public var displaySubtitle: String {
        if !subtitle.isEmpty { return subtitle }
        return [bookName, chapterTitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

private struct MediaLibrarySnapshot: Codable {
    var folders: [MediaFolder] = []
    var items: [MediaItem] = []
}

/// 音乐歌单 / 视频播放单 / 图库的文件夹与条目仓库，数据持久化在
/// Application Support/Legado/MediaLibrary/library.json。
@MainActor
public final class MediaLibraryStore: ObservableObject {
    public static let shared = MediaLibraryStore()

    @Published public private(set) var folders: [MediaFolder] = []
    @Published public private(set) var items: [MediaItem] = []

    public let root: URL
    private var loaded = false

    public init(root: URL? = nil) {
        let base = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado", isDirectory: true)
            .appendingPathComponent("MediaLibrary", isDirectory: true)
        self.root = base
    }

    // MARK: - 目录与加载

    public func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        let file = root.appendingPathComponent("library.json")
        if let data = try? Data(contentsOf: file),
           let snapshot = try? JSONDecoder().decode(MediaLibrarySnapshot.self, from: data) {
            folders = snapshot.folders
            items = snapshot.items
        }
        var changed = false
        for kind in MediaCollectionKind.allCases where !folders.contains(where: { $0.kind == kind }) {
            folders.append(MediaFolder(kind: kind, name: kind.defaultFolderName, order: 0))
            changed = true
        }
        if changed { _ = try? persist() }
    }

    @discardableResult
    private func persist() throws -> Bool {
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        let snapshot = MediaLibrarySnapshot(folders: folders, items: items)
        let data = try JSONEncoder().encode(snapshot)
        try data.write(to: root.appendingPathComponent("library.json"), options: .atomic)
        return true
    }

    // MARK: - 文件夹

    public func folders(for kind: MediaCollectionKind) -> [MediaFolder] {
        loadIfNeeded()
        return folders.filter { $0.kind == kind }.sorted {
            if $0.isPinned != $1.isPinned { return $0.isPinned }
            if $0.order != $1.order { return $0.order < $1.order }
            return $0.createdAt < $1.createdAt
        }
    }

    @discardableResult
    public func createFolder(kind: MediaCollectionKind, name: String) throws -> MediaFolder {
        loadIfNeeded()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
        let nextOrder = (folders.filter { $0.kind == kind }.map(\.order).max() ?? -1) + 1
        let folder = MediaFolder(kind: kind, name: trimmed, order: nextOrder)
        folders.append(folder)
        try persist()
        return folder
    }

    public func renameFolder(id: String, name: String) throws {
        loadIfNeeded()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[index].name = trimmed
        try persist()
    }

    public func togglePinFolder(id: String) throws {
        loadIfNeeded()
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[index].isPinned.toggle()
        try persist()
    }

    public func moveFolder(id: String, direction: Int) throws {
        loadIfNeeded()
        guard direction != 0, let folder = folders.first(where: { $0.id == id }) else { return }
        var ordered = folders(for: folder.kind)
        guard let index = ordered.firstIndex(where: { $0.id == id }) else { return }
        let target = index + (direction > 0 ? 1 : -1)
        guard ordered.indices.contains(target), ordered[target].isPinned == folder.isPinned else { return }
        ordered.swapAt(index, target)
        let orders = Dictionary(uniqueKeysWithValues: ordered.enumerated().map { ($0.element.id, $0.offset) })
        for i in folders.indices where orders[folders[i].id] != nil {
            // 置顶组与普通组各自排序，置顶不会因为顺序值改变而沉底。
            folders[i].order = orders[folders[i].id] ?? folders[i].order
        }
        try persist()
    }

    public func deleteFolder(id: String) throws {
        loadIfNeeded()
        guard let folder = folders.first(where: { $0.id == id }) else { return }
        let removedItems = items.filter { $0.folderID == id }
        folders.removeAll { $0.id == id }
        items.removeAll { $0.folderID == id }
        // 若删除的是该类型最后一个文件夹，自动补一个默认文件夹，避免入口为空。
        if !folders.contains(where: { $0.kind == folder.kind }) {
            folders.append(MediaFolder(kind: folder.kind, name: folder.kind.defaultFolderName, order: 0))
        }
        for item in removedItems where item.kind == .image {
            if let name = item.localFileName, !items.contains(where: { $0.localFileName == name }) {
                try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
            }
        }
        try persist()
    }

    // MARK: - 条目

    public func items(inFolder folderID: String) -> [MediaItem] {
        loadIfNeeded()
        return items.filter { $0.folderID == folderID }.sorted {
            if $0.isPinned != $1.isPinned { return $0.isPinned }
            if $0.order != $1.order { return $0.order < $1.order }
            return $0.addedAt < $1.addedAt
        }
    }

    public func allItems(kind: MediaCollectionKind) -> [MediaItem] {
        loadIfNeeded()
        return items.filter { $0.kind == kind }
    }

    @discardableResult
    public func addItem(
        kind: MediaCollectionKind,
        folderID: String,
        title: String,
        subtitle: String = "",
        identity: String? = nil,
        bookURL: String? = nil,
        bookName: String? = nil,
        origin: String? = nil,
        chapterIndex: Int? = nil,
        chapterURL: String? = nil,
        chapterTitle: String? = nil,
        cacheKey: String? = nil,
        localFileName: String? = nil
    ) throws -> MediaItem {
        loadIfNeeded()
        guard folders.contains(where: { $0.id == folderID }) else { throw CocoaError(.fileNoSuchFile) }
        let key = identity ?? [bookURL, chapterURL, localFileName].compactMap { $0 }.joined(separator: "|")
        let digest = SHA256.hash(data: Data("\(kind.rawValue)|\(folderID)|\(key)".utf8))
            .prefix(16).map { String(format: "%02x", $0) }.joined()
        if let index = items.firstIndex(where: { $0.id == digest }) {
            items[index].title = title
            items[index].subtitle = subtitle
            if let bookURL { items[index].bookURL = bookURL }
            if let bookName { items[index].bookName = bookName }
            if let origin { items[index].origin = origin }
            if let chapterIndex { items[index].chapterIndex = chapterIndex }
            if let chapterURL { items[index].chapterURL = chapterURL }
            if let chapterTitle { items[index].chapterTitle = chapterTitle }
            if let cacheKey { items[index].cacheKey = cacheKey }
            if let localFileName { items[index].localFileName = localFileName }
            try persist()
            return items[index]
        }
        let nextOrder = (items.filter { $0.folderID == folderID }.map(\.order).max() ?? -1) + 1
        let item = MediaItem(id: digest, kind: kind, folderID: folderID, title: title, subtitle: subtitle,
                             bookURL: bookURL, bookName: bookName, origin: origin, chapterIndex: chapterIndex,
                             chapterURL: chapterURL, chapterTitle: chapterTitle, cacheKey: cacheKey,
                             localFileName: localFileName, isPinned: false, order: nextOrder)
        items.append(item)
        try persist()
        return item
    }

    public func removeItem(id: String) throws {
        loadIfNeeded()
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let item = items.remove(at: index)
        if item.kind == .image, let name = item.localFileName,
           !items.contains(where: { $0.localFileName == name }) {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
        try persist()
    }

    public func togglePinItem(id: String) throws {
        loadIfNeeded()
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].isPinned.toggle()
        try persist()
    }

    public func moveItem(id: String, direction: Int) throws {
        loadIfNeeded()
        guard direction != 0, let item = items.first(where: { $0.id == id }) else { return }
        var ordered = items(inFolder: item.folderID)
        guard let index = ordered.firstIndex(where: { $0.id == id }) else { return }
        let target = index + (direction > 0 ? 1 : -1)
        guard ordered.indices.contains(target), ordered[target].isPinned == item.isPinned else { return }
        ordered.swapAt(index, target)
        let orders = Dictionary(uniqueKeysWithValues: ordered.enumerated().map { ($0.element.id, $0.offset) })
        for i in items.indices where orders[items[i].id] != nil {
            items[i].order = orders[items[i].id] ?? items[i].order
        }
        try persist()
    }

    public func moveItem(id: String, toFolder folderID: String) throws {
        loadIfNeeded()
        guard folders.contains(where: { $0.id == folderID }),
              let index = items.firstIndex(where: { $0.id == id }) else { return }
        let item = items[index]
        guard item.folderID != folderID else { return }
        let digest = SHA256.hash(data: Data("\(item.kind.rawValue)|\(folderID)|\(item.addedAt)".utf8))
            .prefix(16).map { String(format: "%02x", $0) }.joined()
        var moved = item
        moved.folderID = folderID
        moved.id = digest
        moved.isPinned = false
        moved.order = (items.filter { $0.folderID == folderID }.map(\.order).max() ?? -1) + 1
        items[index] = moved
        try persist()
    }

    public func clearFolder(_ folderID: String) throws {
        loadIfNeeded()
        let removed = items.filter { $0.folderID == folderID }
        items.removeAll { $0.folderID == folderID }
        for item in removed where item.kind == .image {
            if let name = item.localFileName, !items.contains(where: { $0.localFileName == name }) {
                try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
            }
        }
        try persist()
    }

    // MARK: - 本地文件

    public func localFileURL(for item: MediaItem) -> URL? {
        guard let name = item.localFileName, !name.isEmpty else { return nil }
        let url = root.appendingPathComponent(name).standardizedFileURL
        guard url.path.hasPrefix(root.standardizedFileURL.path) else { return nil }
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    public func importedFileURL(_ name: String) -> URL? {
        let url = root.appendingPathComponent(name).standardizedFileURL
        guard url.path.hasPrefix(root.standardizedFileURL.path), FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    /// 将用户选择的本机文件复制到 MediaLibrary 目录，返回相对路径。
    public func importLocalFile(from source: URL, kind: MediaCollectionKind) throws -> String {
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let ext = source.pathExtension.lowercased()
        let relative = "\(kind.directoryName)/\(UUID().uuidString)\(ext.isEmpty ? "" : "." + ext)"
        let destination = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: source, to: destination)
        return relative
    }

    public func importImageData(_ data: Data, preferredName: String) throws -> String {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let ext = (preferredName as NSString).pathExtension.lowercased()
        let safeExt = ["jpg", "jpeg", "png", "gif", "webp", "heic", "bmp", "tiff"].contains(ext) ? ext : "jpg"
        let relative = "images/\(UUID().uuidString).\(safeExt)"
        let destination = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: destination, options: .atomic)
        return relative
    }

    /// 把图片直接存入指定（或自动创建的同名）图库文件夹。
    @discardableResult
    public func storeImage(data: Data, preferredName: String, title: String, folderID: String? = nil,
                           folderName: String? = nil, bookURL: String? = nil, bookName: String? = nil,
                           origin: String? = nil) throws -> MediaItem {
        let targetFolderID: String
        if let folderID, folders.contains(where: { $0.id == folderID }) {
            targetFolderID = folderID
        } else if let existing = folders(for: .image).first(where: { $0.name == (folderName ?? title) }) {
            targetFolderID = existing.id
        } else {
            targetFolderID = try createFolder(kind: .image, name: folderName ?? title).id
        }
        let relative = try importImageData(data, preferredName: preferredName)
        return try addItem(kind: .image, folderID: targetFolderID, title: title, subtitle: "",
                           identity: relative, bookURL: bookURL, bookName: bookName, origin: origin,
                           localFileName: relative)
    }

    public func folder(id: String) -> MediaFolder? {
        loadIfNeeded()
        return folders.first { $0.id == id }
    }
}

/// 导出 ZIP 的公共实现，复用 ZIPFoundation，默认写到临时目录供系统分享面板使用。
public enum MediaArchive {
    public static func sanitizedFilename(_ title: String, fallback: String = "阅读导出") -> String {
        let unsafe = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:*?\"<>|"))
        let cleaned = title.components(separatedBy: unsafe).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return cleaned.isEmpty ? fallback : cleaned
    }

    public static func zip(files: [(name: String, url: URL)], title: String, fileExtension: String = "zip") throws -> URL {
        guard !files.isEmpty else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "没有可导出的文件。"])
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LegadoMediaExport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let output = directory.appendingPathComponent(sanitizedFilename(title) + "." + fileExtension)
        let archive = try Archive(url: output, accessMode: .create)
        var used = Set<String>()
        var added = 0
        for file in files {
            let data = try? Data(contentsOf: file.url, options: .mappedIfSafe)
            guard let data, !data.isEmpty else { continue }
            var name = sanitizedFilename(file.name, fallback: "file")
            if used.contains(name) {
                let ns = name as NSString
                let ext = ns.pathExtension
                let base = ns.deletingPathExtension
                name = ext.isEmpty ? "\(base)-\(added)" : "\(base)-\(added).\(ext)"
            }
            used.insert(name)
            added += 1
            try archive.addEntry(with: name, type: .file, uncompressedSize: Int64(data.count),
                                 compressionMethod: .deflate) { position, size in
                let start = Int(position)
                return data.subdata(in: start..<min(start + size, data.count))
            }
        }
        guard added > 0 else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: "没有可导出的文件。"])
        }
        return output
    }

    public static func zipDirectory(_ directory: URL, title: String) throws -> URL {
        let base = directory.standardizedFileURL
        var files: [(name: String, url: URL)] = []
        if let enumerator = FileManager.default.enumerator(at: base, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let url as URL in enumerator {
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let relative = url.standardizedFileURL.path.replacingOccurrences(of: base.path + "/", with: "")
                files.append((relative, url))
            }
        }
        return try zip(files: files.sorted { $0.name < $1.name }, title: title)
    }
}
