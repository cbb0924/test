import Foundation
import HongguoModule
import SwiftUI

/// Lifecycle contract each module implements so switching modules can release
/// playback, tasks and observers owned by the outgoing module.
@MainActor
protocol AppModuleLifecycle {
    var module: AppModule { get }
    func deactivate()
}

/// Switches the active module: deactivates the outgoing module first, then
/// persists the new module so the root view is rebuilt from scratch.
@MainActor
enum AppModuleCoordinator {
    private static let lifecycles: [AppModuleLifecycle] = [
        ReaderModuleLifecycle(),
        HongguoModuleLifecycle(),
        WebModuleLifecycle(module: .network),
        WebModuleLifecycle(module: .extensionApp),
    ]

    static var currentModule: AppModule {
        AppModule(rawValue: UserDefaults.standard.string(forKey: AppModule.storageKey) ?? "") ?? .reader
    }

    static func activate(_ module: AppModule) {
        let previous = currentModule
        guard previous != module else { return }
        deactivate(previous)
        UserDefaults.standard.set(module.rawValue, forKey: AppModule.storageKey)
    }

    /// Called when the stored module value changes underneath the coordinator
    /// (for example after `activate` persists it). Every inactive module is
    /// released; each lifecycle's deactivate is idempotent.
    static func didActivateStoredModule(_ module: AppModule) {
        for lifecycle in lifecycles where lifecycle.module != module {
            lifecycle.deactivate()
        }
    }

    private static func deactivate(_ module: AppModule) {
        lifecycles.first(where: { $0.module == module })?.deactivate()
    }
}

/// Stops global TTS / listening playback when leaving the reading module. The
/// reader's own views and timers are released when the module root is replaced.
private struct ReaderModuleLifecycle: AppModuleLifecycle {
    let module: AppModule = .reader

    func deactivate() {
        ListeningSessionManager.shared.stopSession()
        BackgroundMediaHub.shared.stopAll()
        MediaQueuePlaybackCenter.stopAll()
        // 停止视频/音频后台缓存任务与视频缓存使用的本地回环 HTTP 服务，避免切换模块后仍在后台下载或监听。
        VideoCacheStore.shared.cancelAll()
        AudioTrackCache.shared.cancelAll()
        Task { await VideoCacheStore.shared.stopServer() }
    }
}

/// Stops Hongguo playback, network monitoring, account requests, update tasks,
/// cache/preload work and window appearance overrides before its view tree goes.
private struct HongguoModuleLifecycle: AppModuleLifecycle {
    let module: AppModule = .hongguo

    func deactivate() {
        HongguoModuleBridge.deactivate()
    }
}

/// Web modules keep no background tasks of their own; their `WKWebView`s are
/// released together with the module root view.
private struct WebModuleLifecycle: AppModuleLifecycle {
    let module: AppModule

    func deactivate() {}
}
