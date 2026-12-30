import Darwin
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


// MARK: - App-wide side inspector

enum SidebarPreferences {
    static let enabledKey = "appSidebar.enabled"
    static let showNetworkKey = "appSidebar.showNetwork"
    static let showCPUKey = "appSidebar.showCPU"
    static let showMemoryKey = "appSidebar.showMemory"
    static let showMediaKey = "appSidebar.showMedia"
    static let sideKey = "appSidebar.side"
    static let verticalKey = "appSidebar.vertical"
    static let defaultVertical = 0.42
}

enum SidebarAnchorSide: String {
    case left
    case right
}

/// 应用级模型注册表：侧边栏挂在独立浮层窗口里，需要手动注入主界面使用的模型实例。
@MainActor
final class AppSidebarEnvironment {
    static let shared = AppSidebarEnvironment()
    weak var library: BookLibraryModel?
    weak var sourceLibrary: SourceLibraryModel?
    weak var replaceRules: ReplaceRuleLibraryModel?
    private init() {}
}

/// 侧边栏浮层窗口的触控命中区域：只有把手和展开的面板接收触摸，其余位置穿透给主窗口。
/// 由侧边栏视图在布局与手势回调中同步写入，避免拖拽后命中区域滞后导致把手和面板无法交互。
@MainActor
final class SidebarHitRegions {
    static let shared = SidebarHitRegions()
    private(set) var rects: [CGRect] = []
    private init() {}

    func update(enabled: Bool, handle: CGRect, panel: CGRect?) {
        rects = enabled ? [handle] + (panel.map { [$0] } ?? []) : []
    }

    func contains(_ point: CGPoint) -> Bool {
        rects.contains { $0.contains(point) }
    }
}

/// 侧边栏「返回上一级」：优先让最上层页面里的导航栈回退，否则关闭最上层的模态页面。
@MainActor
enum SidebarNavigationBack {
    static func goBack() {
        guard let window = mainWindow(), let root = window.rootViewController else { return }
        var top = root
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        if let nav = poppableNavigation(in: top), let stack = nav.viewIfLoaded, stack.window != nil,
           nav.viewControllers.count > 1 {
            nav.popViewController(animated: true)
            return
        }
        if top !== root {
            top.dismiss(animated: true)
            return
        }
        if let nav = poppableNavigation(in: root), let stack = nav.viewIfLoaded, stack.window != nil,
           nav.viewControllers.count > 1 {
            nav.popViewController(animated: true)
        }
    }

    private static func mainWindow() -> UIWindow? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .filter { !($0 is SidebarOverlayWindow) }
        return windows.first(where: \.isKeyWindow)
            ?? windows.first(where: { $0.windowLevel == .normal })
            ?? windows.first
    }

    private static func poppableNavigation(in controller: UIViewController) -> UINavigationController? {
        if let nav = controller as? UINavigationController, nav.viewControllers.count > 1 { return nav }
        if let nav = controller.navigationController, nav.viewControllers.count > 1 { return nav }
        for child in controller.children {
            if let found = poppableNavigation(in: child) { return found }
        }
        return nil
    }
}

/// 独立浮层窗口：让侧边栏能显示在全屏阅读、音乐、视频等模态页面之上；除把手和面板外不拦截触摸。
final class SidebarOverlayWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if let root = rootViewController, root.presentedViewController != nil {
            return super.hitTest(point, with: event)
        }
        guard SidebarHitRegions.shared.contains(point) else { return nil }
        return super.hitTest(point, with: event)
    }
}

@MainActor
final class SidebarOverlayInstaller {
    static let shared = SidebarOverlayInstaller()
    private var window: SidebarOverlayWindow?
    private var hosted: UIViewController?

    func install(in scene: UIWindowScene) {
        if let window, window.windowScene === scene { return }
        let controller = UIHostingController(rootView: SidebarOverlayRootView())
        controller.view.backgroundColor = .clear
        controller.view.isOpaque = false
        let overlay = SidebarOverlayWindow(windowScene: scene)
        overlay.backgroundColor = .clear
        overlay.isOpaque = false
        overlay.rootViewController = controller
        overlay.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 1)
        overlay.isHidden = false
        window = overlay
        hosted = controller
    }
}

