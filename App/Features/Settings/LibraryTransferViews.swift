import SwiftUI
import UniformTypeIdentifiers

struct AndroidLibraryImportView: View {
    @EnvironmentObject private var books: BookLibraryModel
    @EnvironmentObject private var sources: SourceLibraryModel
    @EnvironmentObject private var rules: ReplaceRuleLibraryModel
    @State private var picking = false
    @State private var preview: AndroidLibraryImport?
    @State private var selected = Set<ImportSection>()
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                Button("选择 ZIP 备份") { picking = true }
                if busy { ProgressView() }
                if let message { Text(message) }
            } footer: { Text("从 Android 阅读导出的备份中选择要导入的数据。同一书籍保留较新的进度，已有书源和净化规则优先。") }
            if let preview {
                Section("导入内容") {
                    ForEach(ImportSection.allCases, id: \.self) { section in
                        let count = preview.count(section)
                        if count > 0 {
                            Toggle("\(section.title)（\(count)）", isOn: Binding(
                                get: { selected.contains(section) },
                                set: { if $0 { selected.insert(section) } else { selected.remove(section) } }
                            ))
                        }
                    }
                    if preview.skippedLocalBooks > 0 {
                        Text("\(preview.skippedLocalBooks) 本本地书需要另行导入原文件。")
                    }
                    Button("导入已选内容") { Task { await restore(preview) } }.disabled(selected.isEmpty)
                }
            }
        }
        .navigationTitle("导入阅读备份")
        .disabled(busy)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.zip]) { result in
            do {
                let url = try result.get()
                Task { await inspect(url) }
            } catch { if (error as NSError).code != NSUserCancelledError { message = error.localizedDescription } }
        }
    }

    private func inspect(_ url: URL) async {
        busy = true
        defer { busy = false }
        preview = nil
        message = nil
        do {
            let value = try await Task.detached(priority: .userInitiated) {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                return try AndroidLibraryImport(url: url)
            }.value
            selected = Set(ImportSection.allCases.filter { value.count($0) > 0 })
            preview = value
            message = selected.isEmpty ? "备份中没有可导入的数据。" : url.lastPathComponent
        } catch { message = error.localizedDescription }
    }

    private func restore(_ value: AndroidLibraryImport) async {
        busy = true
        defer { busy = false }
        do {
            await books.waitForLibraryWrites()
            await sources.waitForLibraryWrites()
            await rules.waitForLibraryWrites()
            let db = try LegadoDatabase.shared()
            try await db.restoreLibrary(value, sections: selected, legacyRulesURL: LibraryRuleRepository.legacyURL)
            try await db.applyImportedPreferences()
            await books.load()
            await sources.load(force: true)
            await rules.load()
            preview = nil
            message = "导入完成"
        } catch { message = error.localizedDescription }
    }
}

struct OfflineBooksView: View {
    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var sources: SourceLibraryModel
    @EnvironmentObject private var activity: ReadingActivityModel
    @ObservedObject private var videoCache = VideoCacheStore.shared
    @ObservedObject private var audioCache = AudioTrackCache.shared
    @ObservedObject private var mediaLibrary = MediaLibraryStore.shared
    @ObservedObject private var groupLocks = SourceGroupLockStore.shared
    @State private var progress: [OfflineEditionProgress] = []
    @State private var scope = OfflineEditions.Scope.nextTen
    @State private var picking = false
    @State private var loading = false
    @State private var message: String?
    @State private var removal: OfflineEditionProgress?
    @State private var exportedIDs: Set<String> = []
    @State private var exportBook: Book?
    @State private var comicExport: ComicExportFile?
    @State private var exportingID: String?
    @State private var filter: CacheFilter = .all
    @State private var audioEntries: [AudioCacheEntry] = []
    @State private var exportRoute: MediaExportRoute?
    @State private var removingAudio: AudioCacheEntry?
    @State private var removingVideo: VideoCacheRecord?
    @State private var playingVideo: MediaItem?
    @State private var removingImageFolder: MediaFolder?
    @State private var exportingGalleryID: String?
    private static let exportedDefaultsKey = "offlineEditionExportedIDs"

