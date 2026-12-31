import SwiftUI

struct ExploreView: View {
    @EnvironmentObject private var sourceLibrary: SourceLibraryModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var presentedExploreSource: BookSource?
    @State private var editingSource: BookSource?
    @State private var loginSource: BookSource?
    @State private var searchSource: BookSource?
    @State private var pendingDeletion: SourceCatalogIndex.Entry?
    @State private var rowFrames = ExploreRowFrameStore()
    @State private var scrollBar = DraggableScrollBarModel()
    // 发现页按书源分组展示：默认全部展开，点分组标题可收起/展开。
    @State private var collapsedExploreGroups: Set<String> = []
    @ObservedObject private var groupLocks = SourceGroupLockStore.shared
    @State private var lockPrompt: GroupLockPrompt?

    private var exploreEntries: [SourceCatalogIndex.Entry] {
        sourceLibrary.catalogIndex.exploreEntries
    }

    private struct ExploreSourceGroup: Identifiable {
        let id: String
        let title: String
        let entries: [SourceCatalogIndex.Entry]
    }

    private func groupedEntries(_ entries: [SourceCatalogIndex.Entry]) -> [ExploreSourceGroup] {
        let ungroupedTitle = "未分组"
        var order: [String] = []
        var buckets: [String: [SourceCatalogIndex.Entry]] = [:]
        for entry in entries {
            let group = entry.groups.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let key = group.isEmpty ? ungroupedTitle : group
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(entry)
        }
        let titled = order.filter { $0 != ungroupedTitle }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let sorted = titled + (order.contains(ungroupedTitle) ? [ungroupedTitle] : [])
        return sorted.map { ExploreSourceGroup(id: $0, title: $0, entries: buckets[$0] ?? []) }
    }

