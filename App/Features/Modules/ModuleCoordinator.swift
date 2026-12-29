import Foundation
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
    /// (for example after `activate` persists it). Releasing the reader's
    /// playback is idempotent, so a repeated cleanup is harmless.
    static func didActivateStoredModule(_ module: AppModule) {
        guard module != .reader else { return }
        deactivate(.reader)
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
    }
}

/// Web modules keep no background tasks of their own; their `WKWebView`s are
/// released together with the module root view.
private struct WebModuleLifecycle: AppModuleLifecycle {
    let module: AppModule

    func deactivate() {}
}