    private enum CacheFilter: String, CaseIterable, Identifiable {
        case all, text, comic, music, video, image

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: "全部"
            case .text: "文字"
            case .comic: "漫画"
            case .music: "音乐"
            case .video: "视频"
            case .image: "图片"
            }
        }
    }

    private var showsOfflineBooks: Bool { filter == .all || filter == .text || filter == .comic }
    private var showsMusic: Bool { filter == .all || filter == .music }
    private var showsVideo: Bool { filter == .all || filter == .video }
    private var showsImage: Bool { filter == .all || filter == .image }

    /// 隐藏分组下的离线书籍、音乐、视频与图库内容不在列表中显示。
    private var contentFilter: GroupLockContentFilter {
        GroupLockContentFilter(books: library.books)
    }

    private var visibleAudioEntries: [AudioCacheEntry] {
        let filter = contentFilter
        return audioEntries.filter { entry in
            let bookURL = entry.key.split(separator: "|", maxSplits: 1).first.map(String.init)
            return !filter.isHidden(origin: nil, bookURL: bookURL, bookName: entry.bookName)
        }
    }

    private var visibleVideoRecords: [VideoCacheRecord] {
        let filter = contentFilter
        return videoCache.records.filter {
            !filter.isHidden(origin: $0.origin, bookURL: $0.bookURL, bookName: $0.bookName)
        }
    }

    private var visibleAudioTasks: [AudioCacheTask] {
        let filter = contentFilter
        return audioCache.tasks.filter { task in
            let bookURL = task.key.split(separator: "|", maxSplits: 1).first.map(String.init)
            return !filter.isHidden(origin: nil, bookURL: bookURL, bookName: task.bookName)
        }
    }

    private var visibleVideoTasks: [VideoCacheTask] {
        let filter = contentFilter
        return videoCache.tasks.filter {
            !filter.isHidden(origin: nil, bookURL: $0.bookURL, bookName: $0.bookName)
        }
    }

    private var visibleImageFolders: [MediaFolder] {
        let filter = contentFilter
        return mediaLibrary.folders(for: .image).filter { folder in
            !filter.isFolderHidden(folder, items: mediaLibrary.items(inFolder: folder.id))
        }
    }

    private func visibleMediaCount(_ kind: MediaCollectionKind) -> Int {
        let filter = contentFilter
        return mediaLibrary.allItems(kind: kind).filter { !filter.isHidden($0) }.count
    }

    var body: some View {
        List {
            Section {
                Picker("筛选类型", selection: $filter) {
                    ForEach(CacheFilter.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                Button("选择要下载的书") { picking = true }.disabled(loading)
                if loading { ProgressView("读取目录") }
                if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
            } footer: {
                Text("整书离线、音乐、视频与图片缓存都汇总在这里，可按类型筛选并导出。")
            }
            Section("歌单 · 播放单 · 图库") {
                NavigationLink {
                    MediaCollectionHomeView(kind: .music)
                } label: {
                    mediaCenterLabel("音乐歌单", icon: "music.note.list", count: visibleMediaCount(.music))
                }
                NavigationLink {
                    MediaCollectionHomeView(kind: .video)
                } label: {
                    mediaCenterLabel("视频播放单", icon: "play.rectangle.on.rectangle", count: visibleMediaCount(.video))
                }
                NavigationLink {
                    MediaCollectionHomeView(kind: .image)
                } label: {
                    mediaCenterLabel("图库", icon: "photo.on.rectangle.angled", count: visibleMediaCount(.image))
                }
            }
            if showsOfflineBooks {
                Section("整书离线（文字 / 漫画）") {
                    if filteredProgress.isEmpty {
                        Text("还没有整书离线任务，点上方「选择要下载的书」开始缓存。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(filteredProgress) { item in
                        offlineRow(item)
                    }
                }
            }
            if showsMusic {
                let tasks = visibleAudioTasks
                let entries = visibleAudioEntries
                if !tasks.isEmpty {
                    Section("音乐缓存任务（\(tasks.count)）") {
                        ForEach(tasks) { task in
                            audioTaskRow(task)
                        }
                    }
                }
                Section("音乐缓存（\(entries.count)）") {
                    if entries.isEmpty && tasks.isEmpty {
                        Text("还没有缓存的音乐，在音乐播放页点缓存后会记录在这里。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(entries) { entry in
                        audioRow(entry)
                    }
                }
            }
            if showsVideo {
                let tasks = visibleVideoTasks
                let records = visibleVideoRecords
                if !tasks.isEmpty {
                    Section("视频缓存任务（\(tasks.count)）") {
                        ForEach(tasks) { task in
                            videoTaskRow(task)
                        }
                    }
                }
                Section("视频缓存（\(records.count)）") {
                    if records.isEmpty && tasks.isEmpty {
                        Text("还没有缓存的视频，在视频播放页右上角菜单点「缓存本集」。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(records) { record in
                        videoRow(record)
                    }
                }
            }
            if showsImage {
                let folders = visibleImageFolders
                Section("图片缓存 · 图库文件夹（\(folders.count)）") {
                    ForEach(folders) { folder in
                        galleryRow(folder)
                    }
                }
            }
        }
        .navigationTitle("整书离线")
        .sheet(isPresented: $picking) {
            ReadingNavigationStack {
                List {
                    Picker("下载范围", selection: $scope) {
                        Text("从当前章起 10 章").tag(OfflineEditions.Scope.nextTen)
                        Text("全书").tag(OfflineEditions.Scope.wholeBook)
                    }
                    let available = library.books.filter { book in
                        !groupLocks.isSourceLocked(book.origin)
                            && sources.sources.contains { $0.id == book.origin && $0.enabled && [0, 2].contains($0.bookSourceType) }
                    }
                    if available.isEmpty { Text("书架中没有可下载的文字书或漫画。") }
                    ForEach(available) { book in
                        Button(book.name) { picking = false; Task { await add(book) } }
                    }
                }
                .navigationTitle("选择书籍")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { picking = false } } }
            }
        }
        .sheet(item: $exportBook) { book in
            ReadingCopySheet(book: book) { markExported(book.id) }
        }
        .sheet(item: $comicExport) { file in
            ComicExportResultView(file: file)
        }
        .sheet(item: $exportRoute) { route in
            MediaExportResultView(url: route.url)
        }
        .fullScreenCover(item: $playingVideo) { item in
            MediaVideoPlayerScreen(item: item)
        }
        .alert(item: $removal) { item in
            Alert(title: Text("移除《\(item.title)》的离线下载？"), primaryButton: .destructive(Text("移除")) {
                clearExported(item.id)
                perform { try await OfflineEditions.shared.remove(item.id) }
            }, secondaryButton: .cancel())
        }
        .alert("移除音频缓存", isPresented: Binding(get: { removingAudio != nil }, set: { if !$0 { removingAudio = nil } }), presenting: removingAudio) { entry in
            Button("移除", role: .destructive) {
                AudioTrackCache.shared.remove(entryID: entry.id)
                removingAudio = nil
                reloadAudioEntries()
            }
            Button("取消", role: .cancel) { removingAudio = nil }
        } message: { entry in
            Text("将删除「\(entry.displayTitle)」的本地音频缓存（\(byteText(entry.byteCount))），再次播放需重新缓存。")
        }
        .alert("移除视频缓存", isPresented: Binding(get: { removingVideo != nil }, set: { if !$0 { removingVideo = nil } }), presenting: removingVideo) { record in
            Button("移除", role: .destructive) {
                videoCache.remove(id: record.id)
                removingVideo = nil
            }
            Button("取消", role: .cancel) { removingVideo = nil }
        } message: { record in
            Text("将删除「\(record.displayTitle)」的本地视频缓存（\(byteText(record.byteCount))）。")
        }
        .alert("删除图库文件夹", isPresented: Binding(get: { removingImageFolder != nil }, set: { if !$0 { removingImageFolder = nil } }), presenting: removingImageFolder) { folder in
            Button("删除", role: .destructive) {
                do { try mediaLibrary.deleteFolder(id: folder.id) } catch { message = error.localizedDescription }
                removingImageFolder = nil
            }
            Button("取消", role: .cancel) { removingImageFolder = nil }
        } message: { folder in
            Text("将删除「\(folder.name)」及其中 \(mediaLibrary.items(inFolder: folder.id).count) 张图片，无法恢复。")
        }
        .onChange(of: audioCache.tasks) { tasks in
            if tasks.isEmpty { reloadAudioEntries() }
        }
        .task {
            exportedIDs = Set(UserDefaults.standard.stringArray(forKey: Self.exportedDefaultsKey) ?? [])
            reloadAudioEntries()
            do {
                try await OfflineEditions.shared.activate(sources: sources.sources)
                for await items in try await OfflineEditions.shared.observe() { progress = items }
            } catch { message = error.localizedDescription }
        }
    }

    // MARK: - 行视图

    private func mediaCenterLabel(_ title: String, icon: String, count: Int) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(ReadingTheme.accent).frame(width: 24)
            Text(title)
            Spacer()
            Text("\(count)").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var filteredProgress: [OfflineEditionProgress] {
        let filter = contentFilter
        let visible = progress.filter {
            !filter.isHidden(origin: nil, bookURL: $0.id, bookName: $0.title)
        }
        switch self.filter {
        case .text: return visible.filter { !isComic($0) }
        case .comic: return visible.filter { isComic($0) }
        default: return visible
        }
    }

    private func isComic(_ item: OfflineEditionProgress) -> Bool {
        if item.textSaved > 0 { return false }
        return item.imagesFound > 0 || item.imagesSaved > 0
    }

    @ViewBuilder private func offlineRow(_ item: OfflineEditionProgress) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(item.title).font(.headline)
                MediaTypeTag(text: isComic(item) ? "漫画" : "文字",
                             systemImage: isComic(item) ? "photo.on.rectangle" : "book",
                             color: isComic(item) ? ReadingTheme.coral : ReadingTheme.accent)
                if exportedIDs.contains(item.id) { ExportedTag() }
            }
            ProgressView(value: Double(item.saved), total: Double(max(1, item.total)))
            Text("\(status(item)) · 正文 \(item.textSaved)/\(item.total) 章").font(.caption)
            if item.imagesFound > 0 { Text("图片 \(item.imagesSaved)/\(item.imagesFound)").font(.caption) }
            if let cause = item.message { Text(cause).font(.caption).foregroundStyle(.secondary) }
            HStack {
                if item.state == .waiting {
                    Button("暂停") { perform { try await OfflineEditions.shared.pause(item.id) } }
                } else if item.state == .paused || item.failed > 0 {
                    Button(item.failed > 0 ? "重试失败章节" : "继续") {
                        perform { try await OfflineEditions.shared.activate(sources: sources.sources); try await OfflineEditions.shared.resume(item.id) }
                    }
                }
                Button(exportingID == item.id ? "导出中…" : "导出") { beginExport(item) }
                    .disabled(exportingID != nil || (item.textSaved == 0 && item.imagesSaved == 0))
                Spacer()
                Button("移除下载", role: .destructive) { removal = item }
            }.buttonStyle(.borderless)
        }
    }

    private func audioTaskRow(_ task: AudioCacheTask) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(task.displayTitle).font(.headline).lineLimit(2)
                MediaTypeTag(text: "音乐", systemImage: "music.note", color: ReadingTheme.coral)
                Text("缓存中").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(ReadingTheme.accent)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(ReadingTheme.accent.opacity(0.14), in: Capsule())
            }
            if !task.displaySubtitle.isEmpty, task.displaySubtitle != task.displayTitle {
                Text(task.displaySubtitle).font(.caption).foregroundStyle(.secondary)
            }
            ProgressView(value: task.progress)
            HStack {
                Text("\(Int((task.progress * 100).rounded()))%")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Button("取消缓存", role: .destructive) {
                    audioCache.cancelCaching(forKey: task.key)
                }.buttonStyle(.borderless)
            }
        }
    }

    private func videoTaskRow(_ task: VideoCacheTask) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(task.displayTitle).font(.headline).lineLimit(2)
                MediaTypeTag(text: "视频", systemImage: "play.rectangle", color: ReadingTheme.accent)
                Text("缓存中").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(ReadingTheme.accent)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(ReadingTheme.accent.opacity(0.14), in: Capsule())
            }
            if !task.displaySubtitle.isEmpty, task.displaySubtitle != task.displayTitle {
                Text(task.displaySubtitle).font(.caption).foregroundStyle(.secondary)
            }
            ProgressView(value: task.progress)
            HStack {
                Text("\(Int((task.progress * 100).rounded()))%")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Button("取消缓存", role: .destructive) {
                    videoCache.cancel(id: task.id)
                }.buttonStyle(.borderless)
            }
        }
    }

    private func audioRow(_ entry: AudioCacheEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(entry.displayTitle).font(.headline).lineLimit(2)
                MediaTypeTag(text: "音乐", systemImage: "music.note", color: ReadingTheme.coral)
            }
            if !entry.bookName.isEmpty, entry.bookName != entry.displayTitle {
                Text(entry.bookName).font(.caption).foregroundStyle(.secondary)
            }
            Text("\(entry.fileCount) 个音频文件 · \(byteText(entry.byteCount))")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("导出") { exportAudio(entry) }
                Spacer()
                Button("移除", role: .destructive) { removingAudio = entry }
            }.buttonStyle(.borderless)
        }
    }

    private func videoRow(_ record: VideoCacheRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(record.displayTitle).font(.headline).lineLimit(2)
                MediaTypeTag(text: "视频", systemImage: "play.rectangle", color: ReadingTheme.accent)
                if record.isHLS {
                    Text("HLS").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                }
            }
            if !record.bookName.isEmpty, record.bookName != record.displayTitle {
                Text(record.bookName).font(.caption).foregroundStyle(.secondary)
            }
            Text("\(record.fileCount) 个文件 · \(byteText(record.byteCount))")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("播放") { playingVideo = mediaItem(for: record) }
                Button("导出") { exportVideo(record) }
                Spacer()
                Button("移除", role: .destructive) { removingVideo = record }
            }.buttonStyle(.borderless)
        }
    }

    private func galleryRow(_ folder: MediaFolder) -> some View {
        let items = mediaLibrary.items(inFolder: folder.id)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(folder.name).font(.headline)
                MediaTypeTag(text: "图片", systemImage: "photo", color: ReadingTheme.accent)
                if folder.isPinned {
                    Text("置顶").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                }
            }
            Text("\(items.count) 张图片").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button(exportingGalleryID == folder.id ? "导出中…" : "导出") { exportGallery(folder) }
                    .disabled(items.isEmpty || exportingGalleryID != nil)
                Spacer()
                Button("删除文件夹", role: .destructive) { removingImageFolder = folder }
            }.buttonStyle(.borderless)
        }
    }

    // MARK: - 媒体导出与转换

    private func byteText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func reloadAudioEntries() {
        audioEntries = AudioTrackCache.shared.entries()
    }

    private func mediaItem(for record: VideoCacheRecord) -> MediaItem {
        MediaItem(id: record.id, kind: .video, folderID: "", title: record.displayTitle,
                  subtitle: record.bookName, bookURL: record.bookURL, bookName: record.bookName,
                  origin: record.origin, chapterURL: record.chapterURL,
                  chapterTitle: record.chapterTitle)
    }

    private func exportAudio(_ entry: AudioCacheEntry) {
        do {
            exportRoute = MediaExportRoute(url: try AudioTrackCache.shared.exportURL(for: entry))
        } catch {
            message = "导出失败：\(error.localizedDescription)"
        }
    }

    private func exportVideo(_ record: VideoCacheRecord) {
        do {
            exportRoute = MediaExportRoute(url: try videoCache.exportURL(for: record))
        } catch {
            message = "导出失败：\(error.localizedDescription)"
        }
    }

    private func exportGallery(_ folder: MediaFolder) {
        guard exportingGalleryID == nil else { return }
        exportingGalleryID = folder.id
        let items = mediaLibrary.items(inFolder: folder.id)
        Task {
            defer { exportingGalleryID = nil }
            do {
                var files: [(name: String, url: URL)] = []
                for item in items {
                    guard let url = mediaLibrary.localFileURL(for: item) else { continue }
                    let ext = url.pathExtension
                    let name = MediaArchive.sanitizedFilename(item.title, fallback: "image") + (ext.isEmpty ? "" : "." + ext)
                    files.append((name, url))
                }
                let url = try MediaArchive.zip(files: files, title: folder.name)
                exportRoute = MediaExportRoute(url: url)
            } catch {
                message = "导出失败：\(error.localizedDescription)"
            }
        }
    }

    private func beginExport(_ item: OfflineEditionProgress) {
        guard exportingID == nil else { return }
        exportingID = item.id
        Task {
            defer { exportingID = nil }
            do {
                let stored = try await OfflineEditions.shared.editionBook(id: item.id)
                let book = library.books.first { $0.id == item.id } ?? stored
                guard let book else { message = "找不到这本书的信息。"; return }
                let source = sources.sources.first { $0.id == book.origin }
                if book.type == 2 || source?.bookSourceType == 2 {
                    let url = try await OfflineEditions.shared.exportComicArchive(id: item.id)
                    markExported(item.id)
                    comicExport = ComicExportFile(url: url, bookID: item.id)
                } else {
                    exportBook = book
                }
            } catch {
                message = "导出失败：\(error.localizedDescription)"
            }
        }
    }

    private func markExported(_ id: String) {
        exportedIDs.insert(id)
        UserDefaults.standard.set(Array(exportedIDs), forKey: Self.exportedDefaultsKey)
    }

    private func clearExported(_ id: String) {
        exportedIDs.remove(id)
        UserDefaults.standard.set(Array(exportedIDs), forKey: Self.exportedDefaultsKey)
    }

    private func status(_ item: OfflineEditionProgress) -> String {
        switch item.state {
        case .waiting: "下载队列"
        case .paused: "已暂停"
        case .finished: item.failed == 0 ? "已完成" : "\(item.failed) 章失败"
        }
    }

    private func perform(_ work: @escaping @MainActor () async throws -> Void) {
        Task { do { try await work() } catch { message = error.localizedDescription } }
    }

    private func add(_ book: Book) async {
        guard let source = sources.sources.first(where: { $0.id == book.origin }) else { return }
        loading = true
        message = nil
        defer { loading = false }
        do {
            let database = try LegadoDatabase.shared()
            var chapters = try await database.loadChapters(bookURL: book.id)
            var target = book
            if chapters.isEmpty {
                let report = await NetworkBookService().loadChapters(book: book, source: source)
                if let problem = report.diagnostics.first(where: { $0.severity == .error }) {
                    message = problem.message
                    return
                }
                chapters = report.chapters
                guard !chapters.isEmpty else { message = "书源没有返回可下载的章节。"; return }
                target.totalChapterNum = chapters.count
                if target.latestChapterTitle?.isEmpty != false { target.latestChapterTitle = chapters.last?.title }
                guard await library.addOrUpdate(target, chapters: chapters) else {
                    message = library.errorMessage ?? "无法保存章节目录。"
                    return
                }
            } else if target.totalChapterNum == 0 {
                target.totalChapterNum = chapters.count
                if target.latestChapterTitle?.isEmpty != false { target.latestChapterTitle = chapters.last?.title }
                _ = await library.addOrUpdate(target)
            }
            try await OfflineEditions.shared.enqueue(book: target, chapters: chapters, source: source, scope: scope)
        } catch { message = error.localizedDescription }
    }
}