    var body: some View {
        let entries = exploreEntries
        let isLoading = entries.isEmpty && !sourceLibrary.didFinishInitialLoad
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                header
                VStack(spacing: 0) {
                    sectionHeading(count: entries.count, loading: isLoading)
                        .padding(.top, 4)
                        .padding(.bottom, entries.isEmpty && !isLoading ? 0 : 10)
                    if isLoading {
                        loadingState
                    } else if entries.isEmpty {
                        emptyState
                    } else {
                        let groups = groupedEntries(entries)
                        let positions = Dictionary(uniqueKeysWithValues: entries.enumerated().map { ($1.id, $0) })
                        LazyVStack(spacing: 12) {
                            ForEach(groups) { group in
                                let locked = groupLocks.isGroupLocked(group.id)
                                VStack(spacing: 8) {
                                    exploreGroupHeader(group, locked: locked)
                                    if !locked, !collapsedExploreGroups.contains(group.id) {
                                        ForEach(group.entries.filter { !groupLocks.isSourceLocked($0.id) }) { entry in
                                            exploreSourceButton(entry, position: positions[entry.id] ?? 0)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 28)
            }
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
            .readingScrollBarResolver(scrollBar)
        }
        .readingDraggableScrollBar(scrollBar)
        .coordinateSpace(name: "exploreRoot")
        .accessibilityIdentifier("explore.scroll")
        .background {
            ReadingTheme.canvas.ignoresSafeArea()
                .overlay(alignment: .top) {
                    if !entries.isEmpty {
                        ExploreHeaderWave()
                            .fill(ReadingTheme.groupedCanvas.opacity(0.6))
                            .frame(height: 160)
                            .padding(.top, 46)
                            .accessibilityHidden(true)
                    }
                }
        }
        .readingNavigationDestination(isPresented: Binding(
            get: { presentedExploreSource != nil },
            set: { if !$0 { presentedExploreSource = nil } }
        )) {
            if let source = presentedExploreSource {
                ExploreSourceView(source: source)
            }
        }
        .readingNavigationDestination(isPresented: Binding(
            get: { searchSource != nil },
            set: { if !$0 { searchSource = nil } }
        )) {
            if let source = searchSource {
                SearchView(fixedSource: source)
            }
        }
        .sheet(item: $editingSource) { source in
            ReadingNavigationStack {
                SourceEditorView(source: source) { saved in
                    Task { _ = await sourceLibrary.saveSource(saved, replacing: source.id) }
                }
            }
            .environmentObject(sourceLibrary)
        }
        .sheet(item: $loginSource) { source in
            ReadingNavigationStack {
                SourceLoginView(source: source)
            }
            .environmentObject(sourceLibrary)
        }
        .sheet(item: $lockPrompt) { prompt in
            GroupLockPromptSheet(prompt: prompt)
        }
        .overlay {
            if let entry = pendingDeletion {
                deleteConfirmation(for: entry)
            }
        }
        .navigationBarHidden(true)
    }

    private func exploreGroupHeader(_ group: ExploreSourceGroup, locked: Bool) -> some View {
        let collapsed = !locked && collapsedExploreGroups.contains(group.id)
        let visibleCount = group.entries.filter { !groupLocks.isSourceLocked($0.id) }.count
        return Button {
            if locked {
                lockPrompt = .unlock(group: group.title)
            } else {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.88)) {
                    if collapsed { collapsedExploreGroups.remove(group.id) }
                    else { collapsedExploreGroups.insert(group.id) }
                }
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: locked ? "lock.fill" : (collapsed ? "folder" : "folder.fill"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(locked ? ReadingTheme.coral : ReadingTheme.accent)
                    .frame(width: 26, height: 26)
                    .background((locked ? ReadingTheme.coral : ReadingTheme.accent).opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                Text(group.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ReadingTheme.ink)
                    .lineLimit(1)
                if locked {
                    Text("已隐藏")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(ReadingTheme.groupedCanvas, in: Capsule())
                } else {
                    Text("\(visibleCount)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(ReadingTheme.groupedCanvas, in: Capsule())
                }
                Spacer(minLength: 8)
                Image(systemName: locked ? "lock.fill" : (collapsed ? "chevron.right" : "chevron.down"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(locked ? ReadingTheme.coral : ReadingTheme.ink.opacity(0.5))
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 46)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(ReadingTheme.surface)
                    .shadow(color: .black.opacity(0.03), radius: 8, y: 4)
            }
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .contextMenu { exploreGroupMenu(group, locked: locked) }
        .accessibilityLabel(locked ? "\(group.title)分组，已隐藏" : "\(group.title)分组，\(visibleCount) 个书源")
        .accessibilityValue(locked ? "已隐藏" : (collapsed ? "已收起" : "已展开"))
        .accessibilityHint(locked ? "轻点输入密码解锁分组" : (collapsed ? "轻点展开分组" : "轻点收起分组，长按可隐藏分组"))
        .accessibilityIdentifier("explore.group.\(group.id)")
    }

    /// 分组文件夹长按菜单：隐藏 / 解锁 / 修改密码 / 取消隐藏。
    @ViewBuilder
    private func exploreGroupMenu(_ group: ExploreSourceGroup, locked: Bool) -> some View {
        let hasPassword = groupLocks.hasPassword(for: group.title)
        if !hasPassword {
            Button {
                lockPrompt = .setPassword(group: group.title)
            } label: {
                Label("隐藏", systemImage: "eye.slash")
            }
            .accessibilityIdentifier("explore.group.action.hide")
        } else if locked {
            Button {
                lockPrompt = .unlock(group: group.title)
            } label: {
                Label("解锁", systemImage: "lock.open")
            }
            .accessibilityIdentifier("explore.group.action.unlock")
            Button {
                lockPrompt = .changePassword(group: group.title)
            } label: {
                Label("修改密码", systemImage: "key")
            }
            Divider()
            Button(role: .destructive) {
                lockPrompt = .removeLock(group: group.title)
            } label: {
                Label("取消隐藏", systemImage: "eye")
            }
            .accessibilityIdentifier("explore.group.action.removeLock")
        } else {
            Button {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) {
                    groupLocks.lockGroup(group.title)
                }
            } label: {
                Label("重新隐藏", systemImage: "eye.slash")
            }
            .accessibilityIdentifier("explore.group.action.hide")
            Button {
                lockPrompt = .changePassword(group: group.title)
            } label: {
                Label("修改密码", systemImage: "key")
            }
            Divider()
            Button(role: .destructive) {
                lockPrompt = .removeLock(group: group.title)
            } label: {
                Label("取消隐藏", systemImage: "eye")
            }
            .accessibilityIdentifier("explore.group.action.removeLock")
        }
    }

    private func exploreSourceButton(_ entry: SourceCatalogIndex.Entry, position: Int) -> some View {
        Button {
            presentedExploreSource = sourceLibrary.source(id: entry.id)
        } label: {
            ExploreSourceRow(entry: entry, position: position)
        }
        .buttonStyle(.plain)
        .background {
            GeometryReader { proxy in
                let frame = proxy.frame(in: .named("exploreRoot"))
                Color.clear
                    .onAppear { rowFrames.set(frame, for: entry.id) }
                    .onChange(of: frame) { newFrame in rowFrames.set(newFrame, for: entry.id) }
            }
        }
        .contextMenu { sourceMenu(for: entry) }
    }

    @ViewBuilder
    private func deleteConfirmation(for entry: SourceCatalogIndex.Entry) -> some View {
        GeometryReader { proxy in
            let size = proxy.size
            let anchor = rowFrames.frame(for: entry.id)
            let cardWidth = min(312, max(240, size.width - 32))
            let cardHeight: CGFloat = 164
            let proposedCenterX = anchor?.midX ?? size.width / 2
            let anchorBottom = anchor?.maxY ?? (size.height / 2)
            let anchorTop = anchor?.minY ?? (size.height / 2)
            let fitsBelow = anchorBottom + 10 + cardHeight <= size.height - 12
            let originY = fitsBelow ? anchorBottom + 10 : max(anchorTop - 10 - cardHeight, 12)
            let originX = min(max(proposedCenterX - cardWidth / 2, 16), max(size.width - cardWidth - 16, 16))
            ZStack(alignment: .topLeading) {
                Color.black.opacity(0.22)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { pendingDeletion = nil }
                    .accessibilityLabel("关闭删除确认")
                deleteCard(for: entry)
                    .frame(width: cardWidth)
                    .offset(x: originX, y: originY)
            }
        }
    }

    private func deleteCard(for entry: SourceCatalogIndex.Entry) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("删除书源《\(entry.name)》？")
                .font(.headline)
                .foregroundStyle(ReadingTheme.ink)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Text("删除后该书的发现入口与搜索规则会一并移除，且无法恢复。")
                .font(.caption)
                .foregroundStyle(ReadingTheme.ink.opacity(0.6))
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("取消") { pendingDeletion = nil }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(ReadingTheme.ink)
                    .frame(maxWidth: .infinity, minHeight: 38)
                    .background(ReadingTheme.groupedCanvas, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("explore.delete.cancel")
                Button("删除书源") {
                    pendingDeletion = nil
                    Task { await sourceLibrary.remove(sourceIDs: [entry.id]) }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.white)
                .frame(maxWidth: .infinity, minHeight: 38)
                .background(Color.red, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .buttonStyle(.plain)
                .accessibilityIdentifier("explore.delete.confirm")
            }
            .padding(.top, 2)
        }
        .padding(14)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(ReadingTheme.surface)
                .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(ReadingTheme.separator, lineWidth: 0.5)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("explore.deleteConfirm")
    }

    /// Long-press actions mirroring Android's explore source popup menu.
    @ViewBuilder
    private func sourceMenu(for entry: SourceCatalogIndex.Entry) -> some View {
        Button {
            Task {
                if entry.isPinned {
                    await sourceLibrary.unpinFromTop(sourceID: entry.id)
                } else {
                    await sourceLibrary.pinToTop(sourceID: entry.id)
                }
            }
        } label: {
            Label(entry.isPinned ? "取消置顶" : "置顶",
                  systemImage: entry.isPinned ? "pin.slash" : "arrow.up.to.line")
        }
        .accessibilityIdentifier(entry.isPinned ? "explore.action.unpin" : "explore.action.pin")
        Button {
            editingSource = sourceLibrary.source(id: entry.id)
        } label: {
            Label("编辑", systemImage: "square.and.pencil")
        }
        .accessibilityIdentifier("explore.action.edit")
        if let source = sourceLibrary.source(id: entry.id), source.offersLogin {
            Button {
                loginSource = source
            } label: {
                Label("登录", systemImage: "person.crop.circle")
            }
            .accessibilityIdentifier("explore.action.login")
        }
        Button {
            searchSource = sourceLibrary.source(id: entry.id)
        } label: {
            Label("搜索", systemImage: "magnifyingglass")
        }
        .accessibilityIdentifier("explore.action.search")
        Button {
            Task { await refreshExploreSource(entry) }
        } label: {
            Label("刷新", systemImage: "arrow.clockwise")
        }
        .accessibilityIdentifier("explore.action.refresh")
        Divider()
        Button(role: .destructive) {
            pendingDeletion = entry
        } label: {
            Label("删除", systemImage: "trash")
        }
        .accessibilityIdentifier("explore.action.delete")
    }

    private func refreshExploreSource(_ entry: SourceCatalogIndex.Entry) async {
        // Android clears the cached explore kinds so the next entry re-reads them.
        if let source = sourceLibrary.source(id: entry.id) {
            BookSourceRuntimeStore.shared.put(sourceID: source.id, key: "exploreInfoMap", value: "")
        }
        sourceLibrary.notice = .init(kind: .success, title: "已刷新书源", detail: "已清除《\(entry.name)》的发现缓存，重新进入即可加载最新分类。")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("发现")
                    .font(.largeTitle.bold())
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                NavigationLink { ExploreSourceSearchView() } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 22, weight: .regular))
                        .frame(width: 44, height: 44)
                        .background {
                            RoundedRectangle(cornerRadius: 15, style: .continuous)
                                .fill(ReadingTheme.groupedCanvas.opacity(0.75))
                                .shadow(color: .black.opacity(0.06), radius: 4, y: 3)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("搜索书源")
                .accessibilityIdentifier("explore.search")
            }
            Text("下一本好书，在这里遇见")
                .font(.subheadline)
                .foregroundStyle(ReadingTheme.ink.opacity(0.55))
        }
        .padding(.horizontal, 26)
        .padding(.top, 18)
        .padding(.bottom, 18)
    }

    private func sectionHeading(count: Int, loading: Bool = false) -> some View {
        let isEmpty = count == 0 && !loading
        return HStack(spacing: 10) {
            if !isEmpty {
                Capsule()
                    .fill(ReadingTheme.ink)
                    .frame(width: 4, height: 18)
                    .accessibilityHidden(true)
            }
            Text("书源发现")
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            if loading {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(ReadingTheme.groupedCanvas)
                    .frame(width: 54, height: 12)
                    .accessibilityHidden(true)
            } else {
                NavigationLink { SourceManagementView() } label: {
                    HStack(spacing: 5) {
                        Text("\(count)个书源")
                            .font(.footnote)
                        if !isEmpty {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .medium))
                        }
                    }
                    .foregroundStyle(ReadingTheme.ink.opacity(0.55))
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("explore.sourceCount")
            }
        }
        .padding(.horizontal, isEmpty ? 0 : 3)
    }

    /// 首次读取书源完成前展示骨架占位，避免先闪出“暂无发现书源 / 添加书源”默认页面。
    private var loadingState: some View {
        VStack(spacing: 12) {
            ForEach(0..<5, id: \.self) { _ in
                HStack(spacing: 16) {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(ReadingTheme.groupedCanvas)
                        .frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 7) {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(ReadingTheme.groupedCanvas)
                            .frame(width: 128, height: 14)
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(ReadingTheme.groupedCanvas.opacity(0.65))
                            .frame(width: 84, height: 11)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(minHeight: 60)
                .background {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(ReadingTheme.surface)
                        .shadow(color: .black.opacity(0.03), radius: 10, y: 4)
                }
            }
        }
        .accessibilityHidden(true)
    }

    private var emptyState: some View {
        VStack(spacing: 0) {
            Image("ExploreEmptyBook")
                .resizable()
                .scaledToFit()
                .frame(width: 150, height: 100)
                .opacity(colorScheme == .dark ? 0.75 : 1)
                .accessibilityHidden(true)
            Text("暂无发现书源")
                .font(.title3.bold())
                .padding(.top, 12)
            Text("添加带有发现分类的书源，即可在这里浏览书籍")
                .font(.subheadline)
                .foregroundStyle(ReadingTheme.ink.opacity(0.55))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 14)
            NavigationLink { SourceManagementView() } label: {
                HStack(spacing: 10) {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .medium))
                    Text("添加书源").font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(ReadingTheme.onAccent)
                .frame(width: 166, height: 40)
                .background {
                    Capsule().fill(LinearGradient(
                        colors: [ReadingTheme.accentFill, ReadingTheme.emphasisSurface],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    ))
                }
                .padding(.vertical, 2)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("explore.addSource")
            .padding(.top, 28)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 54)
    }
}

private struct ExploreSourceRow: View {
    let entry: SourceCatalogIndex.Entry
    let position: Int
    @ScaledMetric(relativeTo: .body) private var nameSize: CGFloat = 16

