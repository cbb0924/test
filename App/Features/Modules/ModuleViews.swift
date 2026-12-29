import SwiftUI

// MARK: - Shared rows

private struct ModuleCardButton: View {
    let module: AppModule
    let isActive: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Image(systemName: module.icon)
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(isActive ? ReadingTheme.onAccent : ReadingTheme.accent)
                    .frame(width: 46, height: 46)
                    .background(isActive ? ReadingTheme.accentFill : ReadingTheme.groupedCanvas,
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(module.title)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.primary)
                        if isActive {
                            Text("当前")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(ReadingTheme.onAccent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(ReadingTheme.accentFill, in: Capsule())
                        }
                    }
                    Text(module.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Text(module.tabsDescription)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(ReadingTheme.ink.opacity(0.45))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: isActive ? "checkmark.circle.fill" : "chevron.right")
                    .font(.system(size: isActive ? 18 : 13, weight: .medium))
                    .foregroundStyle(isActive ? ReadingTheme.accent : ReadingTheme.ink.opacity(0.45))
            }
            .padding(14)
            .background {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(ReadingTheme.surface)
                    .shadow(color: .black.opacity(0.04), radius: 10, y: 5)
            }
            .overlay {
                if isActive {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(ReadingTheme.accent.opacity(0.35), lineWidth: 1)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(module.title)，\(module.subtitle)")
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
    }
}

// MARK: - Switcher

/// Module switcher reached from 我的 → 切换模块 in every module.
struct ModuleSwitcherView: View {
    @AppStorage(AppModule.storageKey) private var activeModuleRaw = AppModule.reader.rawValue
    @AppStorage(AppModule.restoreLastModuleKey) private var restoreLastModule = false

    private var current: AppModule {
        AppModule(rawValue: activeModuleRaw) ?? .reader
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle(isOn: $restoreLastModule) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("启动时恢复上次模块")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.primary)
                            Text(restoreLastModule
                                 ? "下次打开 App 会直接进入上次使用的模块。"
                                 : "已关闭：每次打开 App 都默认进入阅读 App。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .toggleStyle(SwitchToggleStyle(tint: ReadingTheme.toggleTint))
                    .accessibilityIdentifier("module.restoreLastOnLaunch")
                }
                .padding(14)
                .background {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(ReadingTheme.surface)
                        .shadow(color: .black.opacity(0.04), radius: 10, y: 5)
                }

                ForEach(AppModule.allCases) { module in
                    ModuleCardButton(module: module, isActive: module == current) {
                        AppModuleCoordinator.activate(module)
                    }
                    .accessibilityIdentifier("module.switch.\(module.rawValue)")
                }
                Label("切换模块会停止旧模块的朗读、听书/视频播放、后台下载与监听，不会增加额外耗电。", systemImage: "leaf")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.top, 6)
                    .padding(.horizontal, 4)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
        }
        .background(ReadingTheme.canvas.ignoresSafeArea())
        .navigationTitle("切换模块")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("module.switcher")
    }
}

// MARK: - Module home

private struct BrowserTarget: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
}

/// Home tab for the network module (`.browser`: address bar + quick sites) and
/// the extension app (`.cards`: configured web modules as cards).
private struct ModuleHomeView: View {
    enum Style { case browser, cards }
    let style: Style
    let module: AppModule
    var openConfig: () -> Void

