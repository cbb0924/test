import HongguoModule
import SwiftUI
import UniformTypeIdentifiers

struct RootTabView: View {
    private struct IncomingBackupItem: Identifiable {
        let url: URL
        var id: String { url.absoluteString }
    }

    @Binding var incomingBackupURL: URL?
    @EnvironmentObject private var sourceLibrary: SourceLibraryModel
    private enum Tab: Hashable { case bookshelf, explore, statistics, my }
    @State private var selection: Tab
    @State private var showsDemoReader = false
    @State private var didOpenDemoReader = false
    @State private var sourceImportIsPresented = false
    @State private var displayedSourceNotice: SourceLibraryModel.Notice?
    @AppStorage("themeMode") private var themeMode = "0"
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var rss: RSSLibraryModel
    @EnvironmentObject private var replaceRules: ReplaceRuleLibraryModel
    @AppStorage("autoDetectImportShibboleth") private var autoDetectImportShibboleth = false
    @StateObject private var clipboard = ShibbolethClipboard()
    @StateObject private var tts = HttpTTSLibraryModel()
    @ObservedObject private var listeningManager = ListeningSessionManager.shared
    @ObservedObject private var mediaHub = BackgroundMediaHub.shared
    @ObservedObject private var readerVisibility = ReaderVisibilityState.shared
    @State private var wasInBackground = false

    private static let applyLaunchModuleOnce: Void = {
        UserDefaults.standard.set(AppModule.launchModule().rawValue, forKey: AppModule.storageKey)
    }()

    init(incomingBackupURL: Binding<URL?> = .constant(nil)) {
        _incomingBackupURL = incomingBackupURL
        _ = Self.applyLaunchModuleOnce
        let arguments = ProcessInfo.processInfo.arguments
        let requested = arguments.firstIndex(of: "-uiDemoTab")
            .flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        let initial: Tab = switch requested {
        case "explore": .explore
        case "statistics": .statistics
        case "settings": .my
        default:
            switch UserDefaults.standard.string(forKey: "defaultHomePage") {
            case "explore": .explore
            case "statistics": .statistics
            case "settings": .my
            default: .bookshelf
            }
        }
        _selection = State(initialValue: initial)
    }

    @AppStorage(AppModule.storageKey) private var activeModuleRaw = AppModule.reader.rawValue
    private var activeModule: AppModule { AppModule(rawValue: activeModuleRaw) ?? .reader }

    var body: some View {
        Group {
            switch activeModule {
            case .reader:
                readerTabView
            case .hongguo:
                HongguoModuleRootView { ModuleSwitcherView() }
            case .network:
                NetworkModuleView()
            case .extensionApp:
                ExtensionAppView()
            }
        }
        .onChange(of: activeModuleRaw) { newValue in
            let module = AppModule(rawValue: newValue) ?? .reader
            AppModuleCoordinator.didActivateStoredModule(module)
        }
        .background {
            SidebarOverlayInstallerView()
                .frame(width: 0, height: 0)
        }
    }

    private var readerTabView: some View {
        TabView(selection: $selection) {
            ReadingNavigationStack {
                Group {
                    if ProcessInfo.processInfo.arguments.contains("-uiDemoSourceSwitch") {
                        SourceSwitchView(
                            book: DemoContent.books[0],
                            sources: DemoContent.sources,
                            demoCandidates: DemoContent.sourceSwitchCandidates
                        ) { _, _ in true }
                    } else if ProcessInfo.processInfo.arguments.contains("-uiDemoBookDetail") {
                        BookDetailView(
                            demoBook: DemoContent.books[0],
                            source: DemoContent.sources[0],
                            chapters: DemoContent.readerChapters
                        )
                    } else if requestedDemoPage == "search" {
                        SearchView(initialKeyword: automationSearchKeyword)
                    } else if requestedDemoPage == "sources" {
                        SourceManagementView()
                    } else if requestedDemoPage == "rss" {
                        RSSHomeView()
                    } else if requestedDemoPage == "rss-photo" {
                        RSSPhotoView(value: "data:image/png;base64,", source: RssSource(sourceUrl: "https://appearance.invalid", sourceName: "图片外观检查"))
                    } else {
                        BookshelfView()
                    }
                }
                .readingNavigationDestination(isPresented: $showsDemoReader) {
                    ReaderView(
                        demoBook: DemoContent.books[0],
                        chapters: DemoContent.readerChapters,
                        initialIndex: 0,
                        content: DemoContent.readerText
                    )
                }
                .task {
                    guard !didOpenDemoReader else { return }
                    didOpenDemoReader = true
                    showsDemoReader = ProcessInfo.processInfo.arguments.contains("-uiDemoReader")
                }
            }
                .tabItem { Label("书架", systemImage: selection == .bookshelf ? "book.fill" : "book").environment(\.symbolVariants, .none) }
                .tag(Tab.bookshelf)

            ReadingNavigationStack { ExploreView() }
                .tabItem { Label("发现", systemImage: "safari").environment(\.symbolVariants, .none) }
                .tag(Tab.explore)

            ReadingNavigationStack { ReadingStatisticsView() }
                .tabItem { Label("统计", systemImage: selection == .statistics ? "chart.bar.fill" : "chart.bar").environment(\.symbolVariants, .none) }
                .tag(Tab.statistics)

            ReadingNavigationStack {
                if ProcessInfo.processInfo.arguments.contains("-uiDemoRules") {
                    ReplaceRuleManagementView()
                } else if ProcessInfo.processInfo.arguments.contains("-uiDemoHistory") {
                    ReadingHistoryView()
                } else if ProcessInfo.processInfo.arguments.contains("-uiDemoFiles") {
                    FileManagementView()
                } else if ProcessInfo.processInfo.arguments.contains("-uiDemoOtherSettings") {
                    OtherSettingsView()
                } else if ProcessInfo.processInfo.arguments.contains("-uiDemoAbout") {
                    AboutView()
                } else if ProcessInfo.processInfo.arguments.contains("-uiDemoLogs") {
                    DiagnosticLogView()
                } else {
                    SettingsView()
                }
            }
                .tabItem { Label("我的", systemImage: "person").environment(\.symbolVariants, .none) }
                .tag(Tab.my)
        }
        .readingTabBarBackground()
        .overlay(alignment: .bottom) {
            if listeningManager.showsFloatingDock, !readerVisibility.isReaderVisible {
                FloatingListeningDockView(manager: listeningManager)
                    .padding(.bottom, 58)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.86), value: listeningManager.showsFloatingDock)
        .animation(.spring(response: 0.3, dampingFraction: 0.86), value: readerVisibility.isReaderVisible)
        .fullScreenCover(item: $mediaHub.reopenTarget) { target in
            ReadingNavigationStack {
                switch target {
                case .audio(let session):
                    ReaderAudioView(session: session, onFinish: nil)
                case .video(let session):
                    ReaderVideoView(session: session, onFinish: nil)
                }
            }
        }
        .fullScreenCover(item: $listeningManager.reopenRequest) { session in
            ReadingNavigationStack {
                if let source = session.source, session.book.origin != "local" {
                    ReaderView(
                        book: session.book,
                        chapters: session.chapters,
                        initialIndex: session.chapterIndex,
                        source: source
                    )
                } else {
                    ReaderView(
                        book: session.book,
                        chapters: session.chapters,
                        initialIndex: session.chapterIndex
                    )
                }
            }
        }
        .environmentObject(clipboard)
        .environmentObject(tts)
        .onAppear {
            if autoDetectImportShibboleth { clipboard.startObserving() }
        }
        .onChange(of: autoDetectImportShibboleth) { enabled in
            if enabled { clipboard.startObserving() }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background { wasInBackground = true }
            guard phase == .active, wasInBackground else { return }
            wasInBackground = false
            guard autoDetectImportShibboleth, !sourceImportIsPresented, incomingBackupURL == nil,
                  sourceLibrary.pendingImport == nil, displayedSourceNotice == nil else { return }
            clipboard.read(automatically: true)
        }
        .alert("导入\(clipboard.request?.kind.title ?? "阅读口令")？", isPresented: Binding(
            get: { clipboard.request != nil }, set: { if !$0 { clipboard.request = nil } }
        ), presenting: clipboard.request) { request in
            Button(request.kind == .bookSource ? "下载并预览" : "确认导入") {
                Task {
                    await clipboard.confirm(request, bookSources: sourceLibrary, rss: rss, rules: replaceRules, tts: tts)
                }
            }
            Button("取消", role: .cancel) {}
        } message: { request in
            Text("请确认链接可信，再下载规则。\n\(request.decoded.url.absoluteString)")
        }
        .alert("阅读口令", isPresented: Binding(
            get: { clipboard.message != nil }, set: { if !$0 { clipboard.message = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: { Text(clipboard.message ?? "") }
        // A reader can request its own appearance for the entire presentation, including the status bar.
        .transformPreference(PreferredColorSchemeKey.self) { scheme in
            guard scheme == nil else { return }
            switch themeMode {
            case "2": scheme = .dark
            case "1", "3": scheme = .light
            default: break
            }
        }
        .transaction { transaction in
            if themeMode == "3" { transaction.animation = nil }
        }
        .sheet(item: $sourceLibrary.pendingImport, onDismiss: {
            sourceImportIsPresented = false
            displayedSourceNotice = sourceLibrary.notice
        }) { pending in
            SourceImportReviewView(pending: pending)
                .environmentObject(sourceLibrary)
                .onAppear { sourceImportIsPresented = true }
        }
        .sheet(item: Binding(
            get: { incomingBackupURL.map(IncomingBackupItem.init(url:)) },
            set: { if $0 == nil { incomingBackupURL = nil } }
        )) { item in
            ReadingNavigationStack {
                LocalBackupView(incomingURL: item.url) {
                    incomingBackupURL = nil
                }
            }
        }
        .onChange(of: sourceLibrary.notice?.id) { _ in
            if !sourceImportIsPresented { displayedSourceNotice = sourceLibrary.notice }
        }
        .alert(item: $displayedSourceNotice) { notice in
            Alert(
                title: Text(notice.title),
                message: Text(notice.detail),
                dismissButton: .default(Text("好")) { sourceLibrary.notice = nil }
            )
        }
        .tint(ReadingTheme.accent)
        .toggleStyle(SwitchToggleStyle(tint: ReadingTheme.toggleTint))
    }

    private var requestedDemoPage: String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-uiDemoTab"), arguments.indices.contains(index + 1) else {
            return nil
        }
        return arguments[index + 1]
    }

    private var automationSearchKeyword: String {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-uiAutomationSearch"),
              arguments.indices.contains(index + 1) else { return "" }
        return arguments[index + 1]
    }
}

enum BookshelfGridLayout {
    static let automatic = "gridAuto"
    static let horizontalPadding: CGFloat = 24
    static let spacing: CGFloat = 16

    static func columnCount(for layout: String, width: CGFloat, accessibility: Bool) -> Int {
        if accessibility { return 2 }
        if layout != automatic {
            return min(6, max(2, Int(layout.dropFirst(4)) ?? 3))
        }
        let minimumCoverWidth: CGFloat = 92
        let contentWidth = width - 2 * horizontalPadding
        let columns = (contentWidth + spacing) / (minimumCoverWidth + spacing)
        return Int(min(6, max(2, columns)))
    }
}

private struct BookshelfView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var sources: SourceLibraryModel
    private enum ShelfTool { case search, downloads, files }
    @State private var shelfTool: ShelfTool?
    @State private var showsLocalImporter = false
    @State private var pendingLocalFiles: [LocalBookImportFile] = []
    @State private var selectedGroupID: Int64?
    @State private var editingRemark: Book?
    @EnvironmentObject private var replaceRules: ReplaceRuleLibraryModel
    @ObservedObject private var groupLocks = SourceGroupLockStore.shared
    @State private var readerDestination: ShelfReaderDestination?

    private struct ShelfReaderDestination {
        let book: Book
        let source: BookSource?
    }
    @State private var showsGroupManager = false
    @State private var showsBookOrder = false
    @State private var showsShelfMenu = false
    @AppStorage("bookshelfLayout") private var bookshelfLayout = BookshelfGridLayout.automatic
    // 记住上一次选择的宫格列数；列表/宫格切换时恢复用户设置，而不是退回自动列数。
    @AppStorage("bookshelfLastGridLayout") private var lastGridLayout = BookshelfGridLayout.automatic
    @AppStorage("bookshelfSort") private var bookshelfSort = 0
    @AppStorage("showBookshelfUnreadCount") private var showUnreadCount = false

    private var shelfGroups: [BookGroup] {
        let groups = library.visibleGroups
        let all = library.groups.first { $0.id == BookGroup.idAll }
        // Respect a hidden system "全部" group; only fall back to it when nothing else is visible.
        if let all, !all.show {
            return groups.isEmpty ? [all] : groups
        }
        if let all, groups.contains(where: { $0.id == BookGroup.idAll }) { return groups }
        // An imported shelf may only contain custom groups. Keep the system
        // "All" destination reachable without writing anything to the group store.
        if groups.isEmpty {
            return [all ?? BookGroup(groupId: BookGroup.idAll, groupName: "全部")]
        }
        return [all ?? BookGroup(groupId: BookGroup.idAll, groupName: "全部")] + groups
    }

    var body: some View {
        let groups = shelfGroups
        let currentGroup = groups.first { $0.id == (selectedGroupID ?? BookGroup.idAll) } ?? groups[0]
        let allBooks = library.books(in: currentGroup, defaultSort: bookshelfSort)
        // 隐藏分组下的书籍不显示在书架上，解锁分组后恢复。
        let books = allBooks.filter { !groupLocks.isSourceLocked($0.origin) }
        let groupCount = books.count
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    ReadingPageHeader(title: "书架", subtitle: "阅读，让时间有了形状") {
                        NavigationLink { SearchView() } label: {
                            ReadingToolbarIcon(systemName: "magnifyingglass")
                        }
                        .accessibilityLabel("搜索")
                        bookshelfMenu(group: currentGroup, bookCount: groupCount)
                    }
                    if !library.books.isEmpty, groups.count > 1 {
                        bookshelfGroups(groups, selected: currentGroup.id)
                            .padding(.bottom, 24)
                    }
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if library.books.isEmpty {
                            if library.didFinishInitialLoad {
                                EmptyBookshelfHero { showsLocalImporter = true }
                                    .padding(.top, min(80, max(24, geometry.size.height * 0.075)))
                            } else {
                                bookshelfLoadingPlaceholder(
                                    width: geometry.size.width - geometry.safeAreaInsets.leading - geometry.safeAreaInsets.trailing
                                )
                            }
                        } else if books.isEmpty {
                            emptySelection(groupIsEmpty: allBooks.isEmpty)
                        } else {
                            bookshelfSummary(group: currentGroup, count: books.count)
                            if bookshelfLayout.hasPrefix("grid") {
                                let width = geometry.size.width - geometry.safeAreaInsets.leading - geometry.safeAreaInsets.trailing
                                LazyVGrid(columns: gridColumns(width: width), alignment: .leading, spacing: 24) {
                                    ForEach(books) { book in
                                        BookshelfBookLink(book: book, compact: false, grid: true,
                                                          showUnreadCount: showUnreadCount, editingRemark: $editingRemark) {
                                            open(book)
                                        }
                                    }
                                }
                            } else {
                                let lastID = books.last?.id
                                ForEach(books) { book in
                                    BookshelfBookLink(book: book, compact: bookshelfLayout == "compact", grid: false,
                                                      showUnreadCount: showUnreadCount, editingRemark: $editingRemark) { open(book) }
                                    if book.id != lastID {
                                        Rectangle().fill(ReadingTheme.separator).frame(height: 0.5)
                                            .padding(.leading, bookshelfLayout == "compact" ? 54 : 66)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, BookshelfGridLayout.horizontalPadding)
                    .padding(.bottom, 32)
                }
                .frame(maxWidth: .infinity)
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 30)
                    .onEnded { value in
                        guard groups.count > 1,
                              let index = groups.firstIndex(where: { $0.id == currentGroup.id }) else { return }
                        switchShelfGroup(by: value.translation, from: index, in: groups)
                    }
            )
        }
        .background(ReadingTheme.canvas)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let progress = library.shelfUpdate, progress.total > 0 {
                ShelfUpdateBar(progress: progress, cancel: library.cancelShelfUpdate)
            }
        }
        .navigationBarHidden(true)
        .readingNavigationDestination(isPresented: Binding(
            get: { readerDestination != nil }, set: { if !$0 { readerDestination = nil } }
        )) {
            if let destination = readerDestination {
                BookshelfBookDestination(book: destination.book, source: destination.source)
                    .id(destination.book.id)
            }
        }
        .onChange(of: library.groups) { _ in
            let visible = shelfGroups
            if let selectedGroupID, !visible.contains(where: { $0.id == selectedGroupID }) {
                self.selectedGroupID = visible.first?.id
            }
        }
        .onAppear {
            if bookshelfLayout.hasPrefix("grid") { lastGridLayout = bookshelfLayout }
        }
        .onChange(of: bookshelfLayout) { layout in
            if layout.hasPrefix("grid") { lastGridLayout = layout }
        }
        .refreshable {
            guard currentGroup.enableRefresh else { return }
            await library.checkForUpdates(sourceLibrary: sources, group: currentGroup)
        }
        .readingNavigationDestination(isPresented: Binding(
            get: { shelfTool != nil }, set: { if !$0 { shelfTool = nil } }
        )) {
            switch shelfTool {
            case .search: LibraryPassageView()
            case .downloads: OfflineBooksView()
            case .files: FileManagementView()
            case nil: EmptyView()
            }
        }
        .readingLocalBookFileImporter(isPresented: $showsLocalImporter) { files in
            pendingLocalFiles = files
        } onError: { error in
            library.reportError(error)
        }
        .sheet(isPresented: Binding(
            get: { !pendingLocalFiles.isEmpty },
            set: { if !$0 { pendingLocalFiles = [] } }
        )) {
            LocalBookImportReviewView(files: pendingLocalFiles) {
                pendingLocalFiles = []
            }
            .environmentObject(library)
        }
        .sheet(isPresented: $showsGroupManager) {
            BookGroupManagerView()
                .environmentObject(library)
        }
        .sheet(isPresented: $showsBookOrder) {
            BookOrderView(groupID: currentGroup.id).environmentObject(library)
        }
        .sheet(isPresented: $showsShelfMenu) {
            BookshelfActionSheet(
                group: currentGroup,
                bookCount: books.count,
                showUnreadCount: $showUnreadCount,
                bookshelfLayout: $bookshelfLayout
            ) { action in
                switch action {
                case .update:
                    Task { await library.checkForUpdates(sourceLibrary: sources, group: currentGroup) }
                case .textSearch: shelfTool = .search
                case .offline: shelfTool = .downloads
                case .localBook: showsLocalImporter = true
                case .groups: showsGroupManager = true
                case .files: shelfTool = .files
                case .bookOrder: showsBookOrder = true
                }
            }
            .environmentObject(library)
        }
        .sheet(item: $editingRemark) { book in BookRemarkEditor(book: book) }
        .alert("书架操作失败", isPresented: Binding(
            get: { editingRemark == nil && library.errorMessage != nil },
            set: { if !$0 { library.clearError() } }
        )) {
            Button("好") { library.clearError() }
        } message: {
            Text(library.errorMessage ?? "未知错误")
        }
        .alert("书架更新", isPresented: Binding(
            get: { library.updateMessage != nil },
            set: { if !$0 { library.clearUpdateMessage() } }
        )) {
            Button("好") { library.clearUpdateMessage() }
        } message: {
            Text(library.updateMessage ?? "")
        }
    }

    private func open(_ book: Book) {
        readerDestination = ShelfReaderDestination(book: book, source: sources.source(id: book.origin))
    }

    /// Horizontal swipe across the shelf pages to the previous/next visible group.
    private func switchShelfGroup(by translation: CGSize, from index: Int, in groups: [BookGroup]) {
        guard abs(translation.width) > abs(translation.height) * 1.5,
              abs(translation.width) > 60 else { return }
        let target = translation.width < 0 ? index + 1 : index - 1
        guard groups.indices.contains(target), groups[target].id != groups[index].id else { return }
        withAnimation(.easeInOut(duration: 0.2)) { selectedGroupID = groups[target].id }
    }

    private func emptySelection(groupIsEmpty: Bool) -> some View {
        ReadingUnavailableView {
            Label(groupIsEmpty ? "这个分组还没有书" : "没有符合条件的书", systemImage: "books.vertical")
        } description: {
            Text(groupIsEmpty ? "可在书架右上角选择其他分组，或把书籍加入这个分组。" : "")
        } actions: {
            Button("查看全部") {
                selectedGroupID = shelfGroups.first(where: { $0.id == BookGroup.idAll })?.id ?? shelfGroups.first?.id
            }
            .readingSecondaryButtonStyle()
            .accessibilityIdentifier("bookshelf.showAll")
        }
        .padding(.vertical, 32)
    }

    private func bookshelfSummary(group: BookGroup, count: Int) -> some View {
        let title = group.id == BookGroup.idAll ? "全部书籍" : group.groupName
        return HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.title3.bold())
                    .accessibilityAddTraits(.isHeader)
                Text("\(count)本")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 0) {
                Button {
                    if !bookshelfLayout.hasPrefix("grid") {
                        bookshelfLayout = lastGridLayout == "list" || lastGridLayout == "compact"
                            ? BookshelfGridLayout.automatic : lastGridLayout
                    }
                } label: {
                    Image(systemName: "square.grid.2x2.fill")
                        .foregroundStyle(bookshelfLayout.hasPrefix("grid") ? ReadingTheme.accent : .secondary)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("网格布局")
                .accessibilityAddTraits(bookshelfLayout.hasPrefix("grid") ? .isSelected : [])
                Button { bookshelfLayout = "list" } label: {
                    Image(systemName: "list.bullet")
                        .foregroundStyle(bookshelfLayout.hasPrefix("grid") ? .secondary : ReadingTheme.accent)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("列表布局")
                .accessibilityAddTraits(bookshelfLayout.hasPrefix("grid") ? [] : .isSelected)
            }
            .font(.system(size: 18, weight: .medium))
            .buttonStyle(.plain)
        }
        .padding(.bottom, 20)
    }

    @ViewBuilder
    private func bookshelfMenu(group: BookGroup, bookCount: Int) -> some View {
        if library.isCheckingUpdates {
            ProgressView().controlSize(.small).frame(width: 44, height: 44)
        } else {
            Button {
                showsShelfMenu = true
            } label: {
                ReadingToolbarIcon(systemName: "ellipsis")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("更多")
            .accessibilityIdentifier("bookshelf.more")
        }
    }

    private func bookshelfGroups(_ groups: [BookGroup], selected: Int64) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 24) {
                ForEach(groups) { group in
                    Button(group.groupName) { selectedGroupID = group.id }
                        .font(.subheadline.weight(selected == group.id ? .semibold : .regular))
                        .foregroundStyle(selected == group.id ? Color.primary : .secondary)
                        .frame(minHeight: 44)
                        .overlay(alignment: .bottom) {
                            if selected == group.id {
                                Rectangle().fill(ReadingTheme.accent).frame(height: 2)
                            }
                        }
                        .accessibilityAddTraits(selected == group.id ? .isSelected : [])
                }
            }
            .padding(.horizontal, 24)
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(ReadingTheme.separator).frame(height: 0.5)
        }
        .animation(.easeInOut(duration: 0.2), value: selected)
    }

    private func gridColumns(width: CGFloat) -> [GridItem] {
        let count = BookshelfGridLayout.columnCount(
            for: bookshelfLayout, width: width, accessibility: dynamicTypeSize.isAccessibilitySize
        )
        return Array(repeating: GridItem(.flexible(), spacing: BookshelfGridLayout.spacing, alignment: .top), count: count)
    }

    /// 首次读取书架完成前展示骨架占位，避免短暂闪现“书架还是空的 / 添加书源”默认页面。
    @ViewBuilder
    private func bookshelfLoadingPlaceholder(width: CGFloat) -> some View {
        if bookshelfLayout.hasPrefix("grid") {
            LazyVGrid(columns: gridColumns(width: width), alignment: .leading, spacing: 24) {
                ForEach(0..<6, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 10) {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(ReadingTheme.groupedCanvas)
                            .aspectRatio(0.72, contentMode: .fit)
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(ReadingTheme.groupedCanvas)
                            .frame(width: 82, height: 13)
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(ReadingTheme.groupedCanvas.opacity(0.65))
                            .frame(width: 54, height: 10)
                    }
                }
            }
            .padding(.top, 12)
            .accessibilityHidden(true)
        } else {
            VStack(spacing: 0) {
                ForEach(0..<6, id: \.self) { _ in
                    HStack(spacing: 14) {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(ReadingTheme.groupedCanvas)
                            .frame(width: 52, height: 70)
                        VStack(alignment: .leading, spacing: 9) {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(ReadingTheme.groupedCanvas)
                                .frame(width: 132, height: 14)
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(ReadingTheme.groupedCanvas.opacity(0.65))
                                .frame(width: 88, height: 11)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 10)
                }
            }
            .padding(.top, 8)
            .accessibilityHidden(true)
        }
    }

}