private struct SidebarOverlayRootView: View {
    @AppStorage("themeMode") private var themeMode = "0"

    private var preferredScheme: ColorScheme? {
        switch themeMode {
        case "2": .dark
        case "1", "3": .light
        default: nil
        }
    }

    var body: some View {
        ZStack(alignment: .top) {
            Group {
                if let library = AppSidebarEnvironment.shared.library,
                   let sourceLibrary = AppSidebarEnvironment.shared.sourceLibrary,
                   let replaceRules = AppSidebarEnvironment.shared.replaceRules {
                    AppSidebarHost()
                        .environmentObject(library)
                        .environmentObject(sourceLibrary)
                        .environmentObject(replaceRules)
                } else {
                    Color.clear
                }
            }
            CacheStatusOverlayView()
        }
        .preferredColorScheme(preferredScheme)
    }
}

/// 在根视图出现时安装全局侧边栏浮层窗口。
struct SidebarOverlayInstallerView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> InstallerController { InstallerController() }

    func updateUIViewController(_ uiViewController: InstallerController, context: Context) {}

    final class InstallerController: UIViewController {
        private var installed = false

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            install()
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            install()
        }

        private func install() {
            guard !installed, let scene = view.window?.windowScene else { return }
            installed = true
            SidebarOverlayInstaller.shared.install(in: scene)
        }
    }
}

/// 实时采样网速、CPU 与内存；只在侧边面板展开期间运行，面板关闭即停止采样。
@MainActor
final class SidebarMetricsModel: ObservableObject {
    @Published private(set) var downloadText = "0 B/s"
    @Published private(set) var uploadText = "0 B/s"
    @Published private(set) var cpuText = "0%"
    @Published private(set) var memoryText = "--"
    @Published private(set) var memoryDetail = "常驻内存"

    private var previousNetwork: (rx: UInt64, tx: UInt64, date: Date)?
    private var previousCPU: (total: Double, idle: Double)?

    func run() async {
        previousNetwork = nil
        previousCPU = nil
        while !Task.isCancelled {
            sample()
            do {
                // 低频采样（3 秒一次），且仅侧边面板展开时运行，关闭面板立即停止，降低耗电。
                try await Task.sleep(nanoseconds: 3_000_000_000)
            } catch {
                return
            }
        }
    }

    private func sample() {
        let defaults = UserDefaults.standard
        if (defaults.object(forKey: SidebarPreferences.showNetworkKey) as? Bool) ?? true {
            sampleNetwork()
        }
        if (defaults.object(forKey: SidebarPreferences.showCPUKey) as? Bool) ?? true {
            sampleCPU()
        }
        if (defaults.object(forKey: SidebarPreferences.showMemoryKey) as? Bool) ?? true {
            sampleMemory()
        }
    }

    private func sampleNetwork() {
        guard let current = Self.readNetworkBytes() else { return }
        let now = Date()
        if let previous = previousNetwork {
            let elapsed = max(now.timeIntervalSince(previous.date), 0.2)
            let rx = current.rx >= previous.rx ? Double(current.rx - previous.rx) / elapsed : 0
            let tx = current.tx >= previous.tx ? Double(current.tx - previous.tx) / elapsed : 0
            downloadText = Self.formatRate(rx)
            uploadText = Self.formatRate(tx)
        }
        previousNetwork = (current.rx, current.tx, now)
    }

    private func sampleCPU() {
        guard let current = Self.readCPUTicks() else { return }
        if let previous = previousCPU, current.total > previous.total {
            let total = current.total - previous.total
            let idle = current.idle - previous.idle
            let usage = max(0, min(1, (total - idle) / total))
            cpuText = String(format: "%.0f%%", usage * 100)
        } else if current.total > 0 {
            let usage = max(0, min(1, (current.total - current.idle) / current.total))
            cpuText = String(format: "%.0f%%", usage * 100)
        }
        previousCPU = current
    }

