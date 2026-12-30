import ImageIO
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
#if SWIFT_PACKAGE
import LegadoCore
#endif

/// 限制图库图片同时解码数量，避免快速滚动时并发解码占满 CPU 导致掉帧。
private actor MediaImageDecodeGate {
    static let shared = MediaImageDecodeGate(limit: 2)
    private var active = 0
    private let limit: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = limit }

    func acquire() async {
        if active < limit {
            active += 1
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            waiters.append(continuation)
        }
    }

    func release() {
        if waiters.isEmpty {
            active = max(0, active - 1)
        } else {
            waiters.removeFirst().resume()
        }
    }
}

/// 图库缩略图 / 全屏图片缓存：后台解码 + NSCache，避免在 List 行里同步读盘解码导致滚动卡顿。
@MainActor
private final class MediaImageCache {
    static let shared = MediaImageCache()
    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.countLimit = 240
    }

    func image(for url: URL, maxPixelSize: CGFloat) async -> UIImage? {
        let key = "\(url.path)|\(Int(maxPixelSize))" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        await MediaImageDecodeGate.shared.acquire()
        let image = try? await Task.detached(priority: .userInitiated) { () throws -> UIImage? in
            try Task.checkCancellation()
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                return nil
            }
            return UIImage(cgImage: cgImage)
        }.value
        await MediaImageDecodeGate.shared.release()
        if let image { cache.setObject(image, forKey: key) }
        return image
    }
}

private struct MediaThumbnailView: View {
    let url: URL
    var size: CGFloat = 44
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                // 未加载完成时显示黑底 + 旋转刷新图标。
                ZStack {
                    Color.black
                    ReadingRefreshIcon(size: 14, color: .white.opacity(0.85))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .task(id: url.path) {
            let loaded = await MediaImageCache.shared.image(for: url, maxPixelSize: size * 3)
            guard !Task.isCancelled else { return }
            image = loaded
        }
    }
}

/// 媒体类型小标签：在离线列表里区分文字、漫画、音乐、视频与图片。
struct MediaTypeTag: View {
    let text: String
    let systemImage: String
    var color: Color = ReadingTheme.accent

    var body: some View {
        Label(text, systemImage: systemImage)
            .font(.system(size: 10, weight: .semibold))
            .labelStyle(.titleAndIcon)
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
            .accessibilityLabel("类型：\(text)")
    }
}

struct MediaExportRoute: Identifiable {
    let id = UUID()
    let url: URL
}

/// 导出结果页：存储到文件或分享。
struct MediaExportResultView: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var saving = false

    var body: some View {
        ReadingNavigationStack {
            Form {
                Section {
                    Label(url.lastPathComponent, systemImage: "doc.zipper")
                    Button { saving = true } label: { Label("存储到文件", systemImage: "folder") }
                    ReadingShareLink(item: url) { Label("分享文件", systemImage: "square.and.arrow.up") }
                } footer: {
                    Text("导出的文件保存在临时目录，可通过系统面板保存或分享。")
                }
            }
            .navigationTitle("已导出")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } }
            }
            .sheet(isPresented: $saving) {
                FileExportPicker(url: url) { saving = false }
            }
        }
    }
}

/// 选择歌单 / 播放单 / 图库文件夹，并可现场新建文件夹。
struct AddToPlaylistSheet: View {
    let kind: MediaCollectionKind
    let title: String
    let onAdd: (MediaFolder) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = MediaLibraryStore.shared
    @State private var newFolderName = ""
    @State private var message: String?