/// Bookshelf "more" actions presented as a real sheet. Nested `Menu` submenus
/// and `Toggle` rows rendered as disabled/empty entries in the system menu, so
/// every action is a first-class list row here.
private struct BookshelfActionSheet: View {
    enum Action {
        case update, textSearch, offline, localBook, groups, files, bookOrder
    }

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: BookLibraryModel
    let group: BookGroup
    let bookCount: Int
    @Binding var showUnreadCount: Bool
    @Binding var bookshelfLayout: String
    let onAction: (Action) -> Void

    private var liveGroup: BookGroup {
        library.groups.first(where: { $0.id == group.id }) ?? group
    }

    private var layouts: [(title: String, value: String)] {
        [("列表", "list"), ("紧凑列表", "compact"), ("自动列数", BookshelfGridLayout.automatic)]
            + (2...6).map { ("\($0) 列宫格", "grid\($0)") }
    }

    var body: some View {
        ReadingNavigationStack {
            List {
                Section("书架") {
                    actionRow("更新目录", icon: "arrow.clockwise") { run(.update) }
                    actionRow("书架正文搜索", icon: "text.magnifyingglass") { run(.textSearch) }
                    actionRow("整书离线", icon: "arrow.down.circle") { run(.offline) }
                    actionRow("本地书", icon: "plus") { run(.localBook) }
                    actionRow("书架分组", icon: "rectangle.3.group") { run(.groups) }
                    actionRow("文件管理", icon: "folder") { run(.files) }
                }

                Section("显示") {
                    Toggle(isOn: $showUnreadCount) {
                        Label("显示未读章节数", systemImage: "number.circle")
                    }
                    .tint(ReadingTheme.toggleTint)
                    .accessibilityIdentifier("bookshelf.showUnreadCount")
                }

                Section("本分组设置") {
                    Picker(selection: Binding(
                        get: { liveGroup.bookSort },
                        set: { sort in Task { await library.setGroupSort(liveGroup, sort: sort) } }
                    )) {
                        Text("跟随默认排序").tag(-1)
                        ForEach(BookshelfSort.allCases) { sort in Text(sort.title).tag(sort.rawValue) }
                    } label: {
                        Label("书籍排序", systemImage: "arrow.up.arrow.down")
                    }
                    Button {
                        guard bookCount >= 2 else { return }
                        run(.bookOrder)
                    } label: {
                        Label("调整书籍顺序", systemImage: "list.number")
                            .foregroundStyle(bookCount >= 2 ? Color.primary : Color.secondary)
                    }
                    .disabled(bookCount < 2)
                    Toggle(isOn: Binding(
                        get: { liveGroup.enableRefresh },
                        set: { enabled in Task { await library.setGroupRefreshEnabled(liveGroup, enabled: enabled) } }
                    )) {
                        Label("允许下拉更新", systemImage: "arrow.down.to.line")
                    }
                    .tint(ReadingTheme.toggleTint)
                    Toggle(isOn: Binding(
                        get: { liveGroup.onlyUpdateRead },
                        set: { enabled in Task { await library.setGroupOnlyUpdateRead(liveGroup, enabled: enabled) } }
                    )) {
                        Label("仅更新已读至最新章的书", systemImage: "checkmark.seal")
                    }
                    .tint(ReadingTheme.toggleTint)
                }

                Section("书架布局") {
                    ForEach(layouts, id: \.value) { layout in
                        Button {
                            bookshelfLayout = layout.value
                            dismiss()
                        } label: {
                            HStack {
                                Text(layout.title).foregroundStyle(.primary)
                                Spacer()
                                if bookshelfLayout == layout.value {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(ReadingTheme.accent)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(bookshelfLayout == layout.value ? .isSelected : [])
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("书架操作")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .readerSheetAllowsInlineScrolling()
    }

    private func actionRow(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
    }

    private func run(_ action: Action) {
        dismiss()
        // Let the sheet finish dismissing before the shelf pushes a destination
        // or opens another sheet.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            onAction(action)
        }
    }
}

private struct ShelfUpdateBar: View {
    let progress: ShelfUpdateProgress
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 7) {
                Text(progress.isCancelling
                     ? "正在取消更新…"
                     : "检查目录 \(progress.checked)/\(progress.total) 本 · 新增 \(progress.added) 章")
                    .font(.footnote.weight(.medium))
                    .monospacedDigit()
                ProgressView(value: Double(progress.checked), total: Double(progress.total))
                    .tint(ReadingTheme.accent)
                    .accessibilityHidden(true)
            }
            .accessibilityIdentifier("bookshelf.updateProgress")
            Button("取消", action: cancel)
                .frame(minWidth: 44, minHeight: 44)
                .disabled(progress.isCancelling)
                .accessibilityLabel("取消书架更新")
                .accessibilityIdentifier("bookshelf.cancelUpdate")
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 6)
        .background(ReadingTheme.canvas)
        .overlay(alignment: .top) { Divider() }
    }
}

private struct BookOrderView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: BookLibraryModel
    let groupID: Int64

    private var group: BookGroup {
        var value = library.groups.first { $0.id == groupID } ?? .init(groupId: groupID, groupName: "书籍")
        value.bookSort = BookshelfSort.custom.rawValue
        return value
    }

    var body: some View {
        ReadingNavigationStack {
            List {
                Section {
                    ForEach(library.books(in: group)) { book in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(book.name)
                            Text(book.author).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .onMove { offsets, destination in
                        Task { await library.moveBooks(in: group, from: offsets, to: destination) }
                    }
                } footer: {
                    Text("拖动调整自定义顺序。书籍的自定义顺序在各分组间共用。")
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("调整书籍顺序")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .task { await library.setGroupSort(group, sort: BookshelfSort.custom.rawValue) }
            .alert("保存失败", isPresented: Binding(
                get: { library.errorMessage != nil },
                set: { if !$0 { library.clearError() } }
            )) {
                Button("好") { library.clearError() }
            } message: { Text(library.errorMessage ?? "") }
        }
    }
}

private struct BookshelfBookLink: View {
    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var sources: SourceLibraryModel
    let book: Book
    let compact: Bool
    let grid: Bool
    let showUnreadCount: Bool
    @Binding var editingRemark: Book?
    let open: () -> Void
    @State private var showsBookInfo = false
    @State private var showsOfflineCopy = false
    @State private var showsGroupSelector = false
    @State private var showsCoverPicker = false

    private var source: BookSource? { sources.source(id: book.origin) }

    var body: some View {
        Button(action: open) {
            let unread = showUnreadCount ? book.unreadChapterCount : nil
            if grid { BookshelfGridItem(book: book, source: source, unread: unread) }
            else { BookshelfRow(book: book, source: source, compact: compact, unread: unread) }
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("书籍信息", systemImage: "info.circle") { showsBookInfo = true }
            if book.origin != "local", book.type == 0 {
                Button("阅读离线副本", systemImage: "externaldrive") { showsOfflineCopy = true }
                    .accessibilityIdentifier("bookshelf.offlineCopy")
            }
            Button("书籍备注", systemImage: "note.text") { editingRemark = book }
                .accessibilityIdentifier("bookshelf.editRemark")
            Button("更换封面", systemImage: "photo") { showsCoverPicker = true }
            Button("移至分组", systemImage: "rectangle.3.group") { showsGroupSelector = true }
            Button("移出书架", systemImage: "trash", role: .destructive) {
                Task { await library.remove(bookURL: book.bookUrl) }
            }
        }
        .readingNavigationDestination(isPresented: $showsOfflineCopy) {
            BookshelfReadView(book: book, source: source, coordinator: library.updateCoordinator, offlineOnly: true)
        }
        .readingNavigationDestination(isPresented: $showsBookInfo) {
            if let source { BookDetailView(book: book, source: source) }
            else { LocalBookDetailView(book: book) }
        }
        .sheet(isPresented: $showsCoverPicker) {
            BookCoverPicker(book: book)
        }
        .sheet(isPresented: $showsGroupSelector) {
            BookGroupSelectView(book: book).environmentObject(library)
        }
    }
}

private struct BookshelfGridItem: View {
    let book: Book
    var source: BookSource? = nil
    let unread: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            GeometryReader { geometry in
                BookCoverArtwork(
                    title: book.name,
                    author: book.author,
                    remoteURL: book.displayCoverURL, source: source, bookURL: book.bookUrl,
                    width: geometry.size.width,
                    height: geometry.size.height
                )
            }
            .aspectRatio(0.70, contentMode: .fit)
            .frame(maxWidth: 180)
            .frame(maxWidth: .infinity)
            .overlay(alignment: .topTrailing) {
                if book.lastCheckCount > 0 {
                    Circle()
                        .fill(ReadingTheme.coral)
                        .frame(width: 7, height: 7)
                        .overlay { Circle().stroke(ReadingTheme.canvas, lineWidth: 2) }
                        .offset(x: 3, y: -3)
                        .accessibilityLabel("更新 \(book.lastCheckCount) 章")
                }
            }
            Text(book.name)
                .font(.caption.weight(.semibold))
                .lineLimit(2)
                .padding(.top, 10)
            Text(book.author.isEmpty ? "未知作者" : book.author)
                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                .padding(.top, 3)
            ReadingProgressLine(value: BookReadingPresentation.progress(book))
                .padding(.top, 12)
            Text(BookReadingPresentation.progressLabel(book))
                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                .padding(.top, 7)
            if let unread {
                Text("未读 \(unread) 章")
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    .padding(.top, 3)
            }
        }
    }
}

private struct BookshelfBookDestination: View {
    @EnvironmentObject private var library: BookLibraryModel
    let book: Book
    let source: BookSource?

    var body: some View {
        if ProcessInfo.processInfo.arguments.contains("-uiDemo"), book.origin != "local" {
            ReaderView(demoBook: book, chapters: DemoContent.readerChapters, initialIndex: 0, content: DemoContent.readerText)
        } else {
            BookshelfReadView(book: book, source: source, coordinator: library.updateCoordinator)
        }
    }
}

private struct ContinueReadingCard: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let book: Book
    var source: BookSource? = nil

    var body: some View {
        HStack(alignment: .center, spacing: 18) {
            VStack(alignment: .leading, spacing: 0) {
                Text(book.name)
                    .font(.title3.bold())
                    .foregroundStyle(ReadingTheme.ink)
                    .lineLimit(2)
                Text(book.author.isEmpty ? "未知作者" : book.author)
                    .font(.subheadline).foregroundStyle(.secondary)
                    .padding(.top, 7)
                Text(BookReadingPresentation.position(book))
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(.top, 20)
                if book.totalChapterNum > 0 {
                    HStack(spacing: 10) {
                        ReadingProgressLine(value: BookReadingPresentation.progress(book))
                        Text("\(Int((BookReadingPresentation.progress(book) * 100).rounded()))%")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 12)
                }
                HStack(spacing: 12) {
                    Text("继续阅读")
                    Image(systemName: "arrow.right")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(ReadingTheme.onAccent)
                .padding(.horizontal, 18)
                .frame(minHeight: 40)
                .background(ReadingTheme.accentFill, in: Capsule())
                .padding(.top, 20)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !dynamicTypeSize.isAccessibilitySize {
                BookCoverArtwork(title: book.name, author: book.author, remoteURL: book.displayCoverURL, source: source, bookURL: book.bookUrl, width: 94, height: 140)
            }
        }
        .padding(20)
        .background(ReadingTheme.groupedCanvas, in: RoundedRectangle(cornerRadius: 20))
    }
}

private struct BookGroupManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: BookLibraryModel
    @State private var newName = ""
    @State private var showsCreate = false
    @State private var editingGroup: BookGroup?
    @State private var editingName = ""

    /// Every movable group: the system "全部" group first plus all custom groups in user order.
    private var managedGroups: [BookGroup] {
        library.groups
            .filter { $0.groupId == BookGroup.idAll || $0.groupId > 0 }
            .sorted { $0.order == $1.order ? $0.groupId < $1.groupId : $0.order < $1.order }
    }

    private var customGroups: [BookGroup] {
        managedGroups.filter { $0.groupId > 0 }
    }

    var body: some View {
        ReadingNavigationStack {
            List {
                Section {
                    ForEach(managedGroups) { group in
                        groupRow(group)
                    }
                    .onMove { offsets, destination in
                        Task { await library.moveGroups(from: offsets, to: destination) }
                    }
                } header: {
                    Text("分组列表")
                } footer: {
                    Text("可拖动调整顺序、关闭开关隐藏分组；“全部”为系统分组，不能删除。")
                }
            }
            .overlay {
                if customGroups.isEmpty {
                    VStack {
                        Spacer()
                        Text("点右上角加号新建自定义分组。").font(.footnote).foregroundStyle(.secondary)
                        Spacer().frame(height: 120)
                    }
                    .allowsHitTesting(false)
                }
            }
            .navigationTitle("书架分组")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    EditButton()
                    Button("新建", systemImage: "plus") { newName = ""; showsCreate = true }
                }
            }
            .readingTextInputAlert(
                "新建分组",
                isPresented: $showsCreate,
                placeholder: "分组名称",
                text: $newName
            ) { name in
                Task { await library.createGroup(name: name) }
            }
            .readingTextInputAlert(
                "编辑分组",
                isPresented: Binding(
                    get: { editingGroup != nil },
                    set: { if !$0 { editingGroup = nil } }
                ),
                placeholder: "分组名称",
                text: $editingName,
                onCancel: { editingGroup = nil },
                onConfirm: { name in
                    guard let group = editingGroup else { return }
                    Task { await library.renameGroup(group, name: name) }
                    editingGroup = nil
                }
            )
        }
    }

    @ViewBuilder
    private func groupRow(_ group: BookGroup) -> some View {
        let isSystem = group.groupId == BookGroup.idAll
        HStack(spacing: 10) {
            Toggle(isOn: Binding(
                get: { group.show },
                set: { visible in Task { await library.setGroupVisible(group, visible: visible) } }
            )) {
                HStack(spacing: 6) {
                    Text(group.groupName)
                    GroupTag(title: isSystem ? "系统" : "自定义", isSystem: isSystem)
                }
            }
            if !isSystem {
                Button {
                    editingGroup = group
                    editingName = group.groupName
                } label: {
                    Image(systemName: "pencil")
                }
                .buttonStyle(.borderless)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !isSystem {
                Button("删除", role: .destructive) {
                    Task { await library.deleteGroup(group) }
                }
            }
        }
    }
}

/// Small capsule tag that tells the system "全部" group apart from user-created groups.
private struct GroupTag: View {
    let title: String
    let isSystem: Bool

    var body: some View {
        Text(title)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(isSystem ? ReadingTheme.accent : .secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                (isSystem ? ReadingTheme.accent.opacity(0.14) : Color.secondary.opacity(0.12)),
                in: Capsule()
            )
            .accessibilityLabel(isSystem ? "系统分组" : "自定义分组")
    }
}

private struct BookGroupSelectView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: BookLibraryModel
    let book: Book
    @State private var selected: Set<Int64>

    init(book: Book) {
        self.book = book
        _selected = State(initialValue: [])
    }

    private var customGroups: [BookGroup] {
        library.groups.filter { $0.groupId > 0 }.sorted { $0.order < $1.order }
    }

    var body: some View {
        ReadingNavigationStack {
            List(customGroups) { group in
                Button {
                    if !selected.insert(group.id).inserted { selected.remove(group.id) }
                } label: {
                    HStack {
                        Text(group.groupName).foregroundStyle(.primary)
                        Spacer()
                        if selected.contains(group.id) { Image(systemName: "checkmark").foregroundStyle(ReadingTheme.accent) }
                    }
                }
            }
            .overlay {
                if customGroups.isEmpty {
                    ReadingUnavailableView("没有自定义分组", systemImage: "rectangle.3.group")
                }
            }
            .navigationTitle("移至分组")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确定") {
                        Task { await library.setBook(book, groupIDs: selected); dismiss() }
                    }
                }
            }
            .onAppear {
                selected = Set(customGroups.filter { (book.group & $0.groupId) != 0 }.map(\.groupId))
            }
        }
        .interactiveDismissDisabled()
    }
}