    private func sampleMemory() {
        guard let bytes = Self.readMemoryBytes() else { return }
        let mb = Double(bytes) / 1_048_576
        memoryText = mb >= 1_024 ? String(format: "%.2f GB", mb / 1_024) : String(format: "%.0f MB", mb)
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        if total > 0 {
            memoryDetail = String(format: "占系统 %.1f%%", Double(bytes) / total * 100)
        }
    }

    private static func formatRate(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond < 1_024 { return String(format: "%.0f B/s", bytesPerSecond) }
        if bytesPerSecond < 1_048_576 { return String(format: "%.1f KB/s", bytesPerSecond / 1_024) }
        return String(format: "%.1f MB/s", bytesPerSecond / 1_048_576)
    }

    private static func readNetworkBytes() -> (rx: UInt64, tx: UInt64)? {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let first = addresses else { return nil }
        defer { freeifaddrs(addresses) }
        var rx: UInt64 = 0
        var tx: UInt64 = 0
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            let interface = current.pointee
            if let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_LINK),
               let dataPointer = interface.ifa_data {
                let name = String(cString: interface.ifa_name)
                if name != "lo0" {
                    let data = dataPointer.assumingMemoryBound(to: if_data.self).pointee
                    rx &+= UInt64(data.ifi_ibytes)
                    tx &+= UInt64(data.ifi_obytes)
                }
            }
            pointer = interface.ifa_next
        }
        return (rx, tx)
    }

    private static func readCPUTicks() -> (total: Double, idle: Double)? {
        var cpuInfo: processor_info_array_t?
        var numCpuInfo: mach_msg_type_number_t = 0
        var numCPUs: natural_t = 0
        let result = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &numCPUs, &cpuInfo, &numCpuInfo)
        guard result == KERN_SUCCESS, let info = cpuInfo else { return nil }
        defer {
            let size = vm_size_t(numCpuInfo) * vm_size_t(MemoryLayout<integer_t>.stride)
            _ = vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), size)
        }
        let stride = Int(CPU_STATE_MAX)
        var total: Double = 0
        var idle: Double = 0
        for cpu in 0..<Int(numCPUs) {
            let base = cpu * stride
            let user = Double(info[base + Int(CPU_STATE_USER)])
            let system = Double(info[base + Int(CPU_STATE_SYSTEM)])
            let nice = Double(info[base + Int(CPU_STATE_NICE)])
            let idleTicks = Double(info[base + Int(CPU_STATE_IDLE)])
            total += user + system + nice + idleTicks
            idle += idleTicks
        }
        return (total, idle)
    }

    private static func readMemoryBytes() -> UInt64? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return UInt64(info.resident_size)
    }
}

/// 挂在各模块根视图上的侧边功能栏：小把手贴边停放，拖动可换边并自动吸附最近一侧。
struct AppSidebarHost: View {
    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var sourceLibrary: SourceLibraryModel
    @EnvironmentObject private var replaceRules: ReplaceRuleLibraryModel
    @ObservedObject private var mediaHub = BackgroundMediaHub.shared
    @ObservedObject private var listening = ListeningSessionManager.shared
    @AppStorage(SidebarPreferences.enabledKey) private var enabled = true
    @AppStorage(SidebarPreferences.sideKey) private var sideRaw = SidebarAnchorSide.left.rawValue
    @AppStorage(SidebarPreferences.verticalKey) private var vertical = SidebarPreferences.defaultVertical
    @AppStorage(AppModule.storageKey) private var activeModuleRaw = AppModule.reader.rawValue
    @StateObject private var metrics = SidebarMetricsModel()
    @State private var isOpen = false
    @State private var isDragging = false
    @State private var dragTranslation: CGSize = .zero
    @State private var showsSettings = false

    private let handleWidth: CGFloat = 22
    private let handleHeight: CGFloat = 56