    var body: some View {
        ReadingNavigationStack {
            List {
                Section {
                    Text(title).font(.subheadline).foregroundStyle(.secondary)
                } header: {
                    Text("添加到\(kind.title)")
                }
                Section("选择文件夹") {
                    ForEach(store.folders(for: kind)) { folder in
                        Button {
                            add(to: folder)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: folder.isPinned ? "pin.fill" : kind.systemImage)
                                    .foregroundStyle(ReadingTheme.accent)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(folder.name).foregroundStyle(.primary)
                                    Text("\(store.items(inFolder: folder.id).count) 项")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "plus.circle")
                                    .foregroundStyle(ReadingTheme.accent)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                Section("新建文件夹") {
                    HStack {
                        TextField("文件夹名称", text: $newFolderName)
                        Button("新建并添加") { createAndAdd() }
                            .disabled(newFolderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                if let message {
                    Section { Text(message).font(.caption).foregroundStyle(.red) }
                }
            }
            .navigationTitle("选择文件夹")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
    }

    private func add(to folder: MediaFolder) {
        do {
            try onAdd(folder)
            dismiss()
        } catch {
            message = error.localizedDescription
        }
    }

    private func createAndAdd() {
        do {
            let folder = try store.createFolder(kind: kind, name: newFolderName)
            try onAdd(folder)
            dismiss()
        } catch {
            message = error.localizedDescription
        }
    }
}

enum MediaPlaybackError: LocalizedError {
    case missingSource
    case emptyStreams
    case message(String)

    var errorDescription: String? {
        switch self {
        case .missingSource: "找不到对应的书源或章节信息，无法在线播放。"
        case .emptyStreams: "没有可用的音频地址。"
        case .message(let text): text
        }
    }
}

/// 由歌单/播放单条目解析出可播放的书籍、章节与书源。
@MainActor
enum MediaTrackResolver {
    struct ResolvedAudio {
        let streams: [AudioStreamRequest]
        let book: Book
        let source: BookSource
        let title: String
    }

    static func resolveAudio(
        item: MediaItem,
        library: BookLibraryModel?,
        activity: ReadingActivityModel?,
        sources: [BookSource]
    ) async throws -> ResolvedAudio {
        // 1. 导入到媒体库的本机文件
        if let url = MediaLibraryStore.shared.localFileURL(for: item) {
            return ResolvedAudio(streams: [AudioStreamRequest(url: url)], book: syntheticBook(item, type: 1),
                                 source: BookSource(bookSourceUrl: "local", bookSourceName: "本地音乐"), title: item.title)
        }
        // 2. 本地书章节（文件地址）
        if let chapterURL = item.chapterURL, let url = URL(string: chapterURL), url.isFileURL {
            return ResolvedAudio(streams: [AudioStreamRequest(url: url)], book: syntheticBook(item, type: 1),
                                 source: BookSource(bookSourceUrl: "local", bookSourceName: "本地音乐"), title: item.title)
        }
        // 3. 已缓存音频直接复用本地文件
        if let key = item.cacheKey, let cached = AudioTrackCache.shared.cachedStreams(forKey: key), !cached.isEmpty {
            let book: Book
            if let stored = library?.books.first(where: { $0.bookUrl == item.bookURL }) {
                book = stored
            } else {
                book = syntheticBook(item, type: 1)
            }
            let source = sources.first { $0.id == (item.origin ?? book.origin) }
                ?? BookSource(bookSourceUrl: item.origin ?? "offline", bookSourceName: "离线缓存")
            return ResolvedAudio(streams: cached, book: book, source: source, title: item.title)
        }
        // 4. 在线解析：按书源规则取回章节内容，再解析音频流
        let (book, chapter, baseSource) = try resolveRemote(item: item, kind: .music, library: library, sources: sources)
        var source = baseSource
        source.bookSourceType = 1
        let coordinator = ChapterContentCoordinator()
        let report = await coordinator.load(book: book, chapter: chapter, source: source,
                                            nextChapterURL: nil, forceRefresh: false).report
        if let failure = report.diagnostics.first(where: { $0.severity == .error }),
           report.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw MediaPlaybackError.message(failure.message)
        }
        let prepared = await AudioChapter.prepare(report, chapter: chapter, source: source)
        guard !prepared.streams.isEmpty else { throw MediaPlaybackError.emptyStreams }
        return ResolvedAudio(streams: prepared.streams, book: book, source: source,
                             title: prepared.title.isEmpty ? item.title : prepared.title)
    }

    static func resolveVideoSession(
        item: MediaItem,
        library: BookLibraryModel,
        activity: ReadingActivityModel,
        sources: [BookSource]
    ) throws -> ReaderVideoSession {
        let name = displayName(item)
        // 1. 导入到媒体库的本机视频
        if let url = MediaLibraryStore.shared.localFileURL(for: item) {
            let book = syntheticBook(item, type: 4)
            let chapter = BookChapter(url: url.absoluteString, title: item.title, bookUrl: book.bookUrl, index: 0)
            let reader = ReaderViewModel(book: book, chapters: [chapter], initialIndex: 0)
            return ReaderVideoSession(reader: reader, library: library, activity: activity)
        }
        // 2. 本地书章节（文件地址）
        if let chapterURL = item.chapterURL, let url = URL(string: chapterURL), url.isFileURL {
            let book = syntheticBook(item, type: 4)
            let chapter = BookChapter(url: chapterURL, title: item.chapterTitle ?? item.title, bookUrl: book.bookUrl, index: 0)
            let reader = ReaderViewModel(book: book, chapters: [chapter], initialIndex: 0)
            return ReaderVideoSession(reader: reader, library: library, activity: activity)
        }
        // 3. 已有视频缓存：不依赖书源即可离线播放
        if let bookURL = item.bookURL, let chapterURL = item.chapterURL,
           VideoCacheStore.shared.record(bookURL: bookURL, chapterURL: chapterURL) != nil {
            var book = Book(bookUrl: bookURL, name: name)
            book.type = 4
            book.origin = "local"
            let chapter = BookChapter(url: chapterURL, title: item.chapterTitle ?? item.title, bookUrl: bookURL,
                                      index: item.chapterIndex ?? 0)
            let reader = ReaderViewModel(book: book, chapters: [chapter], initialIndex: 0)
            return ReaderVideoSession(reader: reader, library: library, activity: activity)
        }
        // 4. 在线书源
        let (book, chapter, source) = try resolveRemote(item: item, kind: .video, library: library, sources: sources)
        let reader = ReaderViewModel(book: book, chapters: [chapter], initialIndex: 0, source: source)
        return ReaderVideoSession(reader: reader, library: library, activity: activity)
    }

    static func resolveRemote(
        item: MediaItem,
        kind: MediaCollectionKind,
        library: BookLibraryModel?,
        sources: [BookSource]
    ) throws -> (Book, BookChapter, BookSource) {
        guard let bookURL = item.bookURL, !bookURL.isEmpty,
              let chapterURL = item.chapterURL, !chapterURL.isEmpty else {
            throw MediaPlaybackError.missingSource
        }
        var book: Book
        if let stored = library?.books.first(where: { $0.bookUrl == bookURL }) {
            book = stored
        } else {
            book = Book(bookUrl: bookURL, name: displayName(item), origin: item.origin ?? "")
        }
        let originID = item.origin ?? book.origin
        guard let source = sources.first(where: {
            $0.bookSourceUrl == originID || $0.bookSourceUrl == book.origin || $0.id == originID
        }) else {
            throw MediaPlaybackError.missingSource
        }
        if book.type == 0 {
            book.type = kind == .video ? 4 : 1
        }
        let chapter = BookChapter(url: chapterURL, title: item.chapterTitle ?? item.title,
                                  bookUrl: book.bookUrl, index: item.chapterIndex ?? 0)
        return (book, chapter, source)
    }

    private static func displayName(_ item: MediaItem) -> String {
        if let name = item.bookName, !name.isEmpty { return name }
        return item.title
    }

    private static func syntheticBook(_ item: MediaItem, type: Int) -> Book {
        var book = Book(bookUrl: "media://\(item.kind.rawValue)/\(item.id)", name: displayName(item))
        book.type = type
        book.origin = "local"
        return book
    }
}

// MARK: - 媒体库（音乐歌单 / 视频播放单 / 图库）

struct MediaMusicView: View {
    var body: some View { MediaCollectionHomeView(kind: .music, showsCloseButton: true) }
}

struct MediaVideosView: View {
    var body: some View { MediaCollectionHomeView(kind: .video) }
}

struct MediaImagesView: View {
    var body: some View { MediaCollectionHomeView(kind: .image) }
}

/// 文件夹列表：置顶优先，支持新建、重命名、置顶、删除；长按或左滑都能操作。
struct MediaCollectionHomeView: View {
    let kind: MediaCollectionKind
    var showsCloseButton: Bool = false
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: BookLibraryModel
    @ObservedObject private var store = MediaLibraryStore.shared
    @ObservedObject private var groupLocks = SourceGroupLockStore.shared
    @State private var showsNewFolder = false
    @State private var newFolderName = ""
    @State private var renaming: MediaFolder?
    @State private var renameName = ""
    @State private var deleting: MediaFolder?
    @State private var swipeReset: [String: Int] = [:]
    @State private var message: String?

    var body: some View {
        List {
            Section {
                let folders = visibleFolders
                if folders.isEmpty {
                    Text(groupLocks.hasHiddenGroup
                         ? "文件夹中的内容属于已隐藏的书源分组，解锁后才会显示。"
                         : "还没有文件夹，点右上角「+」新建一个。")
                        .foregroundStyle(.secondary)
                }
                ForEach(folders) { folder in
                    NavigationLink {
                        MediaFolderDetailView(kind: kind, folderID: folder.id)
                    } label: {
                        folderRow(folder)
                    }
                    .id("\(folder.id)-\(swipeReset[folder.id] ?? 0)")
                    .contextMenu {
                        Button(folder.isPinned ? "取消置顶" : "置顶",
                               systemImage: folder.isPinned ? "pin.slash" : "pin") {
                            togglePinAnimated(folder)
                        }
                        Button("重命名", systemImage: "pencil") {
                            renameName = folder.name
                            renaming = folder
                        }
                        Divider()
                        Button("删除", systemImage: "trash", role: .destructive) {
                            deleting = folder
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button("删除") { deleting = folder }
                            .tint(.red)
                        Button("重命名") {
                            renameName = folder.name
                            renaming = folder
                        }
                        .tint(.blue)
                        Button(folder.isPinned ? "取消置顶" : "置顶") {
                            // 左滑操作后先关闭当前行再改变排序，避免行停留在滑动偏移状态并生硬跳到顶部。
                            togglePinAnimated(folder, resetSwipe: true)
                        }
                        .tint(.orange)
                    }
                }
            } header: {
                Text(kind.title)
            } footer: {
                Text("左滑或长按可置顶、重命名或删除；置顶的文件夹始终排在最前面。删除文件夹会一并移除其中的条目。")
            }
            if let message {
                Section { Text(message).font(.caption).foregroundStyle(.red) }
            }
        }
        .navigationTitle(kind.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsCloseButton {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                        .accessibilityLabel("关闭歌单")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { newFolderName = ""; showsNewFolder = true } label: {
                    Image(systemName: "folder.badge.plus")
                }
                .accessibilityLabel("新建文件夹")
            }
        }
        .alert("新建文件夹", isPresented: $showsNewFolder) {
            TextField("文件夹名称", text: $newFolderName)
            Button("创建") { createFolder() }
            Button("取消", role: .cancel) {}
        }
        .alert("重命名文件夹", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("文件夹名称", text: $renameName)
            Button("保存") { renameFolder() }
            Button("取消", role: .cancel) { renaming = nil }
        }
        .alert("删除文件夹", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("删除", role: .destructive) { confirmDelete() }
            Button("取消", role: .cancel) { cancelDelete() }
        } message: {
            if let folder = deleting {
                Text("将删除「\(folder.name)」及其中 \(store.items(inFolder: folder.id).count) 个条目，无法恢复。")
            }
        }
    }

    /// 隐藏分组下的条目与只含隐藏条目的文件夹不显示；空文件夹与本地文件保持显示。
    private var visibleFolders: [MediaFolder] {
        let filter = GroupLockContentFilter(books: library.books)
        return store.folders(for: kind).filter { folder in
            !filter.isFolderHidden(folder, items: store.items(inFolder: folder.id))
        }
    }

    private func visibleItems(in folderID: String) -> [MediaItem] {
        let filter = GroupLockContentFilter(books: library.books)
        return store.items(inFolder: folderID).filter { !filter.isHidden($0) }
    }

    private func folderRow(_ folder: MediaFolder) -> some View {
        let items = visibleItems(in: folder.id)
        let pinned = items.filter(\.isPinned).count
        return HStack(spacing: 12) {
            Image(systemName: folder.isPinned ? "pin.fill" : kind.systemImage)
                .foregroundStyle(folder.isPinned ? Color.orange : ReadingTheme.accent)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(folder.name).font(.body.weight(.medium)).lineLimit(1)
                    if folder.isPinned {
                        Text("置顶").font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                    }
                }
                Text(pinned > 0 ? "\(items.count) 项 · 置顶 \(pinned)" : "\(items.count) 项")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func createFolder() {
        do {
            _ = try store.createFolder(kind: kind, name: newFolderName)
            message = nil
        } catch { message = error.localizedDescription }
    }

    private func renameFolder() {
        guard let folder = renaming else { return }
        do {
            try store.renameFolder(id: folder.id, name: renameName)
            renaming = nil
            message = nil
        } catch { message = error.localizedDescription }
    }

    private func togglePin(_ folder: MediaFolder) {
        do { try store.togglePinFolder(id: folder.id) }
        catch { message = error.localizedDescription }
    }

    /// 置顶/取消置顶统一使用弹簧动画；左滑触发时同步重置行标识以收起滑动操作，动画与长按置顶一致。
    private func togglePinAnimated(_ folder: MediaFolder, resetSwipe: Bool = false) {
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
            togglePin(folder)
            if resetSwipe { swipeReset[folder.id, default: 0] += 1 }
        }
    }

    private func deleteFolder(_ folder: MediaFolder) {
        do {
            try store.deleteFolder(id: folder.id)
            message = nil
        } catch { message = error.localizedDescription }
    }

    private func confirmDelete() {
        guard let folder = deleting else { return }
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
            deleteFolder(folder)
            deleting = nil
            swipeReset[folder.id, default: 0] += 1
        }
    }

    /// 取消删除时让已滑开的行平滑收回原位，避免列表先闪回再恢复。
    private func cancelDelete() {
        guard let folder = deleting else { return }
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
            deleting = nil
            swipeReset[folder.id, default: 0] += 1
        }
    }
}

/// 文件夹详情：条目列表、置顶/排序/移动、导入本机文件、相册选图、缓存图片书与导出。
struct MediaFolderDetailView: View {
    let kind: MediaCollectionKind
    let folderID: String

    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var activity: ReadingActivityModel
    @EnvironmentObject private var sources: SourceLibraryModel
    @ObservedObject private var store = MediaLibraryStore.shared
    @ObservedObject private var videoCache = VideoCacheStore.shared
    @ObservedObject private var groupLocks = SourceGroupLockStore.shared

    @State private var showsFileImporter = false
    @State private var showsImageCachePicker = false
    @State private var selectedPhotos: [PhotosPickerItem] = []
    @State private var message: String?
    @State private var busyMessage: String?
    @State private var queueRoute: MusicQueueRoute?
    @State private var playingVideo: MediaItem?
    @State private var previewImage: MediaItem?
    @State private var exportRoute: MediaExportRoute?
    @State private var movingItem: MediaItem?
    @State private var removingItem: MediaItem?
    @State private var itemSwipeReset: [String: Int] = [:]

    private struct MusicQueueRoute: Identifiable {
        let id = UUID()
        let folderID: String
        let itemID: String?
    }

    var body: some View {
        let allItems = store.items(inFolder: folderID)
        let filter = GroupLockContentFilter(books: library.books)
        let items = allItems.filter { !filter.isHidden($0) }
        let hasHiddenItems = items.count < allItems.count
        List {
            if let busyMessage {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(busyMessage).font(.subheadline)
                    }
                }
            }
            Section {
                addButtons
                if let message {
                    Text(message).font(.caption).foregroundStyle(message.hasPrefix("已") ? Color.secondary : Color.red)
                }
            }
            if kind == .music, !items.isEmpty {
                Section {
                    Button {
                        queueRoute = MusicQueueRoute(folderID: folderID, itemID: nil)
                    } label: {
                        Label("播放全部（\(items.count) 首）", systemImage: "play.circle.fill")
                    }
                }
            }
            Section("条目（\(items.count)）") {
                if items.isEmpty {
                    Text(hasHiddenItems
                         ? "该文件夹中的内容属于已隐藏的书源分组，输入密码解锁后才会显示。"
                         : emptyHint)
                        .foregroundStyle(.secondary)
                }
                ForEach(items) { item in
                    itemRow(item)
                        .id("\(item.id)-\(itemSwipeReset[item.id] ?? 0)")
                }
            }
        }
        .navigationTitle(store.folder(id: folderID)?.name ?? kind.title)
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $showsFileImporter, allowedContentTypes: importTypes, allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): importFiles(urls)
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { message = error.localizedDescription }
            }
        }
        .sheet(isPresented: $showsImageCachePicker) {
            GalleryBookPickerSheet { book, source in
                Task { await cacheImages(book: book, source: source) }
            }
        }
        .fullScreenCover(item: $queueRoute) { route in
            MediaQueuePlayerView(folderID: route.folderID, startItemID: route.itemID)
        }
        .fullScreenCover(item: $playingVideo) { item in
            MediaVideoPlayerScreen(item: item)
        }
        .sheet(item: $previewImage) { item in
            MediaImageViewerScreen(item: item)
        }
        .sheet(item: $exportRoute) { route in
            MediaExportResultView(url: route.url)
        }
        .confirmationDialog("移动到其他文件夹", isPresented: Binding(get: { movingItem != nil }, set: { if !$0 { movingItem = nil } }), titleVisibility: .visible) {
            let targets = store.folders(for: kind).filter { $0.id != folderID }
            ForEach(targets) { folder in
                Button(folder.name) {
                    if let item = movingItem { move(item, to: folder) }
                    movingItem = nil
                }
            }
            if targets.isEmpty {
                Button("没有其他文件夹") { movingItem = nil }
                    .disabled(true)
            }
            Button("取消", role: .cancel) { movingItem = nil }
        }
        .alert("移除条目", isPresented: Binding(get: { removingItem != nil }, set: { if !$0 { removingItem = nil } }), presenting: removingItem) { item in
            Button("移除", role: .destructive) {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                    do { try store.removeItem(id: item.id); message = nil } catch { message = error.localizedDescription }
                    removingItem = nil
                    itemSwipeReset[item.id, default: 0] += 1
                }
            }
            Button("取消", role: .cancel) {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                    removingItem = nil
                    itemSwipeReset[item.id, default: 0] += 1
                }
            }
        } message: { item in
            Text("从「\(store.folder(id: folderID)?.name ?? kind.title)」移除「\(item.title)」？导入到媒体库的本地文件会一并删除。")
        }
    }

    private var emptyHint: String {
        switch kind {
        case .music: "还没有歌曲。可在音乐播放页右上角菜单「加入歌单」，或点上方导入本机音乐。"
        case .video: "还没有视频。可在视频播放页右上角菜单「加入视频播放单」，或点上方导入本机视频。"
        case .image: "还没有图片。可从相册添加、导入图片文件，或把整本图片书缓存到图库。"
        }
    }

    @ViewBuilder private var addButtons: some View {
        switch kind {
        case .music, .video:
            Button {
                showsFileImporter = true
            } label: {
                Label(kind == .music ? "导入本机音乐" : "导入本机视频", systemImage: "square.and.arrow.down")
            }
        case .image:
            PhotosPicker(selection: $selectedPhotos, maxSelectionCount: 30, matching: .images) {
                Label("从相册添加图片", systemImage: "photo.badge.plus")
            }
            .onChange(of: selectedPhotos.map(\.itemIdentifier)) { _ in
                guard !selectedPhotos.isEmpty else { return }
                let picked = selectedPhotos
                selectedPhotos = []
                Task { await addPhotos(picked) }
            }
            Button {
                showsFileImporter = true
            } label: {
                Label("导入图片文件", systemImage: "photo.on.rectangle")
            }
            Button {
                showsImageCachePicker = true
            } label: {
                Label("缓存图片书到图库", systemImage: "arrow.down.to.line")
            }
        }
    }

    private var importTypes: [UTType] {
        switch kind {
        case .music: [.audio]
        case .video: [.movie, .video, .audiovisualContent]
        case .image: [.image]
        }
    }

    @ViewBuilder private func itemRow(_ item: MediaItem) -> some View {
        Button {
            open(item)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: rowIcon(item))
                    .foregroundStyle(item.isPinned ? Color.orange : ReadingTheme.accent)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(item.title).lineLimit(1).foregroundStyle(.primary)
                        if item.isPinned {
                            Text("置顶").font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Color.orange.opacity(0.14), in: Capsule())
                        }
                    }
                    let subtitle = item.displaySubtitle
                    if !subtitle.isEmpty {
                        Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                if kind == .image, let url = store.localFileURL(for: item) {
                    MediaThumbnailView(url: url)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(item.isPinned ? "取消置顶" : "置顶", systemImage: item.isPinned ? "pin.slash" : "pin") {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                    try? store.togglePinItem(id: item.id)
                }
            }
            Button("上移", systemImage: "arrow.up") { try? store.moveItem(id: item.id, direction: -1) }
            Button("下移", systemImage: "arrow.down") { try? store.moveItem(id: item.id, direction: 1) }
            Button("移动到其他文件夹", systemImage: "folder") { movingItem = item }
            Button("导出", systemImage: "square.and.arrow.up") { exportItem(item) }
            Divider()
            Button("移除", systemImage: "trash", role: .destructive) { removingItem = item }
        }
        .swipeActions(edge: .leading) {
            Button(item.isPinned ? "取消置顶" : "置顶") {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                    try? store.togglePinItem(id: item.id)
                    itemSwipeReset[item.id, default: 0] += 1
                }
            }
            .tint(.orange)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("移除") { removingItem = item }
                .tint(.red)
            Button("导出") { exportItem(item) }
        }
    }

    private func rowIcon(_ item: MediaItem) -> String {
        switch kind {
        case .music: item.cacheKey != nil ? "music.note" : "music.note.list"
        case .video: "play.rectangle"
        case .image: "photo"
        }
    }

    private func open(_ item: MediaItem) {
        switch kind {
        case .music:
            queueRoute = MusicQueueRoute(folderID: folderID, itemID: item.id)
        case .video:
            playingVideo = item
        case .image:
            previewImage = item
        }
    }

    private func move(_ item: MediaItem, to folder: MediaFolder) {
        do {
            try store.moveItem(id: item.id, toFolder: folder.id)
            message = "已移动到「\(folder.name)」"
        } catch { message = error.localizedDescription }
    }

    private func importFiles(_ urls: [URL]) {
        var added = 0
        for url in urls {
            do {
                let relative = try store.importLocalFile(from: url, kind: kind)
                let title = url.deletingPathExtension().lastPathComponent
                _ = try store.addItem(kind: kind, folderID: folderID,
                                      title: title.isEmpty ? url.lastPathComponent : title,
                                      subtitle: kind == .music ? "本机音乐" : "本机视频",
                                      identity: relative, localFileName: relative)
                added += 1
            } catch {
                message = error.localizedDescription
            }
        }
        if added > 0 { message = "已导入 \(added) 个文件" }
    }

    private func addPhotos(_ picked: [PhotosPickerItem]) async {
        var added = 0
        let baseCount = store.items(inFolder: folderID).count
        for (index, photo) in picked.enumerated() {
            do {
                guard let data = try await photo.loadTransferable(type: Data.self), !data.isEmpty else { continue }
                let jpeg = UIImage(data: data)?.jpegData(compressionQuality: 0.92) ?? data
                _ = try store.storeImage(data: jpeg, preferredName: "photo-\(Int(Date().timeIntervalSince1970))-\(index).jpg",
                                         title: "图片 \(baseCount + index + 1)", folderID: folderID)
                added += 1
            } catch {
                message = error.localizedDescription
            }
        }
        if added > 0 { message = "已添加 \(added) 张图片" }
    }

    private func cacheImages(book: Book, source: BookSource) async {
        busyMessage = "正在读取《\(book.name)》的目录…"
        defer { busyMessage = nil }
        do {
            let db = try LegadoDatabase.shared()
            var chapters = try await db.loadChapters(bookURL: book.id)
            if chapters.isEmpty {
                let report = await NetworkBookService().loadChapters(book: book, source: source)
                chapters = report.chapters
            }
            guard !chapters.isEmpty else {
                message = "这本书没有可缓存的章节。"
                return
            }
            let result = try await GalleryCacheService.shared.cacheImages(
                book: book, chapters: chapters, source: source, folderID: nil, folderName: nil
            ) { progress, count in
                busyMessage = "缓存图片 \(Int((progress * 100).rounded()))% · 已保存 \(count) 张"
            }
            var text = "已缓存 \(result.imageCount) 张图片到图库「\(result.folderName)」"
            if result.failedCount > 0 { text += "，\(result.failedCount) 张失败" }
            message = text
        } catch {
            message = error.localizedDescription
        }
    }

    private func exportItem(_ item: MediaItem) {
        do {
            switch kind {
            case .image:
                guard let url = store.localFileURL(for: item) else { throw MediaPlaybackError.missingSource }
                exportRoute = MediaExportRoute(url: url)
            case .music:
                if let url = store.localFileURL(for: item) {
                    exportRoute = MediaExportRoute(url: url)
                } else if let key = item.cacheKey, let entry = AudioTrackCache.shared.entry(forKey: key) {
                    exportRoute = MediaExportRoute(url: try AudioTrackCache.shared.exportURL(for: entry))
                } else {
                    message = "先在音乐播放页缓存本章，再导出。"
                }
            case .video:
                if let url = store.localFileURL(for: item) {
                    exportRoute = MediaExportRoute(url: url)
                } else if let bookURL = item.bookURL, let chapterURL = item.chapterURL,
                          let record = videoCache.record(bookURL: bookURL, chapterURL: chapterURL) {
                    exportRoute = MediaExportRoute(url: try videoCache.exportURL(for: record))
                } else {
                    message = "先在视频播放页缓存本集，再导出。"
                }
            }
        } catch {
            message = "导出失败：\(error.localizedDescription)"
        }
    }
}

