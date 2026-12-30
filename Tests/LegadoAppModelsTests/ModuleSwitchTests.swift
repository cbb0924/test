import Foundation
import Testing
@testable import LegadoAppModels

@MainActor
struct ModuleSwitchTests {
    @Test func moduleCatalogDescribesIndependentRoots() {
        #expect(AppModule.allCases.map(\.title) == ["阅读 App", "红果 App", "网络模块", "拓展 App"])
        #expect(AppModule.reader.tabTitles == ["书架", "发现", "统计", "我的"])
        #expect(AppModule.hongguo.tabTitles == ["首页", "发现", "片单", "我的"])
        #expect(AppModule.network.tabTitles == ["首页", "配置", "我的"])
        #expect(AppModule.extensionApp.tabTitles == ["首页", "配置", "我的"])
        #expect(AppModule.reader.storageKey("webModules.v1") == "module.reader.webModules.v1")
        #expect(AppModule.extensionApp.storageKey("webModules.v1") != AppModule.network.storageKey("webModules.v1"))
    }

    @Test func webModuleStoreIsolatesDataPerModule() {
        let suite = "ModuleSwitchTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            Issue.record("Unable to create isolated defaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        let extensionStore = WebModuleStore(module: .extensionApp, defaults: defaults)
        let networkStore = WebModuleStore(module: .network, defaults: defaults)

        extensionStore.add(name: "示例", urlString: "example.com")
        #expect(extensionStore.modules.count == 1)
        #expect(extensionStore.modules[0].urlString == "https://example.com")
        #expect(extensionStore.modules[0].url?.absoluteString == "https://example.com")
        #expect(extensionStore.modules[0].host == "example.com")
        #expect(networkStore.modules.isEmpty)

        let reloaded = WebModuleStore(module: .extensionApp, defaults: defaults)
        #expect(reloaded.modules.map(\.name) == ["示例"])

        var edited = extensionStore.modules[0]
        edited.name = "改名"
        extensionStore.update(edited)
        #expect(reloaded.modules.map(\.name) == ["示例"])
        #expect(WebModuleStore(module: .extensionApp, defaults: defaults).modules.map(\.name) == ["改名"])

        extensionStore.remove(at: IndexSet(integer: 0))
        #expect(extensionStore.modules.isEmpty)
        #expect(WebModuleStore(module: .extensionApp, defaults: defaults).modules.isEmpty)
    }

    @Test func launchModuleOnlyRestoresLastModuleWhenEnabled() {
        let suite = "ModuleSwitchTests.launch.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            Issue.record("Unable to create isolated defaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(AppModule.network.rawValue, forKey: AppModule.storageKey)
        #expect(AppModule.launchModule(defaults: defaults) == .reader)

        defaults.set(true, forKey: AppModule.restoreLastModuleKey)
        #expect(AppModule.launchModule(defaults: defaults) == .network)

        defaults.set("unknown", forKey: AppModule.storageKey)
        #expect(AppModule.launchModule(defaults: defaults) == .reader)
    }

    @Test func webModuleNormalizesInput() {
        #expect(WebModule.normalizedURL("https://a.test/path")?.absoluteString == "https://a.test/path")
        #expect(WebModule.normalizedURL("a.test")?.absoluteString == "https://a.test")
        #expect(WebModule.normalizedURL("  ") == nil)
        #expect(WebModule.normalizedURL("not a url") == nil)
        #expect(WebModule.normalizedURL("ftp://a.test") == nil)
    }
}