    private var module: AppModule { AppModule(rawValue: activeModuleRaw) ?? .reader }
    private var side: SidebarAnchorSide { SidebarAnchorSide(rawValue: sideRaw) ?? .left }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let safe = proxy.safeAreaInsets
            let top = safe.top + 14
            let bottom = max(top + 120, size.height - safe.bottom - 92)
            let track = max(bottom - top - handleHeight, 1)
            let baseY = top + track * CGFloat(min(max(vertical, 0), 1)) + handleHeight / 2
            let clampedY = min(max(baseY + (isDragging ? dragTranslation.height : 0), top + handleHeight / 2),
                              max(top + handleHeight / 2, bottom - handleHeight / 2))
            let baseX = side == .left ? 4 + handleWidth / 2 : size.width - 4 - handleWidth / 2
            let clampedX = min(max(baseX + (isDragging ? dragTranslation.width : 0), handleWidth / 2 + 2),
                               size.width - handleWidth / 2 - 2)
            let panelWidth = min(292, max(238, size.width * 0.76))
            let panelHeight = min(max(size.height * 0.62, 380), min(540, bottom - top + 44))
            let panelY = min(max(clampedY, top + panelHeight / 2 - 16),
                             max(top + panelHeight / 2 - 16, bottom - panelHeight / 2 + 16))
            let panelX = side == .left ? 8 + panelWidth / 2 : size.width - 8 - panelWidth / 2
            let edge: Edge = side == .left ? .leading : .trailing
            let globalFrame = proxy.frame(in: .global)
            let handleRegion = CGRect(x: globalFrame.minX + clampedX - handleWidth / 2 - 8,
                                      y: globalFrame.minY + clampedY - handleHeight / 2 - 8,
                                      width: handleWidth + 16, height: handleHeight + 16)
            let panelRegion = CGRect(x: globalFrame.minX + panelX - panelWidth / 2,
                                     y: globalFrame.minY + panelY - panelHeight / 2,
                                     width: panelWidth, height: panelHeight)
            let isEnabled = enabled
            // 每次布局直接同步命中区域，不再依赖 onChange 异步回写。
            let _ = SidebarHitRegions.shared.update(
                enabled: isEnabled, handle: handleRegion, panel: isOpen ? panelRegion : nil
            )
            // 手势结束时立即按最终位置同步区域，保证松手后可以继续点击与拖动。
            let syncRegions: (SidebarAnchorSide, Double, Bool) -> Void = { newSide, newVertical, newOpen in
                let baseX = newSide == .left ? 4 + handleWidth / 2 : size.width - 4 - handleWidth / 2
                let baseY = top + track * CGFloat(min(max(newVertical, 0), 1)) + handleHeight / 2
                let handle = CGRect(x: globalFrame.minX + baseX - handleWidth / 2 - 8,
                                    y: globalFrame.minY + baseY - handleHeight / 2 - 8,
                                    width: handleWidth + 16, height: handleHeight + 16)
                var panel: CGRect?
                if newOpen {
                    let pY = min(max(baseY, top + panelHeight / 2 - 16),
                                 max(top + panelHeight / 2 - 16, bottom - panelHeight / 2 + 16))
                    let pX = newSide == .left ? 8 + panelWidth / 2 : size.width - 8 - panelWidth / 2
                    panel = CGRect(x: globalFrame.minX + pX - panelWidth / 2,
                                   y: globalFrame.minY + pY - panelHeight / 2,
                                   width: panelWidth, height: panelHeight)
                }
                SidebarHitRegions.shared.update(enabled: isEnabled, handle: handle, panel: panel)
            }