    var body: some View {
        HStack(spacing: 16) {
            ExploreSourceIcon(bookSourceType: entry.bookSourceType, position: position)
                .frame(width: 26, height: 26)
                .frame(width: 44, height: 44)
                .background {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(LinearGradient(colors: [ReadingTheme.groupedCanvas.opacity(0.65), ReadingTheme.groupedCanvas.opacity(0.9)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(entry.name)
                        .font(.system(size: nameSize, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    if entry.isPinned {
                        ExplorePinnedBadge()
                    }
                }
                Text(entry.subtitle)
                    .font(.caption)
                    .foregroundStyle(ReadingTheme.ink.opacity(0.55))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(ReadingTheme.ink.opacity(0.55))
                .padding(.trailing, 4)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(ReadingTheme.surface)
                .shadow(color: .black.opacity(0.035), radius: 12, y: 6)
        }
        .contentShape(RoundedRectangle(cornerRadius: 18))
    }
}

private struct ExplorePinnedBadge: View {
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "pin.fill")
                .font(.system(size: 8, weight: .semibold))
            Text("置顶")
                .font(.system(size: 10, weight: .semibold))
        }
        .foregroundStyle(ReadingTheme.coral)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(ReadingTheme.coral.opacity(0.14), in: Capsule())
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("已置顶")
    }
}

@MainActor
private final class ExploreRowFrameStore {
    private var frames: [String: CGRect] = [:]

    func set(_ frame: CGRect, for id: String) {
        frames[id] = frame
    }

    func frame(for id: String) -> CGRect? {
        frames[id]
    }
}

private struct ExploreSourceIcon: View {
    let bookSourceType: Int
    let position: Int

    var body: some View {
        Group {
            if bookSourceType == 1 {
                Image(systemName: "headphones")
            } else if bookSourceType == 4 {
                Image(systemName: "play.rectangle")
            } else if bookSourceType == 2 {
                Image(systemName: "photo.on.rectangle.angled")
            } else {
                switch position % 7 {
                case 0: Image(systemName: "cloud")
                case 1, 4: ExploreGem().stroke(style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))
                case 3: Image(systemName: "sparkles")
                case 6: ExploreStackIcon().stroke(style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))
                default: Image(systemName: "book")
                }
            }
        }
        .font(.system(size: 25, weight: .light))
        .foregroundStyle(ReadingTheme.ink)
    }
}

private struct ExploreGem: Shape {
    func path(in rect: CGRect) -> Path {
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + rect.width * x, y: rect.minY + rect.height * y)
        }
        var path = Path()
        path.move(to: point(0.04, 0.32))
        [point(0.23, 0.08), point(0.77, 0.08), point(0.96, 0.32), point(0.5, 0.94)].forEach { path.addLine(to: $0) }
        path.closeSubpath()
        path.move(to: point(0.04, 0.32)); path.addLine(to: point(0.96, 0.32))
        path.move(to: point(0.37, 0.08)); path.addLine(to: point(0.29, 0.32)); path.addLine(to: point(0.5, 0.94))
        path.move(to: point(0.63, 0.08)); path.addLine(to: point(0.71, 0.32)); path.addLine(to: point(0.5, 0.94))
        return path
    }
}

