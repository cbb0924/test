import SwiftUI
#if SWIFT_PACKAGE
import LegadoCore
#endif

/// 顶部状态栏缓存进度条：汇总整书离线、音乐、视频与图片缓存的任务数与总进度。
/// 以状态栏底部边缘的细进度线呈现，不再用悬浮胶囊遮挡阅读、漫画或视频画面。
struct CacheStatusOverlayView: View {
    @ObservedObject private var center = CacheActivityCenter.shared

    var body: some View {
        Group {
            if !center.items.isEmpty {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.black.opacity(0.16))
                        Capsule()
                            .fill(ReadingTheme.coral)
                            .frame(width: max(2, proxy.size.width * center.overallProgress))
                    }
                }
                .frame(height: 3)
                .padding(.horizontal, 10)
                .offset(y: -3)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(center.summary)
                .accessibilityIdentifier("cache.statusBar")
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .animation(.easeOut(duration: 0.2), value: center.items.isEmpty)
        .animation(.easeOut(duration: 0.2), value: center.overallProgress)
        .allowsHitTesting(false)
    }
}
