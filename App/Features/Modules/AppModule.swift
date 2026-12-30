import Foundation
import SwiftUI

/// Top-level "module" of the app. Each module owns its own tab structure,
/// lifecycle and persisted data namespace. Switching modules tears down the
/// previous module's background work so nothing keeps running or draining power.
enum AppModule: String, CaseIterable, Identifiable, Sendable {
    case reader
    case hongguo
    case network
    case extensionApp

    static let storageKey = "activeAppModule"
    /// When off (default), every launch starts in the reader module even if a
    /// different module was active before quitting.
    static let restoreLastModuleKey = "module.restoreLastOnLaunch"

    static func launchModule(defaults: UserDefaults = .standard) -> AppModule {
        guard defaults.bool(forKey: restoreLastModuleKey) else { return .reader }
        return AppModule(rawValue: defaults.string(forKey: storageKey) ?? "") ?? .reader
    }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .reader: "阅读 App"
        case .hongguo: "红果 App"
        case .network: "网络模块"
        case .extensionApp: "拓展 App"
        }
    }

    var subtitle: String {
        switch self {
        case .reader: "书架、发现、统计与书源规则"
        case .hongguo: "短剧、漫剧、推荐与在线播放"
        case .network: "浏览器式上网：地址栏与快捷站点"
        case .extensionApp: "把常用网址做成卡片，点开即是移动网页"
        }
    }

    var icon: String {
        switch self {
        case .reader: "books.vertical.fill"
        case .hongguo: "play.rectangle.fill"
        case .network: "globe"
        case .extensionApp: "square.grid.2x2.fill"
        }
    }

    var tabTitles: [String] {
        switch self {
        case .reader: ["书架", "发现", "统计", "我的"]
        case .hongguo: ["首页", "发现", "片单", "我的"]
        case .network, .extensionApp: ["首页", "配置", "我的"]
        }
    }

    var tabsDescription: String { tabTitles.joined(separator: " · ") }

    /// Persisted data lives under a module-scoped key so modules never share or
    /// overwrite each other's configuration.
    func storageKey(_ name: String) -> String { "module.\(rawValue).\(name)" }
}

/// A user-configured website shortcut shown on a module's home page.
struct WebModule: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    var urlString: String
    var iconName: String

    init(id: UUID = UUID(), name: String, urlString: String, iconName: String = "globe") {
        self.id = id
        self.name = name
        self.urlString = urlString
        self.iconName = iconName
    }

    var url: URL? { WebModule.normalizedURL(urlString) }

    var host: String {
        guard let url else { return urlString }
        return url.host ?? urlString
    }

    static func normalizedURL(_ input: String) -> URL? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }
        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https", let host = url.host, !host.isEmpty {
            return url
        }
        guard let url = URL(string: "https://" + trimmed), let host = url.host, !host.isEmpty, host.contains(".") else {
            return nil
        }
        return url
    }
}

/// Website module storage for one app module. Both the network module and the
/// extension app configure their own list under separate keys.
@MainActor
final class WebModuleStore: ObservableObject {
    private static let storageName = "webModules.v1"

    @Published var modules: [WebModule] = [] {
        didSet { persist() }
    }

    private let module: AppModule
    private let defaults: UserDefaults
    private let key: String

    init(module: AppModule, defaults: UserDefaults = .standard) {
        self.module = module
        self.defaults = defaults
        key = module.storageKey(Self.storageName)
        if let data = defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode([WebModule].self, from: data) {
            modules = decoded
        }
    }

    func add(name: String, urlString: String, iconName: String = "globe") {
        let resolved = WebModule.normalizedURL(urlString)?.absoluteString ?? urlString
        modules.append(WebModule(name: name, urlString: resolved, iconName: iconName))
    }

    func update(_ updated: WebModule) {
        var normalized = updated
        normalized.urlString = WebModule.normalizedURL(updated.urlString)?.absoluteString ?? updated.urlString
        guard let index = modules.firstIndex(where: { $0.id == normalized.id }) else {
            modules.append(normalized)
            return
        }
        modules[index] = normalized
    }

    func remove(_ target: WebModule) {
        modules.removeAll { $0.id == target.id }
    }

    func remove(at offsets: IndexSet) {
        modules.remove(atOffsets: offsets)
    }

    func move(from source: IndexSet, to destination: Int) {
        modules.move(fromOffsets: source, toOffset: destination)
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(modules) else { return }
        defaults.set(data, forKey: key)
    }
}