/// 选择要缓存图片到图库的图片/漫画书。
private struct GalleryBookPickerSheet: View {
    let onPick: (Book, BookSource) -> Void
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var sources: SourceLibraryModel
    @ObservedObject private var groupLocks = SourceGroupLockStore.shared

    var body: some View {
        let books = library.books.filter { book in
            !groupLocks.isSourceLocked(book.origin)
                && sources.sources.contains { source in
                    source.id == book.origin && source.enabled && (source.bookSourceType == 2 || book.type == 2)
                }
        }
        ReadingNavigationStack {
            List {
                if books.isEmpty {
                    Text("书架中没有图片/漫画书源的书。").foregroundStyle(.secondary)
                }
                ForEach(books) { book in
                    Button {
                        guard let source = sources.sources.first(where: { $0.id == book.origin }) else { return }
                        dismiss()
                        onPick(book, source)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(book.name).foregroundStyle(.primary)
                            Text(book.author.isEmpty ? "图片书" : book.author)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("缓存图片到图库")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
    }
}

/// 全屏图片查看：支持导出单张图片。
struct MediaImageViewerScreen: View {
    let item: MediaItem
    @Environment(\.dismiss) private var dismiss
    @State private var exportRoute: MediaExportRoute?
    @State private var message: String?
    @State private var image: UIImage?

    var body: some View {
        ReadingNavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let url = MediaLibraryStore.shared.localFileURL(for: item) {
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                    } else {
                        // 未加载完成时显示黑底 + 旋转刷新图标。
                        ReadingRefreshIcon(size: 28)
                    }
                } else {
                    Text("图片文件不存在，可能已被清理。")
                        .foregroundStyle(.white.opacity(0.8))
                }
            }
            .task(id: item.id) {
                guard let url = MediaLibraryStore.shared.localFileURL(for: item) else { return }
                let pixelSize = max(UIScreen.main.bounds.width, UIScreen.main.bounds.height) * UIScreen.main.scale
                image = await MediaImageCache.shared.image(for: url, maxPixelSize: pixelSize)
            }
            .navigationTitle(item.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("导出") {
                        guard let url = MediaLibraryStore.shared.localFileURL(for: item) else {
                            message = "图片文件不存在。"
                            return
                        }
                        exportRoute = MediaExportRoute(url: url)
                    }
                }
            }
            .alert("导出图片", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("好") { message = nil }
            } message: { Text(message ?? "") }
        }
        .sheet(item: $exportRoute) { route in
            MediaExportResultView(url: route.url)
        }
    }
}

/// 从视频播放单点开的播放页：按条目构造阅读器会话并全屏播放。
struct MediaVideoPlayerScreen: View {
    let item: MediaItem
    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var activity: ReadingActivityModel
    @EnvironmentObject private var sources: SourceLibraryModel
    @Environment(\.dismiss) private var dismiss
    @State private var session: ReaderVideoSession?
    @State private var error: String?

    var body: some View {
        Group {
            if let session {
                ReaderVideoView(session: session, onFinish: { _ in })
            } else if let error {
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle)
                        .foregroundStyle(.orange)
                    Text(error)
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                    Button("关闭") { dismiss() }
                        .readingProminentButtonStyle()
                }
                .padding(24)
            } else {
                ProgressView("正在打开视频…")
            }
        }
        .task { prepare() }
    }

    private func prepare() {
        guard session == nil, error == nil else { return }
        do {
            session = try MediaTrackResolver.resolveVideoSession(
                item: item, library: library, activity: activity, sources: sources.sources
            )
        } catch {
            self.error = error.localizedDescription
        }
    }
}