private struct ExportedTag: View {
    var body: some View {
        Text("已导出")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(ReadingTheme.accent)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(ReadingTheme.accent.opacity(0.14), in: Capsule())
            .accessibilityLabel("已导出")
    }
}

private struct ComicExportFile: Identifiable {
    let id = UUID()
    let url: URL
    let bookID: String
}

private struct ComicExportResultView: View {
    let file: ComicExportFile
    @Environment(\.dismiss) private var dismiss
    @State private var saving = false

    var body: some View {
        ReadingNavigationStack {
            Form {
                Section {
                    Label(file.url.lastPathComponent, systemImage: "book.closed")
                    Button { saving = true } label: { Label("存储到文件", systemImage: "folder") }
                    ReadingShareLink(item: file.url) { Label("分享文件", systemImage: "square.and.arrow.up") }
                } footer: {
                    Text("漫画已打包为 CBZ，可保存到文件或分享给其他阅读应用。")
                }
            }
            .navigationTitle("漫画已导出")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } }
            }
            .sheet(isPresented: $saving) {
                FileExportPicker(url: file.url) { saving = false }
            }
        }
    }
}

struct LibraryPassageView: View {
    struct Target {
        let book: Book
        let chapters: [BookChapter]
        var displayed: [Int: String] = [:]
        var converterMode: ChineseConverterMode = .off
        var offlineCopy: OfflineTextCopy?
    }
    var current: Target?
    var jump: ((Int, Int) -> Void)?
    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var sources: SourceLibraryModel
    @EnvironmentObject private var rules: ReplaceRuleLibraryModel
    @State private var query = ""
    @State private var index: LibraryPassageSearch?
    @State private var hits: [LibraryPassageSearch.Hit] = []
    @State private var resultLimit = 200
    @State private var hasMore = false
    @State private var progress = "正在准备正文"
    @State private var issue: String?
    @State private var opening: Target?
    @State private var showReader = false