            ZStack {
                if enabled {
                    if isOpen {
                        AppSidebarPanel(
                            module: module,
                            side: side,
                            metrics: metrics,
                            onClose: { withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) { isOpen = false } },
                            onBack: {
                                withAnimation(.easeOut(duration: 0.18)) { isOpen = false }
                                SidebarNavigationBack.goBack()
                            },
                            onOpenAudio: {
                                withAnimation(.easeOut(duration: 0.18)) { isOpen = false }
                                BackgroundMediaHub.shared.requestReopenAudio()
                            },
                            onOpenSpeech: {
                                withAnimation(.easeOut(duration: 0.18)) { isOpen = false }
                                ListeningSessionManager.shared.requestReopenReader()
                            },
                            onOpenSettings: { showsSettings = true }
                        )
                        .frame(width: panelWidth, height: panelHeight)
                        .position(x: panelX, y: panelY)
                        .transition(.move(edge: edge).combined(with: .opacity))
                        .zIndex(1)
                    }
                    SidebarHandleView(
                        side: side,
                        isOpen: isOpen,
                        hasMusic: mediaHub.audioSession != nil && !mediaHub.audioAttached,
                        hasSpeech: listening.session != nil && (listening.isSpeaking || listening.isPaused),
                        isDragging: isDragging
                    )
                    // 扩大把手的手势热区到与浮层命中区域一致，贴近边缘点击也能拖动。
                    .padding(8)
                    .contentShape(Rectangle())
                    .gesture(handleGesture(size: size, top: top, bottom: bottom, track: track, syncRegions: syncRegions))
                    .position(x: clampedX, y: clampedY)
                    .zIndex(2)
                    .accessibilityIdentifier("sidebar.handle")
                }
            }
        }
        .onChange(of: activeModuleRaw) { _ in isOpen = false }
        .onChange(of: enabled) { value in if !value { isOpen = false } }
        .sheet(isPresented: $showsSettings) {
            ReadingNavigationStack { SidebarSettingsView() }
        }
    }

    private func handleGesture(
        size: CGSize, top: CGFloat, bottom: CGFloat, track: CGFloat,
        syncRegions: @escaping (SidebarAnchorSide, Double, Bool) -> Void
    ) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if !isDragging {
                    let moved = abs(value.translation.width) + abs(value.translation.height)
                    guard moved > 2 else { return }
                    isDragging = true
                }
                dragTranslation = value.translation
            }
            .onEnded { value in
                let translation = value.translation
                if abs(translation.width) < 8, abs(translation.height) < 8 {
                    let nextOpen = !isOpen
                    isDragging = false
                    dragTranslation = .zero
                    syncRegions(side, vertical, nextOpen)
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) { isOpen = nextOpen }
                    return
                }
                let startSide = side
                let startX = startSide == .left ? 4 + handleWidth / 2 : size.width - 4 - handleWidth / 2
                let finalX = startX + translation.width
                let newSide: SidebarAnchorSide = finalX < size.width / 2 ? .left : .right
                let startY = top + track * CGFloat(min(max(vertical, 0), 1)) + handleHeight / 2
                let finalY = min(max(startY + translation.height, top + handleHeight / 2),
                                 max(top + handleHeight / 2, bottom - handleHeight / 2))
                let newVertical = min(max(Double((finalY - top - handleHeight / 2) / max(track, 1)), 0), 1)
                let inward = startSide == .left ? translation.width : -translation.width
                let shouldOpen = inward > 26 || newSide != startSide
                let nextOpen = shouldOpen || isOpen
                syncRegions(newSide, newVertical, nextOpen)
                withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                    sideRaw = newSide.rawValue
                    vertical = newVertical
                    dragTranslation = .zero
                    isDragging = false
                    if shouldOpen { isOpen = true }
                }
            }
    }
}

private struct SidebarHandleView: View {
    let side: SidebarAnchorSide
    let isOpen: Bool
    let hasMusic: Bool
    let hasSpeech: Bool
    let isDragging: Bool

    var body: some View {
        VStack(spacing: 4) {
            if hasMusic {
                Image(systemName: "music.note")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(ReadingTheme.accent)
            } else if hasSpeech {
                Image(systemName: "waveform")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(ReadingTheme.accent)
            } else {
                Image(systemName: isOpen ? (side == .left ? "chevron.left" : "chevron.right")
                                         : (side == .left ? "chevron.right" : "chevron.left"))
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(ReadingTheme.accent)
            }
            Capsule()
                .fill(ReadingTheme.accent.opacity(0.55))
                .frame(width: 3, height: 16)
        }
        .frame(width: 22, height: 56)
        .background {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(ReadingTheme.surface.opacity(0.78))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(ReadingTheme.accent.opacity(isDragging ? 0.55 : 0.26), lineWidth: 0.9)
                }
                .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
        }
        .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .scaleEffect(isDragging ? 1.08 : 1)
        .opacity(isDragging ? 1 : 0.92)
        .animation(.easeOut(duration: 0.16), value: isDragging)
        .accessibilityLabel("侧边功能栏")
    }
}