struct LocalBookImportReviewView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: BookLibraryModel
    let files: [LocalBookImportFile]
    let onFinish: () -> Void
    @State private var selectedPaths: Set<String>
    @State private var mergeComicArchives = false
    @State private var mergedSeriesName: String
    @State private var isImporting = false

    private var urls: [URL] { files.map(\.url) }
    private var selectedFiles: [LocalBookImportFile] {
        files.filter { selectedPaths.contains($0.url.path) }
    }
    private var canMergeComics: Bool {
        selectedFiles.count >= 2 && selectedFiles.allSatisfy { LocalBookService.isComicArchive($0.url) }
    }

    init(files: [LocalBookImportFile], onFinish: @escaping () -> Void) {
        self.files = files
        self.onFinish = onFinish
        _selectedPaths = State(initialValue: Set(files.map { $0.url.path }))
        let firstStem = files
            .map { $0.url.deletingPathExtension().lastPathComponent }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .first ?? "本地漫画"
        _mergedSeriesName = State(initialValue: Self.suggestedSeriesName(from: files.map(\.url), fallback: firstStem))
    }

    var body: some View {
        ReadingNavigationStack {
            List {
                if canMergeComics {
                    Section {
                        Picker("漫画导入方式", selection: $mergeComicArchives) {
                            Text("各自成书（\(selectedFiles.count) 本）").tag(false)
                            Text("合并为一部漫画").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .disabled(isImporting)
                        if mergeComicArchives {
                            TextField("漫画书名", text: $mergedSeriesName)
                                .accessibilityLabel("合并漫画书名")
                        }
                    } header: {
                        Text("批量漫画选项")
                    } footer: {
                        Text(mergeComicArchives
                             ? "按文件名自然排序将所选 CBZ / ZIP 合并为一部漫画的连续章节。"
                             : "每个 CBZ / ZIP 压缩包单独作为一本书加入书架，包内子目录会自动分章。")
                    }
                }

                Section("待导入文件（\(selectedPaths.count)/\(urls.count)）") {
                    ForEach(urls, id: \.path) { url in
                        Button {
                            if !selectedPaths.insert(url.path).inserted { selectedPaths.remove(url.path) }
                        } label: {
                            HStack {
                                Image(systemName: selectedPaths.contains(url.path) ? "checkmark.square.fill" : "square")
                                    .foregroundStyle(selectedPaths.contains(url.path) ? ReadingTheme.accent : .secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(url.deletingPathExtension().lastPathComponent).foregroundStyle(.primary)
                                    Text(url.lastPathComponent).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if LocalBookService.isComicArchive(url) {
                                    Text("漫画")
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(ReadingTheme.coral.opacity(0.14), in: Capsule())
                                        .foregroundStyle(ReadingTheme.coral)
                                } else if LocalBookService.isAudioFile(url) {
                                    Text("音乐")
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(ReadingTheme.accentSoft, in: Capsule())
                                        .foregroundStyle(ReadingTheme.accent)
                                } else if LocalBookService.isVideoFile(url) {
                                    Text("视频")
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(ReadingTheme.accentSoft, in: Capsule())
                                        .foregroundStyle(ReadingTheme.accent)
                                }
                            }
                        }
                    }
                }
            }
            .readingScrollDismissesKeyboard()
            .overlay {
                if isImporting {
                    ProgressView(mergeComicArchives && canMergeComics ? "正在合并并导入漫画…" : "正在导入…")
                        .padding()
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .navigationTitle("导入本地文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { finish() }.disabled(isImporting)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(selectedPaths.count == urls.count ? "取消全选" : "全选") {
                        if selectedPaths.count == urls.count { selectedPaths.removeAll() }
                        else { selectedPaths = Set(urls.map(\.path)) }
                    }
                    .disabled(isImporting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") {
                        isImporting = true
                        let selected = selectedFiles
                        let shouldMerge = mergeComicArchives && canMergeComics
                        let seriesTitle = mergedSeriesName
                        Task {
                            if shouldMerge {
                                await library.importMergedComicArchives(selected, seriesName: seriesTitle)
                            } else {
                                await library.importPickedLocalFiles(selected)
                            }
                            finish()
                        }
                    }
                    .disabled(selectedPaths.isEmpty || isImporting)
                }
            }
        }
        .interactiveDismissDisabled(isImporting)
    }

    private func finish() {
        onFinish()
        dismiss()
    }

    private static func suggestedSeriesName(from urls: [URL], fallback: String) -> String {
        let stems = urls.map { $0.deletingPathExtension().lastPathComponent }
        guard stems.count >= 2, var prefix = stems.first else { return fallback }
        for stem in stems.dropFirst() {
            prefix = String(prefix.commonPrefix(with: stem))
        }
        let trimmed = prefix.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-_·.第卷话章([{【")))
        return trimmed.count >= 2 ? trimmed : fallback
    }
}

private struct EmptyBookshelfHero: View {
    @Environment(\.colorScheme) private var colorScheme
    let onImport: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Image("BookshelfEmptyArtwork")
                .resizable()
                .scaledToFit()
                .frame(width: 168, height: 112)
                .opacity(colorScheme == .dark ? 0.78 : 1)
                .accessibilityHidden(true)
            Text("书架还是空的")
                .font(.title3.weight(.semibold))
                .foregroundStyle(ReadingTheme.ink)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 22)
            Text("导入本地书、音乐或视频，或添加书源后搜索书籍")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 12)
            Button(action: onImport) {
                HStack(spacing: 12) {
                    Image(systemName: "plus")
                        .font(.system(size: 19, weight: .medium))
                        .accessibilityHidden(true)
                    Text("导入本地文件")
                        .font(.headline)
                }
                .foregroundStyle(ReadingTheme.onAccent)
                .padding(.horizontal, 28)
                .padding(.vertical, 14)
                .frame(minWidth: 170, minHeight: 44)
                .background(ReadingTheme.accentFill, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("bookshelf.importLocal")
            .padding(.top, 28)
            NavigationLink { SourceManagementView() } label: {
                Text("添加书源")
                    .font(.body)
                    .foregroundStyle(ReadingTheme.ink)
                    .padding(.horizontal, 24)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("bookshelf.addSource")
            .padding(.top, 12)
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 32)
    }
}

struct BookshelfReadView: View {
    let book: Book
    let source: BookSource?
    let warmedReader: ReaderViewModel?
    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var sourceLibrary: SourceLibraryModel
    @EnvironmentObject private var replaceRules: ReplaceRuleLibraryModel
    @StateObject private var model: BookshelfReadViewModel
    @State private var reader: ReaderViewModel?
    private let offlineOnly: Bool
    @State private var offersOfflineCopy = false
    @State private var recoveryStatus: String?
    @State private var showsManualSwitch = false
    @AppStorage("readerAutoRecoverSource") private var autoRecoverSource = true

    init(book: Book, source: BookSource?, coordinator: BookUpdateCoordinator, warmedReader: ReaderViewModel? = nil,
         offlineOnly: Bool = false) {
        self.offlineOnly = offlineOnly
        self.book = book
        self.source = source
        self.warmedReader = warmedReader
        _model = StateObject(wrappedValue: BookshelfReadViewModel(updateCoordinator: coordinator))
    }

    var body: some View {
        ZStack {
            if let reader {
                ReaderView(prepared: reader)
            } else if let recoveryStatus {
                VStack(spacing: 12) {
                    ProgressView()
                    Text(recoveryStatus)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
                .readingTabBarHidden()
            } else if offersOfflineCopy || model.errorMessage != nil {
                VStack(spacing: 16) {
                    ReadingUnavailableView("无法打开书籍", systemImage: "book.closed",
                                           description: Text(model.errorMessage ?? "书源已移除。可以继续阅读本机保存的章节。"))
                    if offersOfflineCopy {
                        Button("阅读离线副本", systemImage: "externaldrive") {
                            reader = model.offlineReader(book: book, source: source)
                        }
                        .accessibilityIdentifier("bookshelf.recoverOffline")
                    }
                    if book.origin != "local", !sourceLibrary.sources.isEmpty {
                        Button {
                            showsManualSwitch = true
                        } label: {
                            Label("手动换源", systemImage: "arrow.triangle.2.circlepath")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 20)
                                .padding(.vertical, 10)
                                .foregroundStyle(ReadingTheme.onAccent)
                                .background(ReadingTheme.accentFill, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .readingTabBarHidden()
            } else {
                ProgressView("正在打开…")
                    .readingTabBarHidden()
            }
        }
        .sheet(isPresented: $showsManualSwitch) {
            ReadingNavigationStack {
                SourceSwitchView(book: book, sources: sourceLibrary.sources) { report, replacement in
                    guard await library.commitSourceSwitch(oldBookURL: book.bookUrl, report: report) else {
                        return false
                    }
                    let opening = await ReaderViewModel.cachedOpening(
                        book: report.book,
                        chapters: report.chapters,
                        source: replacement,
                        rules: replaceRules.rules
                    )
                    opening.autoSwitchNotice = "已切换至「\(replacement.bookSourceName)」"
                    reader = opening
                    return true
                }
            }
        }
        .task {
            guard reader == nil else { return }
            let isOnlineRecoverable = book.origin != "local" && [0, 2].contains(book.type)
            let sourceUnavailable = isOnlineRecoverable && (source == nil || source?.enabled == false)

            await model.load(book: book, source: source, offlineOnly: offlineOnly) { report in
                await library.commitPreparedUpdate(requestedBook: book, report: report)
            }
            guard !Task.isCancelled else { return }
            if offlineOnly {
                reader = model.offlineReader(book: book, source: source)
                return
            }

            if autoRecoverSource, isOnlineRecoverable, (sourceUnavailable || model.errorMessage != nil || model.chapters.isEmpty) {
                if let recovered = await attemptAutomaticSourceRecovery() {
                    guard !Task.isCancelled else { return }
                    let opening = await ReaderViewModel.cachedOpening(
                        book: recovered.report.book,
                        chapters: recovered.report.chapters,
                        source: recovered.source,
                        rules: replaceRules.rules
                    )
                    let alignment = recovered.report.exactChapterMatch ? " · 已对齐进度" : ""
                    opening.autoSwitchNotice = "原书源不可用，已自动切至「\(recovered.source.bookSourceName)」\(alignment)"
                    if !Task.isCancelled { reader = opening }
                    return
                }
                guard !Task.isCancelled else { return }
            }

            if sourceUnavailable || model.errorMessage != nil,
               model.canOpenOffline(book: book, source: source) {
                offersOfflineCopy = true
                return
            }
            guard let resolved = model.resolvedBook, !model.chapters.isEmpty else { return }
            let opening = await ReaderViewModel.cachedOpening(book: resolved, chapters: model.chapters, source: source,
                                                              rules: replaceRules.rules, reusing: warmedReader)
            if !Task.isCancelled { reader = opening }
        }
    }

    private func attemptAutomaticSourceRecovery() async -> AvailableBookSource? {
        guard !sourceLibrary.sources.isEmpty else { return nil }
        recoveryStatus = "当前书源不可用，正在自动匹配可用书源…"
        defer { recoveryStatus = nil }
        let service = BookSourceSwitchService()
        let shelfURLs = Set(library.books.map(\.bookUrl))
        let found = await service.recoverUnavailableSource(
            for: book,
            sources: sourceLibrary.sources,
            shelfURLs: shelfURLs
        ) { checked, total in
            await MainActor.run {
                if total > 0 {
                    recoveryStatus = "当前书源不可用，正在探测可用书源（\(checked)/\(total)）…"
                }
            }
        }
        guard !Task.isCancelled, let found else { return nil }
        guard await library.commitSourceSwitch(oldBookURL: book.bookUrl, report: found.report) else {
            return nil
        }
        return found
    }
}

private struct BookshelfRow: View {
    let book: Book
    var source: BookSource? = nil
    var compact = false
    var unread: Int? = nil
    @ScaledMetric(relativeTo: .body) private var coverWidth = 52

    private var readingPosition: String {
        if let title = book.durChapterTitle, !title.isEmpty { return title }
        if book.hasStartedReading {
            return book.totalChapterNum > 0
                ? "第 \(book.durChapterIndex + 1) 章 / 共 \(book.totalChapterNum) 章"
                : "已读至第 \(book.durChapterIndex + 1) 章"
        }
        return "尚未阅读"
    }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            BookCoverArtwork(
                title: book.name,
                author: book.author,
                remoteURL: book.displayCoverURL, source: source, bookURL: book.bookUrl,
                width: compact ? 40 : coverWidth,
                height: compact ? 56 : coverWidth * 1.42
            )
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(book.name)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                    if book.lastCheckCount > 0 {
                        Text("+\(book.lastCheckCount)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(ReadingTheme.accent)
                            .fixedSize()
                            .accessibilityLabel("更新 \(book.lastCheckCount) 章")
                    }
                }
                HStack {
                    Text(book.author.isEmpty ? "未知作者" : book.author).lineLimit(1)
                    if let unread {
                        Spacer(minLength: 0)
                        Text("未读 \(unread) 章").monospacedDigit().layoutPriority(1)
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
                if !compact {
                    Text(readingPosition)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let remark = book.displayRemark {
                        Label(remark, systemImage: "note.text")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, compact ? 10 : 12)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(book.latestChapterTitle.map { "最新章节：\($0)" } ?? "")
    }
}

struct SearchView: View {
    @EnvironmentObject private var library: SourceLibraryModel
    @ObservedObject private var groupLocks = SourceGroupLockStore.shared
    let fixedSource: BookSource?
    private let initialKeyword: String
    @State private var keyword: String
    @StateObject private var model = SearchViewModel()
    @State private var showsScope = false
    @State private var showsSourceManagement = false
    @State private var selectedGroups = Set<String>()
    @State private var selectedSourceID: String?
    @State private var didStartInitialSearch = false
    @State private var searchIsPresented = false
    @State private var visibleResultIDs = Set<String>()
    @State private var scrollBar = DraggableScrollBarModel()
    @AppStorage("precisionSearch") private var precisionSearch = false
    @AppStorage("searchResultSortOrder") private var searchSortOrderRaw = SearchResultSortOrder.relevance.rawValue

    private var searchSortOrder: SearchResultSortOrder {
        SearchResultSortOrder(rawValue: searchSortOrderRaw) ?? .relevance
    }

    init(fixedSource: BookSource? = nil, initialKeyword: String = "") {
        self.fixedSource = fixedSource
        self.initialKeyword = initialKeyword
        _keyword = State(initialValue: initialKeyword)
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            LazyVStack(spacing: 12) {
                switch model.state {
                case .idle:
                    idleContent
                case .searching where model.books.isEmpty:
                    initialLoadingView
                case .unavailable:
                    unavailableView
                case .empty:
                    emptyResultsView
                case .searching, .finished:
                    resultsContent
                }
                if model.state != .searching, !model.diagnostics.isEmpty { diagnosticsCard }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 28)
            .readingScrollBarResolver(scrollBar)
        }
        .readingDraggableScrollBar(scrollBar)
        .background(ReadingTheme.canvas)
        .navigationTitle("搜索")
        .readingSearchable(text: $keyword, isPresented: $searchIsPresented, prompt: "书名或作者")
        .readingScrollDismissesKeyboard()
        .onSubmit(of: [.text, .search]) { startSearch() }
        .onDisappear {
            if model.state == .searching || model.isLoadingMore { model.cancel() }
        }
        .onChange(of: keyword) { value in
            if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                model.cancel(reset: true)
            }
        }
        .onChange(of: model.state) { state in
            if state == .finished { loadMoreForVisibleLastResult() }
        }
        .onChange(of: model.isLoadingMore) { loading in
            if !loading { loadMoreForVisibleLastResult() }
        }
        .onChange(of: searchSortOrderRaw) { _ in
            model.updateSortOrder(searchSortOrder)
        }
        .onChange(of: precisionSearch) { value in
            model.updatePrecision(value)
        }
        .onChange(of: library.sources.count) { _ in
            guard !didStartInitialSearch,
                  !initialKeyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !library.sources.isEmpty else { return }
            didStartInitialSearch = true
            startSearch()
        }
        .task {
            await model.loadSearchKeywords()
            if initialKeyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                searchIsPresented = true
            } else if !library.sources.isEmpty, !didStartInitialSearch {
                didStartInitialSearch = true
                startSearch()
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Toggle("精准搜索", isOn: $precisionSearch)
                    Picker("排序方式", selection: $searchSortOrderRaw) {
                        Text("综合排序（来源数优先）").tag(SearchResultSortOrder.relevance.rawValue)
                        Text("仅按来源数降序").tag(SearchResultSortOrder.originCount.rawValue)
                    }
                    Button("分组或书源", systemImage: "scope") { showsScope = true }
                    Button("书源管理", systemImage: "network") { showsSourceManagement = true }
                    if model.state == .searching {
                        Button("停止搜索", systemImage: "stop.fill", role: .destructive) {
                            model.cancel()
                        }
                    } else if model.isPaused {
                        Button("继续搜索", systemImage: "play.fill") { model.resume() }
                    }
                } label: {
                    Label("搜索选项", systemImage: "slider.horizontal.3")
                }
                .accessibilityLabel("搜索选项")
                .accessibilityIdentifier("search.options")
            }
        }
        .readingNavigationDestination(isPresented: $showsSourceManagement) {
            SourceManagementView()
        }
        .sheet(isPresented: $showsScope) {
            SearchScopeSheet(
                sources: availableSources,
                groups: library.groups.filter { !groupLocks.isGroupLocked($0) },
                selectedGroups: $selectedGroups,
                selectedSourceID: $selectedSourceID
            )
        }
    }

    @ViewBuilder
    private var idleContent: some View {
        discoveryPrompt
        if !model.searchKeywords.isEmpty {
            searchHistoryView
        }
    }

    private var discoveryPrompt: some View {
        Button { searchIsPresented = true } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.body)
                    .foregroundStyle(ReadingTheme.accent)
                VStack(alignment: .leading, spacing: 6) {
                    Text("搜索书名或作者")
                        .font(.headline.weight(.medium))
                        .foregroundStyle(.primary)
                    Text("\(searchableSourceCount) 个书源 · \(scopeDisplay)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 20)
            .readingFullHitArea()
        }
        .buttonStyle(.plain)
    }

    private var initialLoadingView: some View {
        VStack(spacing: 12) {
            ReadingCard {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 12) {
                        ProgressView().controlSize(.regular)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("正在搜索“\(model.submittedKeyword)”").font(.headline)
                            Text(searchProgressText).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("停止", role: .destructive) { model.cancel() }
                            .font(.subheadline.weight(.medium))
                    }
                    ProgressView(value: searchProgress)
                        .tint(ReadingTheme.accent)
                    Text("结果会在书源返回后立即显示，无需等待全部完成。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            ForEach(0..<2, id: \.self) { _ in SearchLoadingRow() }
        }
    }

    private var resultsContent: some View {
        Group {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("“\(model.submittedKeyword)”").font(.headline).lineLimit(1)
                        Text(model.isShowingCachedResults
                             ? (model.state == .searching ? "已显示缓存结果，正在更新书源" : "已显示缓存结果")
                             : "找到 \(visibleBooks.count) 本，已自动合并重复来源")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.isPaused {
                        Button("继续", systemImage: "play.fill") { model.resume() }
                            .readingSecondaryButtonStyle()
                            .controlSize(.small)
                    } else if model.state == .searching {
                        StatusPill(text: "\(model.completedSourceCount)/\(model.totalSourceCount)", systemImage: "magnifyingglass")
                    } else {
                        StatusPill(text: scopeDisplay, systemImage: "scope")
                    }
                }
                if model.state == .searching {
                    ProgressView(value: searchProgress).tint(ReadingTheme.accent)
                }
            }
            .padding(.vertical, 4)

            ForEach(visibleBooks, id: \.searchResultID) { book in
                if let source = library.source(id: book.origin) {
                    NavigationLink {
                        BookDetailView(searchBook: book, source: source)
                    } label: {
                        SearchBookRow(book: book, source: source)
                    }
                    .buttonStyle(.plain)
                    .onAppear { resultAppeared(book) }
                    .onDisappear { visibleResultIDs.remove(book.searchResultID) }
                } else {
                    SearchBookRow(book: book)
                        .onAppear { resultAppeared(book) }
                        .onDisappear { visibleResultIDs.remove(book.searchResultID) }
                }
            }
            if model.isLoadingMore {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("正在查找更多结果…").font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            } else if !model.hasMore, model.state == .finished {
                Text("已经到底了")
                    .font(.caption).foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity).padding(.vertical, 8)
            }
        }
    }

    private var emptyResultsView: some View {
        SearchStateCard(
            title: model.isPaused ? "搜索已停止" : "没有找到“\(model.submittedKeyword)”",
            detail: emptyResultsDetail,
            systemImage: model.isPaused ? "pause.circle" : "book.closed"
        ) {
            if model.isPaused {
                Button("继续搜索", systemImage: "play.fill") { model.resume() }
                    .readingProminentButtonStyle()
            }
            Button("修改关键词", systemImage: "text.cursor") { searchIsPresented = true }
                .readingSecondaryButtonStyle()
        }
    }

    private var unavailableView: some View {
        SearchStateCard(
            title: "当前范围没有可搜索书源",
            detail: "请启用带搜索规则的书源，或调整当前搜索范围。",
            systemImage: "wifi.slash"
        ) {
            Button("调整范围", systemImage: "scope") { showsScope = true }
                .readingProminentButtonStyle()
            NavigationLink {
                SourceManagementView()
            } label: {
                Label("管理书源", systemImage: "network")
            }
            .readingSecondaryButtonStyle()
        }
    }

    private var searchProgress: Double {
        guard model.totalSourceCount > 0 else { return 0 }
        return Double(model.completedSourceCount) / Double(model.totalSourceCount)
    }

    private var emptyResultsDetail: String {
        if model.isPaused { return "你可以继续搜索剩余书源，或修改关键词重新搜索。" }
        if precisionSearch { return "试试更短的书名、作者名，或关闭精准搜索。" }
        return "试试更短的书名、作者名，或调整搜索范围。"
    }

    private var searchProgressText: String {
        model.completedSourceCount == 0
            ? "正在连接 \(model.totalSourceCount) 个书源"
            : "已完成 \(model.completedSourceCount) / \(model.totalSourceCount) 个书源"
    }

    private var searchableSourceCount: Int {
        scopedSources.filter { $0.enabled && $0.searchUrl?.isEmpty == false }.count
    }

    private func resultAppeared(_ book: SearchBook) {
        visibleResultIDs.insert(book.searchResultID)
        loadMoreForVisibleLastResult()
    }

    private func loadMoreForVisibleLastResult() {
        // A streamed result can appear before its search finishes. Recheck
        // after each batch as well as appearance; the row may stay on screen.
        guard let lastID = visibleBooks.last?.searchResultID, visibleResultIDs.contains(lastID) else { return }
        model.loadMore()
    }

    private var diagnosticsCard: some View {
        DisclosureGroup("书源诊断（\(model.diagnosticCount) 条）") {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(model.diagnostics.enumerated()), id: \.offset) { _, diagnostic in
                    HStack(alignment: .top) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(diagnostic.message).font(.subheadline)
                            Text(diagnostic.code).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(.top, 10)
        }
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 18))
    }

    private var searchHistoryView: some View {
        ReadingCard {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("搜索历史").font(.headline)
                    Spacer()
                    Button("清空") { Task { await model.clearSearchKeywords() } }.font(.subheadline)
                }
                .padding(.bottom, 8)
                ForEach(model.searchKeywords) { item in
                    Divider().padding(.leading, 28)
                    HStack(spacing: 10) {
                        Button { keyword = item.word; startSearch() } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary)
                                Text(item.word).foregroundStyle(.primary).lineLimit(1)
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Button {
                            Task { await model.deleteSearchKeyword(item.word) }
                        } label: {
                            Image(systemName: "xmark").font(.caption.bold()).foregroundStyle(.tertiary)
                                .frame(width: 28, height: 28)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("删除 \(item.word)")
                    }
                    .padding(.vertical, 7)
                }
            }
        }
    }

    /// 可搜索书源：排除隐藏分组下的书源，避免未解锁时在搜索结果中出现。
    private var availableSources: [BookSource] {
        library.sources.filter { $0.enabled && !groupLocks.isSourceLocked($0.id) }
    }

    private var scopedSources: [BookSource] {
        if var fixedSource {
            fixedSource.enabled = true
            return groupLocks.isSourceLocked(fixedSource.id) ? [] : [fixedSource]
        }
        let enabled = availableSources
        if let selectedSourceID { return enabled.filter { $0.id == selectedSourceID } }
        guard !selectedGroups.isEmpty else { return enabled }
        let selected = selectedGroups.filter { !groupLocks.isGroupLocked($0) }
        return enabled.filter { source in selected.contains(where: source.hasGroup) }
    }

    /// 展示用搜索结果：隐藏分组下的书源结果不显示，解锁后再出现。
    private var visibleBooks: [SearchBook] {
        model.books.filter { !groupLocks.isSourceLocked($0.origin) }
    }

    private var scopeDisplay: String {
        if let fixedSource { return fixedSource.bookSourceName }
        if let selectedSourceID, let source = library.sources.first(where: { $0.id == selectedSourceID }) { return source.bookSourceName }
        let visibleGroups = selectedGroups.filter { !groupLocks.isGroupLocked($0) }
        return visibleGroups.isEmpty ? "全部书源" : visibleGroups.sorted().joined(separator: ",")
    }

    private func startSearch() {
        let value = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        searchIsPresented = false
        model.search(keyword: value, sources: scopedSources, precision: precisionSearch, sortOrder: searchSortOrder)
    }
}