    @EnvironmentObject private var store: WebModuleStore
    @State private var address = ""
    @State private var target: BrowserTarget?
    @State private var addressError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ReadingPageHeader(title: module == .extensionApp ? "拓展 App" : "网络模块",
                                  subtitle: module == .extensionApp ? "配置好的模块，一点即开" : "输入网址或点开已配置的站点") {
                    if style == .browser {
                        Button {
                            openConfig()
                        } label: {
                            ReadingToolbarIcon(systemName: "slider.horizontal.3")
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("配置")
                    }
                }
                if style == .browser { addressBar }
                content
            }
            .padding(.bottom, 28)
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
        }
        .background(ReadingTheme.canvas.ignoresSafeArea())
        .navigationBarHidden(true)
        .readingNavigationDestination(isPresented: Binding(
            get: { target != nil },
            set: { if !$0 { target = nil } }
        )) {
            if let target {
                WebModuleBrowserView(url: target.url, title: target.title)
            }
        }
    }

    private var addressBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "globe")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("输入网址，例如 example.com", text: $address)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    .submitLabel(.go)
                    .onSubmit(openAddress)
                    .accessibilityIdentifier("network.addressField")
                if !address.isEmpty {
                    Button {
                        address = ""
                        addressError = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空网址")
                }
                Button("前往", action: openAddress)
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(ReadingTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(ReadingTheme.separator, lineWidth: 0.5)
            }
            if let addressError {
                Text(addressError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 4)
            }
        }
        .padding(.horizontal, 20)
    }

    private func openAddress() {
        guard let url = WebModule.normalizedURL(address) else {
            addressError = "请输入有效的网址，例如 example.com"
            return
        }
        addressError = nil
        target = BrowserTarget(url: url, title: url.host ?? module.title)
    }

    @ViewBuilder
    private var content: some View {
        let modules = store.modules
        if modules.isEmpty {
            emptyState
        } else if style == .cards {
            VStack(alignment: .leading, spacing: 12) {
                sectionTitle("我的模块", count: modules.count)
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)], spacing: 14) {
                    ForEach(modules) { module in moduleCard(module) }
                }
            }
            .padding(.horizontal, 20)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle("快捷访问", count: modules.count)
                VStack(spacing: 8) {
                    ForEach(modules) { module in
                        Button { openModule(module) } label: { shortcutRow(module) }
                            .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 20)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 0) {
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 42, weight: .light))
                .foregroundStyle(ReadingTheme.ink.opacity(0.55))
                .frame(width: 96, height: 96)
                .background(ReadingTheme.groupedCanvas, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                .accessibilityHidden(true)
            Text("还没有配置模块")
                .font(.title3.bold())
                .padding(.top, 18)
            Text("在「配置」页添加名称和网址，首页就会显示对应模块，点击即可打开移动网页。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 8)
                .padding(.horizontal, 28)
            Button {
                openConfig()
            } label: {
                Label("去配置", systemImage: "plus")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ReadingTheme.onAccent)
                    .padding(.horizontal, 22)
                    .frame(height: 42)
                    .background(ReadingTheme.accentFill, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 22)
            .accessibilityIdentifier("module.goConfig")
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 40)
    }

    private func sectionTitle(_ title: String, count: Int) -> some View {
        HStack(spacing: 8) {
            Capsule().fill(ReadingTheme.ink).frame(width: 4, height: 16)
            Text(title).font(.headline)
            Spacer()
            Text("\(count) 个").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func moduleCard(_ module: WebModule) -> some View {
        Button { openModule(module) } label: {
            VStack(alignment: .leading, spacing: 12) {
                Image(systemName: module.iconName)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(ReadingTheme.accent)
                    .frame(width: 42, height: 42)
                    .background(ReadingTheme.groupedCanvas, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(module.name)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(module.host)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 108, alignment: .leading)
            .padding(14)
            .background {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(ReadingTheme.surface)
                    .shadow(color: .black.opacity(0.04), radius: 10, y: 5)
            }
            .contentShape(RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("打开\(module.name)")
    }

    private func shortcutRow(_ module: WebModule) -> some View {
        HStack(spacing: 12) {
            Image(systemName: module.iconName)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(ReadingTheme.accent)
                .frame(width: 40, height: 40)
                .background(ReadingTheme.groupedCanvas, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(module.name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                Text(module.host).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(ReadingTheme.ink.opacity(0.45))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(ReadingTheme.surface)
                .shadow(color: .black.opacity(0.03), radius: 8, y: 4)
        }
        .contentShape(RoundedRectangle(cornerRadius: 16))
    }

    private func openModule(_ module: WebModule) {
        guard let url = module.url else { return }
        target = BrowserTarget(url: url, title: module.name)
    }
}

// MARK: - Config tab

/// 配置 tab: add, edit, delete and reorder website modules.
struct ModuleConfigView: View {
    @EnvironmentObject private var store: WebModuleStore
    @State private var showsNewEditor = false
    @State private var editingModule: WebModule?

    var body: some View {
        List {
            if store.modules.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("还没有模块")
                            .font(.headline)
                        Text("添加一个名称和网址，首页就会显示这个模块，点击后以移动网页打开。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                }
            } else {
                Section {
                    ForEach(store.modules) { module in
                        Button {
                            editingModule = module
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: module.iconName)
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(ReadingTheme.accent)
                                    .frame(width: 38, height: 38)
                                    .background(ReadingTheme.groupedCanvas, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(module.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(module.urlString)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .onDelete { offsets in store.remove(at: offsets) }
                    .onMove { source, destination in store.move(from: source, to: destination) }
                } header: {
                    Text("已配置模块（\(store.modules.count)）")
                } footer: {
                    Text("左滑删除，点击可编辑；点右上角「编辑」可拖动排序。")
                }
            }
            Section {
                Button {
                    showsNewEditor = true
                } label: {
                    Label("添加模块", systemImage: "plus.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ReadingTheme.accent)
                }
                .accessibilityIdentifier("module.add")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("配置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if !store.modules.isEmpty {
                    EditButton()
                }
            }
        }
        .sheet(isPresented: $showsNewEditor) {
            WebModuleEditorView()
                .environmentObject(store)
        }
        .sheet(item: $editingModule) { module in
            WebModuleEditorView(module: module)
                .environmentObject(store)
        }
    }
}

// MARK: - My tab

/// 我的 tab for the network module and extension app.
struct ModuleProfileView: View {
    let module: AppModule
    @EnvironmentObject private var store: WebModuleStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 16) {
                    Image(systemName: module.icon)
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(ReadingTheme.onAccent)
                        .frame(width: 58, height: 58)
                        .background(ReadingTheme.accentFill, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(module.title).font(.title3.bold())
                        Text(module.subtitle).font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(16)
                .background(ReadingTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))

                VStack(spacing: 0) {
                    NavigationLink {
                        ModuleSwitcherView()
                    } label: {
                        profileRow("切换模块", icon: "square.stack.3d.up", value: module.title)
                    }
                    .buttonStyle(.plain)
                    Divider().padding(.leading, 56)
                    profileRow("已配置模块", icon: "square.grid.2x2", value: "\(store.modules.count) 个")
                    Divider().padding(.leading, 56)
                    profileRow("底部页签", icon: "rectangle.bottomthird.inset.filled", value: module.tabsDescription)
                    if module != .reader {
                        Divider().padding(.leading, 56)
                        Button {
                            AppModuleCoordinator.activate(.reader)
                        } label: {
                            profileRow("返回阅读 App", icon: "books.vertical", value: nil)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("module.returnReader")
                    }
                }
                .background(ReadingTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))

                Text("不同模块相互独立：切换模块后旧模块的朗读、播放等任务会停止，不会影响其他模块的数据。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
        }
        .background(ReadingTheme.canvas.ignoresSafeArea())
        .navigationTitle("我的")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func profileRow(_ title: String, icon: String, value: String?) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(ReadingTheme.accent)
                .frame(width: 28)
            Text(title).font(.body).foregroundStyle(.primary)
            Spacer(minLength: 8)
            if let value {
                Text(value)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Image(systemName: "chevron.right")
                .font(.caption.weight(.medium))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 50)
        .contentShape(Rectangle())
    }
}

// MARK: - Root module views

/// 拓展 App：底部页签 首页 / 配置 / 我的；首页以卡片展示配置的模块。
struct ExtensionAppView: View {
    private enum Tab: Hashable { case home, config, profile }
    @State private var tab: Tab = .home
    @StateObject private var store = WebModuleStore(module: .extensionApp)

    var body: some View {
        TabView(selection: $tab) {
            ReadingNavigationStack {
                ModuleHomeView(style: .cards, module: .extensionApp) { tab = .config }
            }
            .tabItem { Label("首页", systemImage: tab == .home ? "house.fill" : "house").environment(\.symbolVariants, .none) }
            .tag(Tab.home)

            ReadingNavigationStack { ModuleConfigView() }
                .tabItem { Label("配置", systemImage: "slider.horizontal.3").environment(\.symbolVariants, .none) }
                .tag(Tab.config)

            ReadingNavigationStack { ModuleProfileView(module: .extensionApp) }
                .tabItem { Label("我的", systemImage: tab == .profile ? "person.fill" : "person").environment(\.symbolVariants, .none) }
                .tag(Tab.profile)
        }
        .environmentObject(store)
        .readingTabBarBackground()
        .tint(ReadingTheme.accent)
    }
}

/// 网络模块：底部页签 首页 / 配置 / 我的；首页是地址栏 + 已配置站点快捷入口。
struct NetworkModuleView: View {
    private enum Tab: Hashable { case home, config, profile }
    @State private var tab: Tab = .home
    @StateObject private var store = WebModuleStore(module: .network)

    var body: some View {
        TabView(selection: $tab) {
            ReadingNavigationStack {
                ModuleHomeView(style: .browser, module: .network) { tab = .config }
            }
            .tabItem { Label("首页", systemImage: tab == .home ? "globe" : "globe").environment(\.symbolVariants, .none) }
            .tag(Tab.home)

            ReadingNavigationStack { ModuleConfigView() }
                .tabItem { Label("配置", systemImage: "slider.horizontal.3").environment(\.symbolVariants, .none) }
                .tag(Tab.config)

            ReadingNavigationStack { ModuleProfileView(module: .network) }
                .tabItem { Label("我的", systemImage: tab == .profile ? "person.fill" : "person").environment(\.symbolVariants, .none) }
                .tag(Tab.profile)
        }
        .environmentObject(store)
        .readingTabBarBackground()
        .tint(ReadingTheme.accent)
    }
}