private struct ExploreStackIcon: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for row in 0..<3 {
            let y = rect.minY + rect.height * (0.12 + CGFloat(row) * 0.25)
            let spine = CGRect(x: rect.minX + rect.width * 0.1, y: y,
                               width: rect.width * 0.78, height: rect.height * 0.23)
            path.addRoundedRect(in: spine, cornerSize: CGSize(width: rect.width * 0.1, height: rect.height * 0.1))
            path.move(to: CGPoint(x: spine.maxX - rect.width * 0.14, y: spine.minY))
            path.addQuadCurve(to: CGPoint(x: spine.maxX - rect.width * 0.14, y: spine.maxY),
                              control: CGPoint(x: spine.maxX, y: spine.midY))
        }
        return path
    }
}

private struct ExploreHeaderWave: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.width * 0.23, y: rect.height))
        path.addCurve(to: CGPoint(x: rect.width, y: rect.height * 0.65),
                      control1: CGPoint(x: rect.width * 0.73, y: -rect.height * 0.35),
                      control2: CGPoint(x: rect.width * 0.72, y: rect.height * 0.17))
        path.addLine(to: CGPoint(x: rect.width, y: rect.height))
        path.closeSubpath()
        return path
    }
}

private struct ExploreSourceView: View {
    @StateObject private var model: ExploreSourceViewModel
    @ScaledMetric(relativeTo: .subheadline) private var controlWidth: CGFloat = 132
    @State private var showsSourceLogin = false
    @State private var websitePage: WebsitePage?
    @State private var lastPixivPage: URL?
    @State private var scrollBar = DraggableScrollBarModel()