private struct SearchLoadingRow: View {
    var body: some View {
        ReadingCard {
            HStack(spacing: 15) {
                RoundedRectangle(cornerRadius: 8).fill(.secondary.opacity(0.12)).frame(width: 58, height: 82)
                VStack(alignment: .leading, spacing: 10) {
                    RoundedRectangle(cornerRadius: 4).fill(.secondary.opacity(0.14)).frame(width: 150, height: 14)
                    RoundedRectangle(cornerRadius: 4).fill(.secondary.opacity(0.1)).frame(width: 90, height: 11)
                    RoundedRectangle(cornerRadius: 4).fill(.secondary.opacity(0.08)).frame(maxWidth: .infinity).frame(height: 11)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

private struct SearchStateCard<Actions: View>: View {
    let title: String
    let detail: String
    let systemImage: String
    @ViewBuilder let actions: Actions

    var body: some View {
        ReadingCard {
            VStack(spacing: 14) {
                Image(systemName: systemImage)
                    .font(.system(size: 32))
                    .foregroundStyle(ReadingTheme.accent)
                    .frame(width: 64, height: 64)
                    .background(ReadingTheme.accentSoft.opacity(0.5), in: Circle())
                VStack(spacing: 5) {
                    Text(title).font(.headline).multilineTextAlignment(.center)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                HStack(spacing: 10) { actions }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
        }
    }
}

private struct SearchBookRow: View {
    let book: SearchBook
    var source: BookSource? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            BookCoverArtwork(
                title: book.name,
                author: book.author,
                remoteURL: book.coverURL, source: source, bookURL: book.bookURL,
                width: 52,
                height: 74
            )
            VStack(alignment: .leading, spacing: 6) {
                Text(book.name).font(.body.weight(.medium)).foregroundStyle(.primary).lineLimit(2)
                HStack(spacing: 6) {
                    Text(book.author.isEmpty ? "未知作者" : book.author)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let wordCount = book.wordCountDisplay {
                        BookWordCountBadge(text: wordCount)
                    }
                }
                if let latest = book.latestChapterTitle, !latest.isEmpty {
                    Text(latest)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Text(book.origins.count > 1 ? "\(book.origins.count) 个来源" : book.originName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) {
            Rectangle().fill(ReadingTheme.separator).frame(height: 0.5)
                .padding(.leading, 66)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// Small capsule showing how many words a book has in source lists.
struct BookWordCountBadge: View {
    let text: String

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "text.alignleft")
                .font(.system(size: 8, weight: .semibold))
            Text(text)
                .font(.system(size: 10, weight: .semibold))
                .lineLimit(1)
                .monospacedDigit()
        }
        .foregroundStyle(ReadingTheme.accent)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(ReadingTheme.accentSoft, in: Capsule())
        .accessibilityLabel("字数 \(text)")
    }
}

private struct SettingsView: View {
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("themeMode") private var themeMode = "0"
    @ScaledMetric(relativeTo: .body) private var rowHeight = 52
    @State private var searchQuery = ""

    var body: some View {
        GeometryReader { geometry in
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    profileHeader(topInset: geometry.safeAreaInsets.top)
                    searchField
                        .padding(.horizontal, 28)
                        .padding(.bottom, 18)
                    if isSearching {
                        searchResultsView
                            .padding(.horizontal, 28)
                            .padding(.bottom, 32)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 24) {
                            appCard
                            moduleSection
                            readingSection
                            toolSection
                            rulesSection
                            settingSection("文件与存储") {
                                settingLink("文件管理", icon: "folder") {
                                    FileManagementView()
                                }
                                settingLink("本机书库备份", icon: "externaldrive.badge.timemachine") {
                                    LocalBackupView()
                                }
                                settingLink("整书离线", icon: "arrow.down.circle", showsSeparator: false) {
                                    OfflineBooksView()
                                }
                            }
                            supportSection
                        }
                        .padding(.horizontal, 28)
                        .padding(.bottom, 32)
                    }
                }
                .background(alignment: .top) {
                    Image("ProfileHeader")
                        .resizable()
                        .scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.safeAreaInsets.top + 156)
                        .clipped()
                        .overlay {
                            if colorScheme == .dark {
                                Color.black.opacity(0.78)
                            }
                        }
                        .overlay(alignment: .bottom) {
                            LinearGradient(
                                colors: [ProfileTheme.canvas.opacity(0), ProfileTheme.canvas],
                                startPoint: .top, endPoint: .bottom
                            )
                            .frame(height: 44)
                        }
                        .accessibilityHidden(true)
                }
            }
            .background(ProfileTheme.canvas)
            .ignoresSafeArea(.container, edges: .top)
            .accessibilityIdentifier("profile.scroll")
        }
        .background(ProfileTheme.canvas)
        .navigationBarHidden(true)
    }

    private var trimmedQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearching: Bool { !trimmedQuery.isEmpty }

    private var searchResults: [ProfileSearchEntry] {
        let tokens = trimmedQuery.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return [] }
        return Self.searchableEntries.filter { entry in
            let haystack = ([entry.title, entry.category] + entry.keywords).joined(separator: " ")
            return tokens.allSatisfy { haystack.localizedCaseInsensitiveContains($0) }
        }
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(ProfileTheme.secondary)
            TextField("搜索设置与功能", text: $searchQuery)
                .font(.subheadline)
                .foregroundStyle(ProfileTheme.ink)
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
                .submitLabel(.search)
            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(ProfileTheme.secondary.opacity(0.75))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索")
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .background(ProfileTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(ProfileTheme.separator, lineWidth: 0.6)
        }
        .accessibilityIdentifier("profile.searchField")
    }

    @ViewBuilder
    private var searchResultsView: some View {
        let results = searchResults
        if results.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(ProfileTheme.secondary)
                Text("没有找到相关设置")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ProfileTheme.ink)
                Text("试试「书源」「音乐」「侧边栏」「缓存」「备份」等关键词。")
                    .font(.caption)
                    .foregroundStyle(ProfileTheme.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 44)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                Text("找到 \(results.count) 项设置")
                    .font(.footnote)
                    .foregroundStyle(ProfileTheme.secondary)
                VStack(spacing: 0) {
                    ForEach(Array(results.enumerated()), id: \.element.id) { index, entry in
                        NavigationLink {
                            ProfileDestination { searchDestination(for: entry.route) }
                        } label: {
                            searchResultRow(entry, showsSeparator: index < results.count - 1)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("profile.searchResult.\(entry.id)")
                    }
                }
                .background(ProfileTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
        }
    }

    private func searchResultRow(_ entry: ProfileSearchEntry, showsSeparator: Bool) -> some View {
        HStack(spacing: 16) {
            ProfileSettingIcon(systemName: entry.icon)
                .frame(width: 26, height: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .font(.body)
                    .foregroundStyle(ProfileTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(entry.category)
                    .font(.caption)
                    .foregroundStyle(ProfileTheme.secondary)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.medium))
                .foregroundStyle(ProfileTheme.secondary.opacity(0.65))
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 11)
        .frame(minHeight: rowHeight)
        .contentShape(Rectangle())
        .overlay(alignment: .bottom) {
            if showsSeparator {
                Rectangle()
                    .fill(ProfileTheme.separator)
                    .frame(height: 0.5)
                    .padding(.leading, 60)
                    .padding(.trailing, 18)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func searchDestination(for route: ProfileSearchRoute) -> AnyView {
        switch route {
        case .readingPreferences: AnyView(ReadingPreferencesView())
        case .appearance: AnyView(ProfileAppearanceView())
        case .onlineTTS: AnyView(HttpTTSManagementView())
        case .bookmarks: AnyView(AllBookmarksView())
        case .history: AnyView(ReadingHistoryView())
        case .sources: AnyView(SourceManagementView())
        case .subscriptions: AnyView(RuleSubscriptionView())
        case .replaceRules: AnyView(ReplaceRuleManagementView())
        case .ai: AnyView(AISettingsView())
        case .localServer: AnyView(LocalServerView())
        case .txtRules: AnyView(TxtTocRuleManagementView())
        case .files: AnyView(FileManagementView())
        case .localBackup: AnyView(LocalBackupView())
        case .offline: AnyView(OfflineBooksView())
        case .sidebar: AnyView(SidebarSettingsView())
        case .other: AnyView(OtherSettingsView())
        case .about: AnyView(AboutView())
        case .modules: AnyView(ModuleSwitcherView())
        }
    }

    private static let searchableEntries: [ProfileSearchEntry] = [
        .init(id: "readingPreferences", title: "阅读设置", category: "阅读", icon: "textformat.size",
              keywords: ["字体", "字号", "字间距", "行距", "段距", "边距", "排版", "翻页", "正文", "简繁转换", "EPUB", "标题"], route: .readingPreferences),
        .init(id: "appearance", title: "外观", category: "阅读", icon: "circle.lefthalf.filled",
              keywords: ["主题", "深色", "浅色", "跟随系统", "e-ink", "墨水屏", "暗色模式", "夜间"], route: .appearance),
        .init(id: "onlineTTS", title: "在线朗读", category: "阅读", icon: "waveform",
              keywords: ["朗读", "听书", "语音", "TTS", "音色", "发音", "HTTP TTS", "Edge"], route: .onlineTTS),
        .init(id: "bookmarks", title: "书签", category: "阅读", icon: "bookmark",
              keywords: ["书签", "标记", "高亮", "收藏"], route: .bookmarks),
        .init(id: "history", title: "阅读记录", category: "阅读", icon: "clock",
              keywords: ["阅读记录", "历史", "记录", "阅读时长", "统计"], route: .history),
        .init(id: "sidebar", title: "侧边功能栏", category: "界面与工具", icon: "sidebar.left",
              keywords: ["侧边栏", "侧边功能栏", "悬浮栏", "悬浮窗", "边缘", "把手", "网速", "CPU", "资源占比", "内存消耗"], route: .sidebar),
        .init(id: "sidebarMetrics", title: "侧边栏实时状态（网速 / CPU / 内存）", category: "界面与工具", icon: "speedometer",
              keywords: ["网速", "实时网速", "CPU", "资源占比", "内存", "内存消耗", "设备状态", "性能"], route: .sidebar),
        .init(id: "sidebarMedia", title: "侧边栏媒体快捷控制", category: "界面与工具", icon: "music.note",
              keywords: ["音乐", "播放控制", "快捷控制", "侧边栏", "朗读控制", "暂停音乐"], route: .sidebar),
        .init(id: "sources", title: "书源管理", category: "书源与规则", icon: "globe",
              keywords: ["书源", "导入书源", "启用书源", "书源登录", "网络书源", "发现"], route: .sources),
        .init(id: "subscriptions", title: "规则订阅", category: "书源与规则", icon: "link",
              keywords: ["规则订阅", "订阅", "书源订阅", "RSS", "自动更新"], route: .subscriptions),
        .init(id: "replaceRules", title: "替换净化", category: "书源与规则", icon: "text.badge.checkmark",
              keywords: ["替换", "净化", "过滤", "广告", "正则"], route: .replaceRules),
        .init(id: "ai", title: "AI 净化设置", category: "书源与规则", icon: "sparkles",
              keywords: ["AI", "净化", "模型", "智能"], route: .ai),
        .init(id: "localServer", title: "MCP 与局域网服务", category: "书源与规则", icon: "antenna.radiowaves.left.and.right",
              keywords: ["MCP", "局域网", "本地服务器", "HTTP 服务", "网络服务"], route: .localServer),
        .init(id: "txtRules", title: "TXT 目录规则", category: "书源与规则", icon: "list.bullet.rectangle",
              keywords: ["TXT", "目录", "章节", "分章", "目录规则"], route: .txtRules),
        .init(id: "files", title: "文件管理", category: "文件与存储", icon: "folder",
              keywords: ["文件", "本地文件", "音乐文件", "视频文件", "本地书", "导入文件", "存储"], route: .files),
        .init(id: "localBackup", title: "本机书库备份", category: "文件与存储", icon: "externaldrive.badge.timemachine",
              keywords: ["备份", "恢复", "本机备份", "书库备份", "导出", "导入"], route: .localBackup),
        .init(id: "offline", title: "整书离线", category: "文件与存储", icon: "arrow.down.circle",
              keywords: ["离线", "缓存", "下载", "整书离线", "离线阅读"], route: .offline),
        .init(id: "other", title: "其他设置", category: "项目与支持", icon: "gearshape",
              keywords: ["其他设置", "启动页面", "启动页", "自动更新书架", "书架排序", "追更缓存", "剪贴板", "阅读口令", "清理缓存", "整理数据库", "日志", "诊断", "自动备份", "网络缓存"], route: .other),
        .init(id: "mediaConcurrent", title: "媒体播放（音乐 / 朗读 / 视频同时播放）", category: "其他设置", icon: "music.note",
              keywords: ["音乐", "视频", "朗读", "同时播放", "并发播放", "媒体播放", "声音重叠"], route: .other),
        .init(id: "about", title: "关于", category: "项目与支持", icon: "info.circle",
              keywords: ["关于", "版本", "软件信息", "开源许可"], route: .about),
        .init(id: "modules", title: "切换模块", category: "模块", icon: "square.stack.3d.up",
              keywords: ["模块", "切换模块", "红果", "网络模块", "拓展 App", "启动恢复模块"], route: .modules),
    ]

    private func profileHeader(topInset: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("我的")
                .font(.largeTitle.bold())
                .foregroundStyle(ProfileTheme.ink)
                .accessibilityAddTraits(.isHeader)
            Text("按照你的方式阅读")
                .font(.subheadline)
                .foregroundStyle(ProfileTheme.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 28)
        .padding(.top, topInset + 42)
        .padding(.bottom, 34)
    }

    private var appCard: some View {
        NavigationLink {
            AboutView()
        } label: {
            HStack(spacing: 16) {
                Image("BrandIcon")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 58, height: 58)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text(AppIdentity.name)
                        .font(.headline)
                        .foregroundStyle(ProfileTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("快速搜书，自由阅读")
                        .font(.footnote)
                        .foregroundStyle(ProfileTheme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ProfileTheme.ink.opacity(0.75))
                    .frame(width: 26, height: 26)
                    .background(ProfileTheme.detail.opacity(0.10), in: Circle())
                    .accessibilityHidden(true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 86, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(LinearGradient(
                        colors: [ProfileTheme.surface, ProfileTheme.appCardTint],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    ))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(ProfileTheme.surface.opacity(0.9), lineWidth: 0.75)
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("查看关于与版本信息")
        .accessibilityIdentifier("profile.about")
    }

    private var moduleSection: some View {
        settingSection("模块") {
            settingLink("切换模块", icon: "square.stack.3d.up", showsSeparator: false) {
                ModuleSwitcherView()
            }
            .accessibilityIdentifier("profile.switchModule")
        }
    }

    private var toolSection: some View {
        settingSection("界面与工具") {
            settingLink("侧边功能栏", icon: "sidebar.left", showsSeparator: false) {
                SidebarSettingsView()
            }
            .accessibilityIdentifier("profile.sidebarSettings")
        }
    }

    private var readingSection: some View {
        settingSection("阅读") {
            settingLink("阅读设置", icon: "textformat.size") { ReadingPreferencesView() }
            Menu {
                Picker("外观", selection: $themeMode) {
                    Text("跟随系统").tag("0")
                    Text("浅色").tag("1")
                    Text("深色").tag("2")
                    Text("E-Ink 模式").tag("3")
                }
            } label: {
                settingRow("外观", icon: "circle.lefthalf.filled", value: appearanceTitle, showsValuePill: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("外观")
            .accessibilityValue(appearanceTitle)
            .accessibilityIdentifier("profile.appearance")
            settingLink("在线朗读", icon: "waveform") { HttpTTSManagementView() }
            settingLink("书签", icon: "bookmark") { AllBookmarksView() }
            settingLink("阅读记录", icon: "clock", showsSeparator: false) {
                ReadingHistoryView()
            }
        }
    }

    private var rulesSection: some View {
        settingSection("书源与规则") {
            settingLink("书源管理", icon: "globe") { SourceManagementView() }
            settingLink("规则订阅", icon: "link") { RuleSubscriptionView() }
            settingLink("替换净化", icon: "text.badge.checkmark") { ReplaceRuleManagementView() }
            settingLink("AI 净化设置", icon: "sparkles") { AISettingsView() }
            settingLink("MCP 与局域网服务", icon: "antenna.radiowaves.left.and.right") { LocalServerView() }
            settingLink("TXT 目录规则", icon: "list.bullet.rectangle", showsSeparator: false) {
                TxtTocRuleManagementView()
            }
        }
    }

    private var supportSection: some View {
        settingSection("项目与支持") {
            Link(destination: AppIdentity.authorURL) {
                settingRow("开发者 Aminark", icon: "person.crop.circle", isExternal: true)
            }
            .buttonStyle(.plain)
            Link(destination: AppIdentity.projectURL) {
                settingRow("GitHub 项目", icon: "chevron.left.forwardslash.chevron.right", isExternal: true)
            }
            .buttonStyle(.plain)
            settingLink("其他设置", icon: "gearshape") { OtherSettingsView() }
            settingLink("关于", icon: "info.circle", showsSeparator: false) { AboutView() }
        }
    }

    private var appearanceTitle: String {
        switch themeMode {
        case "1": "浅色"
        case "2": "深色"
        case "3": "E-Ink 模式"
        default: "跟随系统"
        }
    }

    private func settingSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.body)
                .foregroundStyle(ProfileTheme.secondary)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0, content: content)
                .background(ProfileTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
    }

    private func settingLink<Destination: View>(
        _ title: String,
        icon: String,
        showsSeparator: Bool = true,
        @ViewBuilder destination: @escaping () -> Destination
    ) -> some View {
        NavigationLink {
            ProfileDestination(content: destination)
        } label: {
            settingRow(title, icon: icon, showsSeparator: showsSeparator)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("profile.\(icon)")
    }

    private func settingRow(
        _ title: String,
        icon: String,
        value: String? = nil,
        showsValuePill: Bool = false,
        isExternal: Bool = false,
        showsSeparator: Bool = true
    ) -> some View {
        HStack(spacing: 18) {
            ProfileSettingIcon(systemName: icon)
                .frame(width: 26, height: 24)
                .accessibilityHidden(true)
            Text(title)
                .font(.body)
                .foregroundStyle(ProfileTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let value {
                Text(value)
                    .font(.footnote)
                    .foregroundStyle(ProfileTheme.secondary)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, showsValuePill ? 10 : 0)
                    .padding(.vertical, showsValuePill ? 4 : 0)
                    .overlay {
                        if showsValuePill {
                            Capsule().strokeBorder(ProfileTheme.separator, lineWidth: 0.5)
                        }
                    }
            }
            Image(systemName: isExternal ? "arrow.up.right" : "chevron.right")
                .font(.caption.weight(.medium))
                .foregroundStyle(ProfileTheme.secondary.opacity(0.65))
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .frame(minHeight: rowHeight)
        .contentShape(Rectangle())
        .overlay(alignment: .bottom) {
            if showsSeparator {
                Rectangle()
                    .fill(ProfileTheme.separator)
                    .frame(height: 0.5)
                    .padding(.leading, 62)
                    .padding(.trailing, 18)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// NavigationView on iOS 15 constructs link destinations while laying out the rows.
// Defer their models and settings reads until the destination is displayed.
private struct ProfileDestination<Content: View>: View {
    let content: () -> Content
    var body: some View { content() }
}

private enum ProfileSearchRoute {
    case readingPreferences, appearance, onlineTTS, bookmarks, history
    case sources, subscriptions, replaceRules, ai, localServer, txtRules
    case files, localBackup, offline, sidebar, other, about, modules
}

private struct ProfileSearchEntry: Identifiable {
    let id: String
    let title: String
    let category: String
    let icon: String
    let keywords: [String]
    let route: ProfileSearchRoute
}

private struct ProfileAppearanceView: View {
    @AppStorage("themeMode") private var themeMode = "0"

    var body: some View {
        Form {
            Section {
                Picker("外观", selection: $themeMode) {
                    Text("跟随系统").tag("0")
                    Text("浅色").tag("1")
                    Text("深色").tag("2")
                    Text("E-Ink 模式").tag("3")
                }
            } footer: {
                Text("选择应用与阅读界面使用的明暗外观；E-Ink 模式适合墨水屏设备。")
            }
        }
        .navigationTitle("外观")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private enum ProfileTheme {
    static let canvas = adaptive(0xF8F8F7, dark: 0x111113)
    static let surface = adaptive(0xFFFFFF, dark: 0x232326)
    static let appCardTint = adaptive(0xFBF3EC, dark: 0x302923)
    static let ink = adaptive(0x171817, dark: 0xF3F0EC)
    static let secondary = adaptive(0x898A8C, dark: 0xA5A2A0)
    static let detail = adaptive(0xBA916B, dark: 0xD1AB84)
    static let separator = adaptive(0xEAEAEA, dark: 0x373638)

    private static func adaptive(_ light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((hex >> 16) & 0xff) / 255,
                green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255,
                alpha: 1
            )
        })
    }
}

private struct ProfileSettingIcon: View {
    let systemName: String

    var body: some View {
        Group {
            if systemName == "textformat.size" {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Text("A").font(.system(size: 24, weight: .light)).foregroundStyle(ProfileTheme.ink)
                    Text("A").font(.system(size: 13, weight: .medium)).foregroundStyle(ProfileTheme.detail)
                }
            } else if ["circle.lefthalf.filled", "waveform", "bookmark", "clock", "globe"].contains(systemName) {
                Canvas { context, size in
                    context.scaleBy(x: size.width / 24, y: size.height / 24)
                    draw(in: &context)
                }
                .frame(width: 22, height: 22)
            } else {
                Image(systemName: systemName)
                    .font(.system(size: 20, weight: .regular))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(ProfileTheme.ink, ProfileTheme.detail)
            }
        }
    }

    private func draw(in context: inout GraphicsContext) {
        let stroke = StrokeStyle(lineWidth: 1.65, lineCap: .round, lineJoin: .round)
        let circle = Path(ellipseIn: CGRect(x: 2.5, y: 2.5, width: 19, height: 19))
        switch systemName {
        case "circle.lefthalf.filled":
            var half = Path()
            half.addArc(center: CGPoint(x: 12, y: 12), radius: 9.5, startAngle: .degrees(90), endAngle: .degrees(270), clockwise: false)
            half.closeSubpath()
            context.fill(half, with: .color(ProfileTheme.ink))
            context.stroke(circle, with: .color(ProfileTheme.ink), style: stroke)
            var edge = Path()
            edge.addArc(center: CGPoint(x: 12, y: 12), radius: 10.2, startAngle: .degrees(105), endAngle: .degrees(255), clockwise: false)
            context.stroke(edge, with: .color(ProfileTheme.detail), style: StrokeStyle(lineWidth: 1, lineCap: .round))
        case "waveform":
            for (index, height) in [4.0, 12.0, 21.0, 14.0, 5.0].enumerated() {
                let bar = CGRect(x: 2 + Double(index) * 4.4, y: (24 - height) / 2, width: 2.4, height: height)
                context.fill(Path(roundedRect: bar, cornerRadius: 1.2), with: .color(index > 2 ? ProfileTheme.detail : ProfileTheme.ink))
            }
        case "bookmark":
            var bookmark = Path()
            bookmark.move(to: CGPoint(x: 5, y: 21))
            bookmark.addLine(to: CGPoint(x: 5, y: 4))
            bookmark.addQuadCurve(to: CGPoint(x: 7, y: 2), control: CGPoint(x: 5, y: 2))
            bookmark.addLine(to: CGPoint(x: 17, y: 2))
            bookmark.addQuadCurve(to: CGPoint(x: 19, y: 4), control: CGPoint(x: 19, y: 2))
            bookmark.addLine(to: CGPoint(x: 19, y: 21))
            bookmark.addLine(to: CGPoint(x: 12, y: 16))
            bookmark.closeSubpath()
            context.stroke(bookmark, with: .color(ProfileTheme.detail), style: stroke)
        case "clock":
            context.stroke(circle, with: .color(ProfileTheme.ink), style: stroke)
            var hands = Path()
            hands.move(to: CGPoint(x: 12, y: 6))
            hands.addLine(to: CGPoint(x: 12, y: 12))
            hands.addLine(to: CGPoint(x: 16, y: 15))
            context.stroke(hands, with: .color(ProfileTheme.detail), style: stroke)
        case "globe":
            let meridian = Path(ellipseIn: CGRect(x: 7.5, y: 2.5, width: 9, height: 19))
            context.stroke(meridian, with: .color(ProfileTheme.detail), style: stroke)
            var parallels = Path()
            for y in [7.0, 17.0] {
                parallels.move(to: CGPoint(x: 4, y: y))
                parallels.addQuadCurve(to: CGPoint(x: 20, y: y), control: CGPoint(x: 12, y: 12))
            }
            context.stroke(parallels, with: .color(ProfileTheme.detail), style: stroke)
            context.stroke(circle, with: .color(ProfileTheme.ink), style: stroke)
        default: break
        }
    }
}

private struct AllBookmarksView: View {
    private static let exportDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyMMddHHmmss"
        return formatter
    }()

    @EnvironmentObject private var activity: ReadingActivityModel
    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var sources: SourceLibraryModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var listState = BookmarkListState()
    @State private var editingBookmark: Bookmark?
    @State private var openedBookmark: (bookmark: Bookmark, book: Book, source: BookSource?)?
    @State private var exportDocument: BookmarkExportDocument?
    @State private var exportType = UTType.json
    @State private var exportError: String?

    var body: some View {
        let matches = activity.filteredBookmarks(query: listState.searchText)
        let sections = BookmarkSection.grouped(matches)
        VStack(spacing: 0) {
            ReadingPillSearchField(placeholder: "搜索书名、章节、原文或笔记", text: $listState.searchText)
                .accessibilityIdentifier("bookmarks.search")
            if matches.isEmpty && listState.isSearching {
                ReadingUnavailableView.search(text: listState.searchText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if matches.isEmpty {
                ReadingUnavailableView(
                    "暂无书签",
                    systemImage: "bookmark.slash",
                        description: Text("阅读时可添加书签，或长按正文划线、写批注。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                bookmarkList(sections)
            }
        }
        .background(ReadingTheme.canvas)
        .navigationTitle("书签")
        .navigationBarTitleDisplayMode(.inline)
        .readingNavigationDestination(isPresented: Binding(
            get: { openedBookmark != nil }, set: { if !$0 { openedBookmark = nil } }
        )) {
            if let openedBookmark {
                BookmarkReaderDestination(book: openedBookmark.book, bookmark: openedBookmark.bookmark, source: openedBookmark.source)
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if !matches.isEmpty { bookmarkMenu(matches: matches, sections: sections) }
            }
        }
        .sheet(item: $editingBookmark) { bookmark in
            BookmarkEditorView(bookmark: bookmark)
        }
        .fileExporter(
            isPresented: Binding(get: { exportDocument != nil }, set: { if !$0 { exportDocument = nil } }),
            document: exportDocument,
            contentType: exportType,
            defaultFilename: exportFilename(extension: exportType == .json ? "json" : "md")
        ) { result in
            if case .failure(let error) = result { exportError = error.localizedDescription }
        }
        .alert("导出失败", isPresented: Binding(
            get: { exportError != nil }, set: { if !$0 { exportError = nil } }
        )) { Button("好") {} } message: { Text(exportError ?? "") }
    }

    private func bookmarkMenu(matches: [Bookmark], sections: [BookmarkSection]) -> some View {
        Menu("书签选项", systemImage: "ellipsis.circle") {
            Button("全部折叠", systemImage: "chevron.up") {
                listState.collapsed = Set(sections.map(\.id))
            }
            .accessibilityIdentifier("bookmarks.collapseAll")
            Button("全部展开", systemImage: "chevron.down") {
                listState.collapsed.removeAll()
            }
            .accessibilityIdentifier("bookmarks.expandAll")
            Section(listState.isSearching ? "导出搜索结果（\(matches.count) 条）" : "导出全部书签（\(matches.count) 条）") {
                Button("导出 JSON", systemImage: "square.and.arrow.up") {
                    do {
                        exportType = .json
                        exportDocument = try BookmarkExportDocument(data: JSONEncoder().encode(matches))
                    } catch { exportError = error.localizedDescription }
                }
                .accessibilityIdentifier("bookmarks.exportJSON")
                Button("导出 Markdown", systemImage: "doc.text") {
                    exportType = .plainText
                    exportDocument = BookmarkExportDocument(data: Data(markdownExport(sections).utf8))
                }
                .accessibilityIdentifier("bookmarks.exportMarkdown")
            }
        }
        .accessibilityIdentifier("bookmarks.menu")
    }

    private func bookmarkList(_ sections: [BookmarkSection]) -> some View {
        let bookByKey = Dictionary(library.books.lazy.map { (BookmarkSection.ID(name: $0.name, author: $0.author), $0) },
                                   uniquingKeysWith: { first, _ in first })
        return List {
            ForEach(sections) { section in
                let isCollapsed = listState.collapsed.contains(section.id)
                Section {
                    sectionButton(section, isCollapsed: isCollapsed)
                    if !isCollapsed {
                        let book = bookByKey[section.id]
                        let source = book.flatMap { sources.source(id: $0.origin) }
                        ForEach(section.bookmarks) { bookmark in
                            bookmarkLink(bookmark, book: book, source: source)
                                .contextMenu {
                                    Button("编辑书签", systemImage: "square.and.pencil") { editingBookmark = bookmark }
                                }
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .readingListTopMargin(8)
        .readingScrollContentBackgroundHidden()
        .readingScrollDismissesKeyboard()
    }

    private func sectionButton(_ section: BookmarkSection, isCollapsed: Bool) -> some View {
        let author = section.id.author.isEmpty ? "未知作者" : section.id.author
        return Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                if isCollapsed { listState.collapsed.remove(section.id) }
                else { listState.collapsed.insert(section.id) }
            }
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(section.id.name).font(.headline).lineLimit(2)
                    Text(author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Text("\(section.bookmarks.count)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(ReadingTheme.accentSoft, in: Capsule())
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isCollapsed ? 0 : 90))
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(section.id.name)，\(author)，\(section.bookmarks.count) 条书签")
        .accessibilityValue(isCollapsed ? "已折叠" : "已展开")
        .accessibilityHint(isCollapsed ? "展开书签" : "折叠书签")
        .accessibilityIdentifier("bookmarks.section.\(section.id.name).\(section.id.author)")
    }

    @ViewBuilder private func bookmarkLink(_ bookmark: Bookmark, book: Book?, source: BookSource?) -> some View {
        if let book {
            Button { openedBookmark = (bookmark, book, source) } label: {
                HStack {
                    bookmarkRow(bookmark)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            Button { editingBookmark = bookmark } label: { bookmarkRow(bookmark) }
        }
    }

    private func bookmarkRow(_ bookmark: Bookmark) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(bookmark.chapterName.isEmpty ? "第 \(bookmark.chapterIndex + 1) 章" : bookmark.chapterName)
                .font(.headline).foregroundStyle(ReadingTheme.coral)
            if !bookmark.bookText.isEmpty {
                Text(bookmark.bookText).font(.footnote).foregroundStyle(.secondary).lineLimit(3)
            }
            if !bookmark.content.isEmpty {
                Label(bookmark.content, systemImage: "note.text").font(.caption).lineLimit(2)
            }
        }
        .bookmarkHighlightBar(bookmark)
        .padding(.vertical, 5)
    }

    private func markdownExport(_ sections: [BookmarkSection]) -> String {
        var output = ""
        for section in sections {
            let heading = [section.id.name, section.id.author].filter { !$0.isEmpty }.joined(separator: " · ")
            output += "## \(heading)\n\n"
            for bookmark in section.bookmarks {
                let chapter = bookmark.chapterName.isEmpty ? "第 \(bookmark.chapterIndex + 1) 章" : bookmark.chapterName
                let highlight = bookmark.highlightColor.map { " · \($0.name)划线" } ?? ""
                output += "### \(chapter)\(highlight)\n\n"
                let quote = bookmark.bookText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !quote.isEmpty {
                    let lines = quote.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                    output += lines.map { $0.isEmpty ? ">" : "> \($0)" }.joined(separator: "\n") + "\n\n"
                }
                let note = bookmark.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !note.isEmpty {
                    output += bookmark.isHighlight ? "**批注**\n\n" : "**摘要**\n\n"
                    output += note + "\n\n"
                }
            }
        }
        return output
    }

    private func exportFilename(extension value: String) -> String {
        "bookmark-\(Self.exportDateFormatter.string(from: Date())).\(value)"
    }
}

private struct BookmarkExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json, .plainText] }
    let data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { .init(regularFileWithContents: data) }
}

private struct BookmarkEditorView: View {
    @EnvironmentObject private var activity: ReadingActivityModel
    @Environment(\.dismiss) private var dismiss
    let bookmark: Bookmark
    @State private var bookText: String
    @State private var content: String
    @State private var color: BookmarkHighlightColor?

    init(bookmark: Bookmark) {
        self.bookmark = bookmark
        _bookText = State(initialValue: bookmark.bookText)
        _content = State(initialValue: bookmark.content)
        _color = State(initialValue: bookmark.highlightColor)
    }

    var body: some View {
        ReadingNavigationStack {
            Form {
                Section("原文") { TextEditor(text: $bookText).frame(minHeight: 150) }
                Section("划线颜色") {
                    ReaderHighlightColors(selected: color) { color = $0 }
                        .disabled(bookText.isEmpty && !bookmark.isHighlight)
                    if color != nil {
                        Button("清除划线颜色，保留书签") { color = nil }
                    }
                }
                Section(color == nil ? "摘要" : "批注") { TextEditor(text: $content).frame(minHeight: 120) }
                Section {
                    Button("删除书签", role: .destructive) {
                        Task { await activity.removeBookmark(bookmark); dismiss() }
                    }
                }
            }
            .navigationTitle(bookmark.chapterName.isEmpty ? "编辑书签" : bookmark.chapterName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        var updated = bookmark
                        updated.bookText = bookText
                        updated.content = content
                        updated.highlightColor = color
                        if color == nil {
                            updated.selectionLength = nil
                        } else if !bookmark.isHighlight || bookText != bookmark.bookText {
                            updated.selectionLength = bookText.utf16.count
                        }
                        Task { await activity.updateBookmark(updated); dismiss() }
                    }
                    .disabled(color != nil && bookText.isEmpty && !(bookmark.isHighlight && bookmark.bookText.isEmpty))
                }
            }
        }
    }
}

private struct BookmarkReaderDestination: View {
    @EnvironmentObject private var library: BookLibraryModel
    let book: Book
    let bookmark: Bookmark
    let source: BookSource?
    @State private var chapters: [BookChapter] = []
    @State private var preparedBook: Book?
    @State private var isLoading = true
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if let preparedBook, !chapters.isEmpty {
                if bookmark.isHighlight, book.origin == "local" || source != nil {
                    ReaderView(highlight: bookmark, book: preparedBook, chapters: chapters, source: source)
                } else if book.origin == "local" {
                    ReaderView(book: preparedBook, chapters: chapters, initialIndex: preparedBook.durChapterIndex)
                } else if let source {
                    ReaderView(book: preparedBook, chapters: chapters, initialIndex: preparedBook.durChapterIndex, source: source)
                } else {
                    ReadingUnavailableView("书源不可用", systemImage: "wifi.slash", description: Text("请先恢复或启用这本书对应的书源。"))
                }
            } else {
                Group {
                    if isLoading {
                        ProgressView("正在恢复书签位置…")
                    } else {
                        ReadingUnavailableView(
                            "无法打开书签",
                            systemImage: "bookmark.slash",
                            description: Text(errorMessage ?? "当前目录中找不到书签对应章节。")
                        )
                    }
                }
                .navigationTitle(bookmark.chapterName.isEmpty ? book.name : bookmark.chapterName)
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .task { await load() }
    }

    private func load() async {
        guard isLoading, chapters.isEmpty else { return }
        let loaded: [BookChapter]
        var resolvedBook = book
        if book.origin == "local" {
            let targetBook = book
            do {
                loaded = try await Task.detached {
                    try LocalBookService.live().loadChapters(book: targetBook).chapters
                }.value
            } catch {
                errorMessage = error.localizedDescription
                isLoading = false
                return
            }
        } else {
            guard let source else {
                errorMessage = "书源已删除或未启用。"
                isLoading = false
                return
            }
            let coordinator = Self.chapterCoordinator()
            let cached = await coordinator.storedChapters(bookURL: book.bookUrl)
            if cached.isEmpty {
                let report = await coordinator.refresh(book: book, source: source, persistDirectory: false)
                if report.refreshed {
                    if library.contains(book), !(await library.commitPreparedUpdate(requestedBook: book, report: report)) {
                        errorMessage = "更新后的书籍保存失败，已保留原书籍和阅读位置。"
                        isLoading = false
                        return
                    }
                    resolvedBook = library.books.first(where: { $0.bookUrl == report.book.bookUrl }) ?? report.book
                }
                loaded = report.chapters
                if loaded.isEmpty { errorMessage = report.diagnostics.first?.message ?? "目录加载失败。" }
            } else {
                loaded = cached
            }
        }
        guard let target = targetIndex(in: loaded) else {
            isLoading = false
            return
        }
        var restored = resolvedBook
        if restored.readConfig == nil { restored.readConfig = BookReadConfig() }
        restored.readConfig?.epubLocation = bookmark.epubLocation
        restored.durChapterIndex = target
        restored.durChapterPos = max(bookmark.chapterPosition, 0)
        restored.durChapterTitle = loaded[target].title
        chapters = loaded
        preparedBook = restored
        isLoading = false
    }

    private func targetIndex(in chapters: [BookChapter]) -> Int? {
        bookmark.resolvedChapterIndex(in: chapters) ?? chapters.firstIndex(where: { !$0.isVolume })
    }

    private static func chapterCoordinator() -> BookUpdateCoordinator {
        BookUpdateCoordinator(repository: AppBookChapterRepository.live())
    }
}

private struct SearchScopeSheet: View {
    @Environment(\.dismiss) private var dismiss
    let sources: [BookSource]
    let groups: [String]
    @Binding var selectedGroups: Set<String>
    @Binding var selectedSourceID: String?
    @State private var mode = 0
    @State private var sourceFilter = ""
    @State private var filterIsPresented = false
    @State private var workingGroups: Set<String>
    @State private var workingSourceID: String?

    init(
        sources: [BookSource],
        groups: [String],
        selectedGroups: Binding<Set<String>>,
        selectedSourceID: Binding<String?>
    ) {
        self.sources = sources
        self.groups = groups
        _selectedGroups = selectedGroups
        _selectedSourceID = selectedSourceID
        _workingGroups = State(initialValue: selectedGroups.wrappedValue)
        _workingSourceID = State(initialValue: selectedSourceID.wrappedValue)
        _mode = State(initialValue: selectedSourceID.wrappedValue == nil ? 0 : 1)
    }

    var body: some View {
        ReadingNavigationStack {
            List {
                Picker("范围类型", selection: $mode) {
                    Text("分组").tag(0)
                    Text("书源").tag(1)
                }
                .pickerStyle(.segmented)

                Button("全部书源") {
                    selectedGroups.removeAll()
                    selectedSourceID = nil
                    dismiss()
                }

                if mode == 0 {
                    ForEach(groups, id: \.self) { group in
                        Button {
                            workingSourceID = nil
                            if !workingGroups.insert(group).inserted { workingGroups.remove(group) }
                        } label: {
                            HStack {
                                Text(group).foregroundStyle(.primary)
                                Spacer()
                                if workingGroups.contains(group) { Image(systemName: "checkmark") }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .readingFullHitArea()
                        }
                    }
                } else {
                    ForEach(filteredSources) { source in
                        Button {
                            workingGroups.removeAll()
                            workingSourceID = source.id
                            filterIsPresented = false
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(source.bookSourceName).foregroundStyle(.primary)
                                    Text(source.bookSourceUrl).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if workingSourceID == source.id { Image(systemName: "checkmark") }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .readingFullHitArea()
                        }
                    }
                }
            }
            .navigationTitle("分组或书源")
            .navigationBarTitleDisplayMode(.inline)
            .readingSearchable(text: $sourceFilter, isPresented: $filterIsPresented, prompt: "筛选书源")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确定") {
                        selectedGroups = workingGroups
                        selectedSourceID = workingSourceID
                        dismiss()
                    }
                }
            }
        }
    }

    private var filteredSources: [BookSource] {
        guard !sourceFilter.isEmpty else { return sources }
        return sources.filter {
            $0.bookSourceName.localizedCaseInsensitiveContains(sourceFilter)
                || $0.bookSourceUrl.localizedCaseInsensitiveContains(sourceFilter)
        }
    }
}

private struct ReadingPreferencesView: View {
    @AppStorage(EPUBReadingMode.preferenceKey) private var defaultEPUBMode = EPUBReadingMode.original
    @AppStorage(ChineseConverterMode.preferenceKey) private var chineseConverterType = ChineseConverterMode.off
    @AppStorage("textSize") private var fontSize = 20.0
    @AppStorage("letterSpacing") private var letterSpacing = 0.1
    @AppStorage("lineSpacingExtra") private var lineSpacing = 12.0
    @AppStorage("paragraphSpacing") private var paragraphSpacing = 2.0
    @AppStorage("paragraphIndent") private var paragraphIndent = "　　"
    @AppStorage("paddingLeft") private var paddingLeft = 16.0
    @AppStorage("paddingRight") private var paddingRight = 16.0
    @AppStorage("paddingTop") private var paddingTop = 6.0
    @AppStorage("paddingBottom") private var paddingBottom = 6.0
    @AppStorage("textBold") private var fontWeight = 0
    @AppStorage("titleMode") private var titleMode = 0
    @AppStorage("titleSize") private var titleSize = 0.0
    @AppStorage("titleTopSpacing") private var titleTopSpacing = 0.0
    @AppStorage("titleBottomSpacing") private var titleBottomSpacing = ReaderTypography.defaultTitleBottomSpacing
    @AppStorage("underlineMode") private var underlineMode = 0
    private var palette = ReadingPalettePreference()
    @AppStorage("pageAnim") private var pageAnimation = 0
    @AppStorage("readerVolumePaging") private var volumePaging = false
    @AppStorage("readerHardwarePaging") private var hardwarePaging = true
    @AppStorage("readerKeepScreenOn") private var keepScreenOn = false
    @AppStorage("readerHideHomeIndicator") private var hideHomeIndicator = false

    var body: some View {
        let appearance = palette.resolved
        Form {
            Section("EPUB") {
                Picker("默认 EPUB 阅读模式", selection: $defaultEPUBMode) {
                    ForEach(EPUBReadingMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
            }
            Section("排版") {
                Picker("简繁转换", selection: $chineseConverterType) {
                    ForEach(ChineseConverterMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                ReadingLabeledContent("字号", value: String(format: "%.0f", fontSize))
                Slider(value: $fontSize, in: 5...50, step: 1)
                ReadingLabeledContent("字间距", value: String(format: "%.2f", letterSpacing))
                Slider(value: $letterSpacing, in: -0.5...0.5, step: 0.01)
                ReadingLabeledContent("行间距", value: String(format: "%.0f", lineSpacing))
                Slider(value: $lineSpacing, in: 0...50, step: 1)
                ReadingLabeledContent("段距", value: String(format: "%.1f", paragraphSpacing))
                Slider(value: $paragraphSpacing, in: 0...50, step: 1)
                Picker("字重", selection: $fontWeight) {
                    Text("正常").tag(0)
                    Text("粗体").tag(1)
                    Text("细体").tag(2)
                }
                TextField("段落缩进字符", text: $paragraphIndent)
                Picker("下划线", selection: $underlineMode) {
                    Text("关闭").tag(0)
                    Text("实线").tag(1)
                    Text("虚线").tag(2)
                }
            }
            Section("正文边距") {
                paddingSlider("左边距", value: $paddingLeft)
                paddingSlider("右边距", value: $paddingRight)
                paddingSlider("上边距", value: $paddingTop)
                paddingSlider("下边距", value: $paddingBottom)
            }
            Section("章节标题") {
                Picker("标题模式", selection: $titleMode) {
                    Text("左对齐").tag(0)
                    Text("居中").tag(1)
                    Text("隐藏").tag(2)
                }
                ReadingLabeledContent("字号增量", value: String(format: "%+.0f", titleSize))
                Slider(value: $titleSize, in: -10...30, step: 1)
                ReadingLabeledContent("上间距", value: String(Int(titleTopSpacing)))
                Slider(value: $titleTopSpacing, in: 0...100, step: 1)
                ReadingLabeledContent("下间距", value: String(Int(titleBottomSpacing)))
                Slider(value: $titleBottomSpacing, in: 0...100, step: 1)
            }
            Section("翻页") {
                Picker("翻页模式", selection: $pageAnimation) {
                    Text("覆盖").tag(0)
                    Text("滑动").tag(1)
                    Text("仿真").tag(2)
                    Text("滚动").tag(3)
                    Text("无动画").tag(4)
                }
                Toggle("外设翻页（键盘 / 翻页器 / 手柄）", isOn: $hardwarePaging)
            }
            Section("屏幕") {
                Toggle("音量键翻页", isOn: $volumePaging)
                Toggle("阅读配色与应用联动", isOn: palette.$linked)
                Toggle("阅读时不自动锁屏", isOn: $keepScreenOn)
                if #available(iOS 16.0, *) {
                    Toggle("阅读时隐藏小横条", isOn: $hideHomeIndicator)
                }
            }
            Section("阅读背景") {
                ForEach(ReaderStylePreset.legadoDefaults) { preset in
                    Button {
                        palette.choose(preset.id)
                    } label: {
                        HStack {
                            RoundedRectangle(cornerRadius: 5)
                                .fill(Color(uiColor: preset.background))
                                .frame(width: 38, height: 28)
                                .overlay {
                                    RoundedRectangle(cornerRadius: 5).stroke(Color.secondary.opacity(0.5))
                                }
                            Text(preset.name).foregroundStyle(.primary)
                            Spacer()
                            if palette.backgrounds.hasImages(for: preset) {
                                Image(systemName: "photo").accessibilityLabel("已设置背景图片")
                            }
                            if appearance.preset.id == preset.id {
                                Image(systemName: "checkmark").foregroundStyle(ReadingTheme.accent)
                            }
                        }
                    }
                }
            }
            Section("预览") {
                Text("雨落在旧城的瓦檐上，故事从一束灯光开始。")
                    .tracking(letterSpacing * fontSize)
                    .font(.system(size: fontSize, design: .serif))
                    .lineSpacing(lineSpacing)
                    .foregroundStyle(Color(uiColor: appearance.foreground))
                    .padding(.vertical, 12)
                    .listRowBackground(ReaderPaperBackground(color: appearance.base.background, image: palette.backgroundImage))
            }
        }
        .navigationTitle("阅读设置")
        .task(id: appearance.imageFile) { await palette.loadBackground(appearance.imageFile) }
    }

    private func paddingSlider(_ title: String, value: Binding<Double>) -> some View {
        VStack {
            ReadingLabeledContent(title, value: String(Int(value.wrappedValue)))
            Slider(value: value, in: 0...100, step: 1)
        }
    }
}