private struct AppSidebarPanel: View {
    let module: AppModule
    let side: SidebarAnchorSide
    @ObservedObject var metrics: SidebarMetricsModel
    let onClose: () -> Void
    let onBack: () -> Void
    let onOpenAudio: () -> Void
    let onOpenSpeech: () -> Void
    let onOpenSettings: () -> Void

    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var sourceLibrary: SourceLibraryModel
    @EnvironmentObject private var replaceRules: ReplaceRuleLibraryModel
    @ObservedObject private var mediaHub = BackgroundMediaHub.shared
    @ObservedObject private var listening = ListeningSessionManager.shared
    @ObservedObject private var groupLocks = SourceGroupLockStore.shared
    @AppStorage(SidebarPreferences.showNetworkKey) private var showNetwork = true
    @AppStorage(SidebarPreferences.showCPUKey) private var showCPU = true
    @AppStorage(SidebarPreferences.showMemoryKey) private var showMemory = true
    @AppStorage(SidebarPreferences.showMediaKey) private var showMedia = true

    private var hasMetrics: Bool { showNetwork || showCPU || showMemory }
    private var leadingPadding: CGFloat { side == .left ? 30 : 14 }
    private var trailingPadding: CGFloat { side == .left ? 14 : 30 }

    var body: some View {
        VStack(spacing: 0) {
            // 顶部：模块名称与关闭按钮固定不滚动
            header
                .padding(.leading, leadingPadding)
                .padding(.trailing, trailingPadding)
                .padding(.top, 14)
                .padding(.bottom, 10)
            Divider()
                .opacity(0.35)
                .padding(.leading, leadingPadding)
                .padding(.trailing, trailingPadding)
            // 中间：实时状态、当前模块、媒体快捷控制可滚动
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    if hasMetrics {
                        metricsSection
                    }
                    moduleSection
                    lockSection
                    if module == .reader, showMedia {
                        SidebarMediaSection(
                            mediaHub: mediaHub,
                            listening: listening,
                            onOpenAudio: onOpenAudio,
                            onOpenSpeech: onOpenSpeech
                        )
                    }
                }
                .padding(.leading, leadingPadding)
                .padding(.trailing, trailingPadding)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: .infinity)
            Divider()
                .opacity(0.35)
                .padding(.leading, leadingPadding)
                .padding(.trailing, trailingPadding)
            // 底部：返回上一级、侧边栏设置与收起固定不滚动
            footer
                .padding(.leading, leadingPadding)
                .padding(.trailing, trailingPadding)
                .padding(.top, 10)
                .padding(.bottom, 12)
        }
        .background {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(ReadingTheme.surface.opacity(0.82))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(ReadingTheme.accent.opacity(0.18), lineWidth: 0.9)
                }
                .shadow(color: .black.opacity(0.18), radius: 20, y: 10)
        }
        .task { await metrics.run() }
        .accessibilityIdentifier("sidebar.panel")
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: module.icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(ReadingTheme.onAccent)
                .frame(width: 32, height: 32)
                .background(ReadingTheme.accentFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(module.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ReadingTheme.ink)
                    .lineLimit(1)
                Text("侧边功能栏")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 30)
                    .background(ReadingTheme.ink.opacity(0.06), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭侧边栏")
        }
    }

    private var metricsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("实时状态", icon: "waveform.path.ecg")
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                if showNetwork {
                    metricCard(title: "实时网速", value: metrics.downloadText,
                               detail: "↑ \(metrics.uploadText)", icon: "arrow.up.arrow.down")
                }
                if showCPU {
                    metricCard(title: "资源占比", value: metrics.cpuText, detail: "CPU 占用", icon: "cpu")
                }
                if showMemory {
                    metricCard(title: "内存消耗", value: metrics.memoryText, detail: metrics.memoryDetail, icon: "memorychip")
                }
            }
        }
    }

    private func metricCard(title: String, value: String, detail: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(ReadingTheme.accent)
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(value)
                .font(.system(size: 14, weight: .semibold).monospacedDigit())
                .foregroundStyle(ReadingTheme.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.72)
            Text(detail)
                .font(.system(size: 9, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ReadingTheme.groupedCanvas.opacity(0.78), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder
    private var moduleSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("当前模块", icon: "square.stack.3d.up")
            VStack(spacing: 0) {
                switch module {
                case .reader:
                    infoRow("书架藏书", value: "\(library.books.count) 本")
                    divider
                    infoRow("书源", value: "\(sourceLibrary.sources.count) 个")
                    divider
                    infoRow("替换规则", value: "\(replaceRules.rules.count) 条")
                case .hongguo:
                    infoRow("模块简介", value: "短剧 · 漫剧 · 推荐")
                    divider
                    infoRow("页签", value: module.tabsDescription)
                    divider
                    Text("红果模块的播放、预加载与账号任务在切换模块时会自动停止。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                case .network, .extensionApp:
                    let configured = configuredWebModules(for: module)
                    infoRow("已配置模块", value: "\(configured.count) 个")
                    divider
                    if configured.isEmpty {
                        Text("还没有配置站点，可到「配置」页签添加。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                    } else {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(configured.prefix(4)) { item in
                                Text(item.name)
                                    .font(.caption)
                                    .foregroundStyle(ReadingTheme.ink)
                                    .lineLimit(1)
                            }
                            if configured.count > 4 {
                                Text("另有 \(configured.count - 4) 个模块")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                    }
                }
            }
            .background(ReadingTheme.groupedCanvas.opacity(0.78), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    /// 隐私锁定：显示分组隐藏状态，并提供一键上锁重新隐藏全部已加密分组。
    private var lockSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("隐私锁定", icon: "lock.shield")
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    Image(systemName: groupLocks.hasHiddenGroup ? "lock.fill" : "lock.open")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(groupLocks.hasHiddenGroup ? ReadingTheme.coral : ReadingTheme.accent)
                    Text(groupLocks.hasAnyProtectedGroup
                         ? "已隐藏 \(groupLocks.hiddenGroups.count) 个分组 · 共加密 \(groupLocks.protectedGroups.count) 个"
                         : "未设置隐藏分组")
                        .font(.caption)
                        .foregroundStyle(ReadingTheme.ink)
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                }
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        groupLocks.lockAll()
                    }
                } label: {
                    Label("一键上锁", systemImage: "lock.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ReadingTheme.onAccent)
                        .frame(maxWidth: .infinity, minHeight: 34)
                        .background(ReadingTheme.accentFill, in: Capsule())
                        .contentShape(Capsule())
                        .opacity(groupLocks.hasAnyProtectedGroup ? 1 : 0.45)
                }
                .buttonStyle(.plain)
                .disabled(!groupLocks.hasAnyProtectedGroup)
                .accessibilityLabel("一键上锁")
                .accessibilityHint("重新隐藏所有已加密的书源分组，需要再次输入密码才能查看")
                .accessibilityIdentifier("sidebar.lockAll")
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ReadingTheme.groupedCanvas.opacity(0.78), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Button(action: onBack) {
                Label("返回", systemImage: "chevron.left")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(ReadingTheme.accent)
                    .frame(maxWidth: .infinity, minHeight: 34)
                    .background(ReadingTheme.accentSoft, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回上一级")
            Button(action: onOpenSettings) {
                Label("设置", systemImage: "slider.horizontal.3")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(ReadingTheme.accent)
                    .frame(maxWidth: .infinity, minHeight: 34)
                    .background(ReadingTheme.accentSoft, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("侧边栏设置")
            Button(action: onClose) {
                Text("收起")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(ReadingTheme.onAccent)
                    .frame(maxWidth: .infinity, minHeight: 34)
                    .background(ReadingTheme.accentFill, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("收起侧边栏")
        }
    }

    private func sectionTitle(_ title: String, icon: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(ReadingTheme.accent)
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
        }
    }

    private func infoRow(_ title: String, value: String) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text(value)
                .font(.caption.weight(.medium))
                .foregroundStyle(ReadingTheme.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var divider: some View {
        Rectangle()
            .fill(ReadingTheme.separator.opacity(0.7))
            .frame(height: 0.5)
            .padding(.leading, 10)
    }

    private func configuredWebModules(for module: AppModule) -> [WebModule] {
        let key = module.storageKey("webModules.v1")
        guard let data = UserDefaults.standard.data(forKey: key),
              let modules = try? JSONDecoder().decode([WebModule].self, from: data) else { return [] }
        return modules
    }
}

private struct SidebarMediaSection: View {
    @ObservedObject var mediaHub: BackgroundMediaHub
    @ObservedObject var listening: ListeningSessionManager
    let onOpenAudio: () -> Void
    let onOpenSpeech: () -> Void

    private var hasTTS: Bool {
        listening.session != nil && (listening.isSpeaking || listening.isPaused)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "music.note.list")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(ReadingTheme.accent)
                Text("播放控制")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            if let session = mediaHub.audioSession {
                SidebarAudioRow(session: session, onOpen: onOpenAudio)
            }
            if hasTTS, let speech = listening.session {
                SidebarSpeechRow(manager: listening, session: speech, onOpen: onOpenSpeech)
            }
            if mediaHub.audioSession == nil, !hasTTS {
                Text("播放音乐或开启朗读后，可在这里快速暂停、切换模式或打开发播放页。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ReadingTheme.groupedCanvas.opacity(0.78), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
    }
}

private struct SidebarAudioRow: View {
    @ObservedObject var session: ReaderAudioSession
    @ObservedObject var player: ReaderAudioController
    let onOpen: () -> Void

    init(session: ReaderAudioSession, onOpen: @escaping () -> Void) {
        self.session = session
        _player = ObservedObject(wrappedValue: session.player)
        self.onOpen = onOpen
    }

    private var stateTitle: String {
        if player.isLoading || player.isBuffering { return "正在加载" }
        return player.isPlaying ? "正在播放" : "已暂停"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: onOpen) {
                HStack(spacing: 9) {
                    BookCoverArtwork(
                        title: session.reader.book.name,
                        author: session.reader.book.author,
                        remoteURL: session.reader.book.displayCoverURL,
                        source: session.reader.imageSource,
                        bookURL: session.reader.book.bookUrl,
                        width: 30,
                        height: 38
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.reader.book.name)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(ReadingTheme.ink)
                            .lineLimit(1)
                        Text("\(stateTitle) · \(session.mode.title)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 2)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("打开音乐播放页")
            HStack(spacing: 7) {
                Button {
                    player.togglePlayback()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(ReadingTheme.onAccent)
                        .frame(width: 36, height: 32)
                        .background(ReadingTheme.accentFill, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(player.isPlaying ? "暂停音乐" : "继续播放音乐")
                Button {
                    session.updateSettings {
                        $0.playMode = AudioPlayMode(rawPreference: $0.playMode).next().rawValue
                    }
                } label: {
                    Label(session.mode.title, systemImage: session.mode.systemImage)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(ReadingTheme.accent)
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                        .background(ReadingTheme.accentSoft, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("切换播放模式，当前 \(session.mode.title)")
                Spacer(minLength: 0)
                Button {
                    BackgroundMediaHub.shared.stopAudio()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 34, height: 34)
                        .background(ReadingTheme.ink.opacity(0.06), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("停止音乐")
            }
        }
        .padding(9)
        .background(ReadingTheme.groupedCanvas.opacity(0.78), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private struct SidebarSpeechRow: View {
    @ObservedObject var manager: ListeningSessionManager
    let session: ListeningSessionManager.ActiveSession
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onOpen) {
                HStack(spacing: 8) {
                    Image(systemName: "waveform")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(ReadingTheme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.book.name)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(ReadingTheme.ink)
                            .lineLimit(1)
                        Text(manager.isSpeaking ? "正在朗读" : "朗读已暂停")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 2)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button {
                manager.togglePause()
            } label: {
                Image(systemName: manager.isSpeaking ? "pause.fill" : "play.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(ReadingTheme.onAccent)
                    .frame(width: 36, height: 32)
                    .background(ReadingTheme.accentFill, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(manager.isSpeaking ? "暂停朗读" : "继续朗读")
        }
        .padding(9)
        .background(ReadingTheme.groupedCanvas.opacity(0.78), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