    init(source: BookSource) {
        _model = StateObject(wrappedValue: ExploreSourceViewModel(
            source: source,
            demoBooks: ProcessInfo.processInfo.arguments.contains("-uiDemo") ? DemoContent.exploreBooks : nil
        ))
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            LazyVStack(spacing: 0) {
                if model.hasKindMenu {
                    if let selected = model.selectedKind {
                        Button { model.showKindMenu() } label: {
                            Label(model.displayName(for: selected), systemImage: "square.grid.2x2")
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        }
                        .accessibilityHint("选择其他发现分类")
                    }
                } else if model.kinds.count > 1 { kindPicker }
                content
                if model.isLoadingMore { ProgressView("继续加载…").padding(.vertical, 12) }
                if let error = model.paginationError {
                    VStack(spacing: 8) {
                        Text(error).font(.caption).foregroundStyle(.secondary)
                        Button("重试加载下一页") { model.retryNextPage() }
                    }
                    .padding(.vertical, 12)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .readingScrollBarResolver(scrollBar)
        }
        .readingDraggableScrollBar(scrollBar)
        .background(ReadingTheme.canvas)
        .overlay(alignment: .bottom) {
            if let message = model.toastMessage {
                Text(message)
                    .font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                    .foregroundStyle(ReadingTheme.onAccent)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(ReadingTheme.emphasisSurface, in: RoundedRectangle(cornerRadius: 18))
                    .padding(20)
                    .allowsHitTesting(false)
                    .task(id: message) {
                        UIAccessibility.post(notification: .announcement, argument: message)
                        do { try await Task.sleep(nanoseconds: 2_500_000_000) } catch { return }
                        model.toastMessage = nil
                    }
            }
        }
        .navigationTitle(model.source.bookSourceName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if model.isPerformingAction {
                    ProgressView()
                        .frame(width: 40, height: 40)
                        .accessibilityLabel("正在执行发现操作")
                } else {
                    Button { Task { await model.reload() } } label: {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(ReadingTheme.accent)
                            .frame(width: 40, height: 40)
                            .background(ReadingTheme.accentSoft, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("刷新")
                    .accessibilityIdentifier("exploreSource.refresh")
                    .disabled(model.state == .loading)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if let pixiv = model.pixivWebsite {
                    Menu {
                        Button("常规排行榜") { openWebsite(pixiv.publicRanking) }
                        Button("登录 Pixiv") { websitePage = WebsitePage(url: pixiv.login(returningTo: lastPixivPage)) }
                    } label: {
                        Label("Pixiv 账户与榜单", systemImage: "ellipsis.circle")
                    }
                    .accessibilityLabel("Pixiv 账户与榜单")
                } else if model.source.offersLogin {
                    Button { showsSourceLogin = true } label: {
                        Label("书源登录", systemImage: "person.crop.circle")
                    }
                }
            }
        }
        .readingNavigationDestination(isPresented: $showsSourceLogin) {
            SourceLoginView(source: model.source)
        }
        .sheet(item: $websitePage) { page in
            ReadingWebBrowser(url: page.url, close: { websitePage = nil }).ignoresSafeArea()
        }
        .onReceive(NotificationCenter.default.publisher(for: .sourceLoginUpdated)) { event in
            if event.object as? String == model.source.id { Task { await model.reload() } }
        }
        .task { await model.load() }
        .refreshable { await model.reload() }
    }

    private var kindPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(indexed(model.kinds), id: \.id) { _, kind in
                    let selected = model.selectedKind?.id == kind.id
                    Button { Task { await model.select(kind: kind) } } label: {
                        Text(model.displayName(for: kind))
                            .font(.subheadline.weight(selected ? .semibold : .medium))
                            .foregroundStyle(selected ? ReadingTheme.onAccent : ReadingTheme.ink)
                            .lineLimit(1)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 36)
                            .background(selected ? ReadingTheme.accentFill : ReadingTheme.groupedCanvas, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.vertical, 2)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .choosingKind:
            ForEach(Array(model.sections.enumerated()), id: \.offset) { _, section in
                menuSection(section)
            }
        case .idle:
            // 刷新被取消或异常回到 idle 时自动重试，避免永久停在「正在加载…」。
            ProgressView("正在加载…")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 80)
                .task { await model.load() }
        case .loading:
            ProgressView("正在加载…")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 80)
        case .empty:
            ReadingUnavailableView(
                "暂无内容",
                systemImage: "books.vertical",
                description: Text("当前书源或分类暂时没有内容，可以点按刷新按钮重试。")
            )
            .padding(.vertical, 40)
        case .failed where model.books.isEmpty:
            ReadingUnavailableView(
                "加载失败",
                systemImage: "exclamationmark.triangle",
                description: Text(model.diagnostics.first?.message ?? "书源发现规则解析失败。")
            )
            .padding(.vertical, 40)
        default:
            ForEach(model.books) { book in
                NavigationLink {
                    BookDetailView(searchBook: book, source: model.source)
                } label: {
                    ExploreBookRow(book: book, source: model.source)
                }
                .buttonStyle(.plain)
                .onAppear { model.loadNextPageIfNeeded(current: book) }
            }
        }
    }