    init(current: Target? = nil, initialQuery: String = "", jump: ((Int, Int) -> Void)? = nil) {
        self.current = current
        self.jump = jump
        _query = State(initialValue: initialQuery)
    }

    var body: some View {
        List {
            if index == nil && issue == nil { HStack { ProgressView(); Text(progress) } }
            if let issue { Text(issue).foregroundStyle(.secondary) }
            if index != nil, !query.isEmpty, hits.isEmpty { Text("没有找到匹配的正文") }
            ForEach(hits) { hit in
                Button { Task { await open(hit) } } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(hit.title).font(.headline)
                        if current == nil { Text(library.books.first { $0.id == hit.bookID }?.name ?? "").font(.caption) }
                        Text(hit.excerpt).font(.subheadline).lineLimit(3)
                    }
                }.buttonStyle(.plain)
            }
            if hasMore {
                Button("显示更多结果") { resultLimit += 200 }
            }
        }
        .onChange(of: query) { _ in resultLimit = 200 }
        .navigationTitle(current == nil ? "书架正文搜索" : "搜索全书")
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索本地书和已缓存正文")
        .task { await prepare() }
        .task(id: Request(text: query, session: index.map(ObjectIdentifier.init), limit: resultLimit)) {
            hasMore = false
            hits = []
            guard let index, !query.isEmpty else { return }
            do {
                try await Task.sleep(nanoseconds: 120_000_000)
                let result = try await index.matches(query, limit: resultLimit + 1)
                try Task.checkCancellation()
                hasMore = result.count > resultLimit
                hits = Array(result.prefix(resultLimit))
            } catch { if !Task.isCancelled { issue = error.localizedDescription } }
        }
        .readingNavigationDestination(isPresented: $showReader) {
            if let opening {
                if opening.book.origin == "local" {
                    ReaderView(textSearchBook: opening.book, chapters: opening.chapters)
                } else if let source = sources.sources.first(where: { $0.id == opening.book.origin }) {
                    ReaderView(book: opening.book, chapters: opening.chapters, initialIndex: opening.book.durChapterIndex, source: source)
                }
            }
        }
    }

    private struct Request: Equatable { let text: String; let session: ObjectIdentifier?; let limit: Int }

    private func prepare() async {
        index = nil
        issue = nil
        do {
            let search = try LibraryPassageSearch()
            let db = try LegadoDatabase.shared()
            let books = current.map { [$0.book] } ?? library.books
            var unavailable = 0
            for book in books {
                try Task.checkCancellation()
                progress = "正在读取《\(book.name)》"
                do {
                    var chapters: [BookChapter]
                    if let current { chapters = current.chapters }
                    else { chapters = try await db.loadChapters(bookURL: book.id) }
                    if chapters.isEmpty && book.origin == "local" {
                        chapters = try await Task.detached { try LocalBookService.live().loadChapters(book: book).chapters }.value
                    }
                    try await search.collect(book: book, chapters: chapters, rules: rules.rules,
                                             displayed: current?.displayed ?? [:], converterMode: current?.converterMode ?? .off,
                                             offlineCopy: current?.offlineCopy)
                } catch { try Task.checkCancellation(); unavailable += 1 }
            }
            try Task.checkCancellation()
            issue = unavailable == 0 ? nil : "\(unavailable) 本书有正文无法读取"
            index = search
        } catch { if !Task.isCancelled { issue = error.localizedDescription; progress = "无法准备正文" } }
    }

    private func open(_ hit: LibraryPassageSearch.Hit) async {
        if let jump { jump(hit.chapterOffset, hit.position); return }
        guard let index, var book = library.books.first(where: { $0.id == hit.bookID }) else { return }
        guard book.origin == "local" || sources.sources.contains(where: { $0.id == book.origin }) else {
            issue = "此书的书源已移除。"
            return
        }
        book.durChapterIndex = hit.chapterOffset
        book.durChapterPos = hit.position
        opening = Target(book: book, chapters: await index.chapters(for: book.id))
        showReader = true
    }
}
