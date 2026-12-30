import SwiftUI
#if SWIFT_PACKAGE
import LegadoCore
#endif

/// 顶部状态栏缓存进度条：汇总整书离线、音乐、视频与图片缓存的任务数与总进度。
struct CacheStatusOverlayView: View {
    @ObservedObject private var center = CacheActivityCenter.shared

    var body: some View {
        Group {
            if !center.items.isEmpty {
                HStack(spacing: 7) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                    Text("\(center.items.count) 项")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    Capsule()
                        .fill(.white.opacity(0.25))
                        .frame(width: 34, height: 4)
                        .overlay(alignment: .leading) {
                            GeometryReader { proxy in
                                Capsule()
                                    .fill(.white)
                                    .frame(width: max(2, proxy.size.width * center.overallProgress))
                            }
                            .frame(width: 34, height: 4)
                        }
                    Text("\(Int((center.overallProgress * 100).rounded()))%")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(Color.black.opacity(0.82), in: Capsule())
                .overlay {
                    Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
                }
                .shadow(color: .black.opacity(0.22), radius: 6, y: 2)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(center.summary)
                .accessibilityIdentifier("cache.statusBar")
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.top, 4)
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: center.items.isEmpty)
        .animation(.easeOut(duration: 0.2), value: center.overallProgress)
        .allowsHitTesting(false)
    }
}