    private func indexed(_ kinds: [ExploreKind]) -> [(id: String, kind: ExploreKind)] {
        kinds.enumerated().map { ("\($0.offset):\($0.element.id)", $0.element) }
    }

    private func menuSection(_ section: ExploreSourceViewModel.KindSection) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let heading = section.heading {
                HStack(spacing: 8) {
                    Capsule()
                        .fill(ReadingTheme.accent)
                        .frame(width: 3, height: 15)
                    Text(model.displayName(for: heading))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ReadingTheme.ink)
                        .accessibilityAddTraits(.isHeader)
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(section.rows.enumerated()), id: \.offset) { index, row in
                    switch row {
                    case .input(let kind):
                        ExploreTextInput(model: model, kind: kind).id("\(index):\(kind.id)")
                    case .grid(let kinds):
                        let minWidth: CGFloat = kinds.allSatisfy { $0.controlKind == .url } ? 132 : max(controlWidth, 140)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: minWidth), spacing: 10)],
                                  alignment: .leading, spacing: 10) {
                            ForEach(indexed(kinds), id: \.id) { _, kind in
                                menuControl(for: kind)
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ReadingTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(ReadingTheme.separator, lineWidth: 0.5)
        }
        .padding(.bottom, 12)
        .disabled(model.isPerformingAction)
    }

    @ViewBuilder
    private func menuControl(for kind: ExploreKind) -> some View {
        let name = model.displayName(for: kind)
        let value = model.infoMap[kind.title] ?? ""
        switch kind.controlKind {
        case .url:
            Button(name) {
                if let url = model.pixivWebsite?.destination(for: kind) {
                    openWebsite(url)
                } else {
                    Task { await model.select(kind: kind) }
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(ReadingTheme.ink)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(ReadingTheme.groupedCanvas, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(ReadingTheme.separator, lineWidth: 0.5)
            }
            .buttonStyle(.plain)
        case .button:
            Button { Task { await model.triggerButton(kind) } } label: {
                Text(name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ReadingTheme.onAccent)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(ReadingTheme.accentFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
        case .toggle:
            Button { Task { await model.cycleToggle(kind) } } label: {
                HStack(spacing: 6) {
                    Text(value).fontWeight(.semibold)
                    Text(name).lineLimit(1)
                }
                .font(.subheadline)
                .foregroundStyle(ReadingTheme.ink)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(ReadingTheme.accentSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(kind.options.isEmpty)
            .accessibilityLabel(name)
            .accessibilityValue(value)
            .accessibilityHint("切换到下一项")
        case .select:
            Menu {
                ForEach(Array(kind.options.enumerated()), id: \.offset) { _, option in
                    Button { Task { await model.selectOption(for: kind, value: option) } } label: {
                        if option == value { Label(option, systemImage: "checkmark") }
                        else { Text(option) }
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Text(value).font(.subheadline.weight(.medium)).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.medium))
                }
                .foregroundStyle(ReadingTheme.ink)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(ReadingTheme.groupedCanvas, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(ReadingTheme.separator, lineWidth: 0.5)
                }
            }
            .disabled(kind.options.isEmpty)
        case .groupHeader, .text:
            EmptyView()
        }
    }

    private struct WebsitePage: Identifiable {
        let url: URL
        var id: URL { url }
    }

    private func openWebsite(_ url: URL) {
        lastPixivPage = url
        websitePage = WebsitePage(url: url)
    }
}

private extension ExploreSourceViewModel.KindSection {
    enum Row {
        case input(ExploreKind)
        case grid([ExploreKind])
    }

    // Text inputs need the full row on iOS 15, where grid cells cannot span columns.
    var rows: [Row] {
        var rows: [Row] = []
        var grid: [ExploreKind] = []
        for kind in kinds {
            if kind.controlKind == .text {
                if !grid.isEmpty { rows.append(.grid(grid)); grid = [] }
                rows.append(.input(kind))
            } else {
                grid.append(kind)
            }
        }
        if !grid.isEmpty { rows.append(.grid(grid)) }
        return rows
    }
}

private struct ExploreTextInput: View {
    @ObservedObject var model: ExploreSourceViewModel
    let kind: ExploreKind
    @State private var draft: String?
    @FocusState private var editing: Bool

    var body: some View {
        HStack(spacing: 10) {
            TextField(model.displayName(for: kind), text: Binding(
                get: { draft ?? model.infoMap[kind.title] ?? "" },
                set: { draft = $0 }
            ))
            .focused($editing)
            .textInputAutocapitalization(.never)
            .disableAutocorrection(true)
            .submitLabel(.done)
            .onSubmit(confirm)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(minHeight: 44)
            .background(ReadingTheme.groupedCanvas, in: RoundedRectangle(cornerRadius: 12))
            Button("确认", action: confirm)
                .readingProminentButtonStyle()
                .buttonBorderShape(.capsule)
                .fixedSize()
                .frame(minHeight: 44)
        }
        .padding(.vertical, 4)
    }

    private func confirm() {
        editing = false
        let value = draft ?? model.infoMap[kind.title] ?? ""
        Task {
            await model.submitText(for: kind, value: value)
            draft = nil
        }
    }
}

/// Searches the book source catalog (not books). Mirrors Android's explore
/// source search: find a source, then either open its discover page or search
/// books inside that source.
private struct ExploreSourceSearchView: View {
    @EnvironmentObject private var sourceLibrary: SourceLibraryModel
    @ObservedObject private var groupLocks = SourceGroupLockStore.shared
    @State private var query = ""
    @State private var presentedSource: BookSource?
    @State private var bookSearchSource: BookSource?
    @FocusState private var searchFocused: Bool
    @State private var scrollBar = DraggableScrollBarModel()

    private var results: [SourceCatalogIndex.Entry] {
        // 隐藏分组下的书源不出现在书源搜索结果中，解锁后才恢复。
        let all = sourceLibrary.catalogIndex.entries.filter { !groupLocks.isSourceLocked($0.id) }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            // Default order: explorable sources first, then the rest.
            return all.sorted { lhs, rhs in
                let l = lhs.enabledExplore && lhs.hasExploreURL
                let r = rhs.enabledExplore && rhs.hasExploreURL
                if l != r { return l && !r }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }
        return all.filter { entry in
            entry.name.localizedCaseInsensitiveContains(trimmed)
                || entry.url.localizedCaseInsensitiveContains(trimmed)
                || entry.groups.contains { $0.localizedCaseInsensitiveContains(trimmed) }
        }
    }

    var body: some View {
        let entries = results
        VStack(spacing: 0) {
            searchField
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 10)
            if entries.isEmpty {
                ReadingUnavailableView(
                    "没有匹配的书源",
                    systemImage: "magnifyingglass",
                    description: Text("试试书名源名称、域名或分组关键词。")
                )
                .padding(.top, 40)
                Spacer()
            } else {
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 8) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                            Button { open(entry) } label: {
                                SearchSourceRow(entry: entry, position: index)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 24)
                    .readingScrollBarResolver(scrollBar)
                }
                .readingDraggableScrollBar(scrollBar)
                .readingScrollDismissesKeyboard()
            }
        }
        .background(ReadingTheme.canvas.ignoresSafeArea())
        .navigationTitle("搜索书源")
        .navigationBarTitleDisplayMode(.inline)
        .readingNavigationDestination(isPresented: Binding(
            get: { presentedSource != nil },
            set: { if !$0 { presentedSource = nil } }
        )) {
            if let source = presentedSource { ExploreSourceView(source: source) }
        }
        .readingNavigationDestination(isPresented: Binding(
            get: { bookSearchSource != nil },
            set: { if !$0 { bookSearchSource = nil } }
        )) {
            if let source = bookSearchSource { SearchView(fixedSource: source) }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
            TextField("搜索书源名称、域名或分组", text: $query)
                .focused($searchFocused)
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
                .submitLabel(.search)
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 42)
        .background(ReadingTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(ReadingTheme.separator, lineWidth: 0.5)
        }
        .accessibilityIdentifier("explore.sourceSearchField")
    }

    private func open(_ entry: SourceCatalogIndex.Entry) {
        guard let source = sourceLibrary.source(id: entry.id) else { return }
        searchFocused = false
        if source.enabledExplore, source.exploreUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            presentedSource = source
        } else {
            bookSearchSource = source
        }
    }
}

