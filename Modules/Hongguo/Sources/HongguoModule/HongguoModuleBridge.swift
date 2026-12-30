import AVFoundation
import SwiftUI
import UIKit
import UserNotifications

private struct HongguoShowModuleSwitcherKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

extension EnvironmentValues {
    var hongguoShowModuleSwitcher: () -> Void {
        get { self[HongguoShowModuleSwitcherKey.self] }
        set { self[HongguoShowModuleSwitcherKey.self] = newValue }
    }
}

@MainActor
public struct HongguoModuleRootView<ModuleSwitcher: View>: View {
    @StateObject private var model = AppModel()
    @StateObject private var library = LibraryStore.shared
    @State private var showsModuleSwitcher = false
    private let moduleSwitcher: () -> ModuleSwitcher

    public init(@ViewBuilder moduleSwitcher: @escaping () -> ModuleSwitcher) {
        self.moduleSwitcher = moduleSwitcher
    }

    public var body: some View {
        RootView()
            .environmentObject(model)
            .environmentObject(library)
            .environment(\.hongguoShowModuleSwitcher) { showsModuleSwitcher = true }
            .sheet(isPresented: $showsModuleSwitcher) {
                NavigationStack { moduleSwitcher() }
            }
            .onAppear {
                HongguoModuleRuntime.activate(model: model)
            }
            .onDisappear {
                HongguoModuleRuntime.deactivate()
            }
    }
}

@MainActor
enum HongguoModuleRuntime {
    private static weak var activeModel: AppModel?
    private static var originalURLCache: URLCache?
    private static var isActive = false

    static func activate(model: AppModel) {
        isActive = true
        activeModel = model
        AccountService.shared.activateForModule()
        LocalReservations.shared.activateForModule()
        UNUserNotificationCenter.current().delegate = LocalReservations.shared
        if originalURLCache == nil {
            originalURLCache = URLCache.shared
            URLCache.shared = URLCache(memoryCapacity: 32 * 1024 * 1024, diskCapacity: 200 * 1024 * 1024)
        }
    }

    static func deactivate() {
        guard isActive else { return }
        isActive = false
        let model = activeModel
        activeModel = nil
        model?.deactivateForModule()
        LibraryStore.shared.flush()
        AccountService.shared.deactivateForModule()
        LocalReservations.shared.deactivateForModule()
        UpdateService.shared.cancel()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        InterfaceOrientationLock.lock(InterfaceOrientationLock.free, rotate: false)
        if let originalURLCache {
            URLCache.shared = originalURLCache
            self.originalURLCache = nil
        }
        UNUserNotificationCenter.current().delegate = nil
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows { window.overrideUserInterfaceStyle = .unspecified }
        }
    }
}

public enum HongguoModuleBridge {
    public static var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        MainActor.assumeIsolated { InterfaceOrientationLock.mask }
    }

    public static func deactivate() {
        MainActor.assumeIsolated { HongguoModuleRuntime.deactivate() }
    }
}