private struct SearchSourceRow: View {
    let entry: SourceCatalogIndex.Entry
    let position: Int

    private var typeLabel: String {
        switch entry.bookSourceType {
        case 1: "听书"
        case 2: "漫画"
        case 3: "文件"
        case 4: "视频"
        default: "文本"
        }
    }
    private var canExplore: Bool { entry.enabledExplore && entry.hasExploreURL }

    var body: some View {
        HStack(spacing: 14) {
            ExploreSourceIcon(bookSourceType: entry.bookSourceType, position: position)
                .frame(width: 24, height: 24)
                .frame(width: 40, height: 40)
                .background {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(ReadingTheme.groupedCanvas.opacity(0.8))
                }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(typeLabel)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(ReadingTheme.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ReadingTheme.accentSoft, in: Capsule())
                    if canExplore {
                        Text("可发现")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(ReadingTheme.groupedCanvas, in: Capsule())
                    }
                    Text(entry.subtitle)
                        .font(.caption)
                        .foregroundStyle(ReadingTheme.ink.opacity(0.55))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: canExplore ? "chevron.right" : "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(ReadingTheme.ink.opacity(0.45))
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(ReadingTheme.surface)
                .shadow(color: .black.opacity(0.03), radius: 8, y: 4)
        }
        .contentShape(RoundedRectangle(cornerRadius: 16))
    }
}

private struct ExploreBookRow: View {
    let book: SearchBook
    let source: BookSource

    var body: some View {
        HStack(alignment: .top, spacing: 13) {
            BookCoverArtwork(title: book.name, author: book.author, remoteURL: book.coverURL, source: source, bookURL: book.bookURL, width: 52, height: 74)
            VStack(alignment: .leading, spacing: 6) {
                Text(book.name)
                    .font(.body.weight(.medium))
                    .foregroundStyle(ReadingTheme.ink)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    Text(book.author.isEmpty ? "未知作者" : book.author)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let wordCount = book.wordCountDisplay {
                        BookWordCountBadge(text: wordCount)
                    }
                }
                if let kind = book.kind, !kind.isEmpty {
                    Text(kind)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let intro = BookIntroContent.summary(book.intro) {
                    Text(intro)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .padding(.top, 4)
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) {
            Rectangle().fill(ReadingTheme.separator).frame(height: 0.5)
                .padding(.leading, 65)
        }
        .contentShape(Rectangle())
    }
}
