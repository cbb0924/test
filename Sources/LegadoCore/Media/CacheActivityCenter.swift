import Combine
import Foundation

/// 全局缓存任务条目：汇总整书离线、音乐、视频与图片缓存，用于顶部状态条展示进度和任务数。
public struct CacheActivityItem: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable, CaseIterable {
        case text, comic, music, video, image

        public var title: String {
            switch self {
            case .text: "文字"
            case .comic: "漫画"
            case .music: "音乐"
            case .video: "视频"
            case .image: "图片"
            }
        }

        fileprivate var order: Int {
            switch self {
            case .text: 0
            case .comic: 1
            case .music: 2
            case .video: 3
            case .image: 4
            }
        }
    }

    public let id: String
    public let kind: Kind
    public let title: String
    public let detail: String
    public let progress: Double

    public init(id: String, kind: Kind, title: String, detail: String = "", progress: Double) {
        self.id = id
        self.kind = kind
        self.title = title.isEmpty ? kind.title : title
        self.detail = detail
        self.progress = min(max(progress, 0), 1)
    }
}

/// 聚合所有后台缓存任务；多个缓存服务完成后台下载时写入进度，顶部状态条只读订阅。
@MainActor
public final class CacheActivityCenter: ObservableObject {
    public static let shared = CacheActivityCenter()

    @Published public private(set) var items: [CacheActivityItem] = []

    private var buckets: [String: [String: CacheActivityItem]] = [:]
    private var offlineTask: Task<Void, Never>?
    private var observingOffline = false

    init() {}

    public var activeCount: Int { items.count }

    public var overallProgress: Double {
        guard !items.isEmpty else { return 0 }
        return items.reduce(0) { $0 + $1.progress } / Double(items.count)
    }

    public var summary: String {
        guard !items.isEmpty else { return "" }
        return "缓存 \(items.count) 项 · \(Int((overallProgress * 100).rounded()))%"
    }

    public func update(kind: CacheActivityItem.Kind, id: String, title: String, detail: String = "", progress: Double) {
        var bucket = buckets[kind.rawValue] ?? [:]
        bucket[id] = CacheActivityItem(id: "\(kind.rawValue)|\(id)", kind: kind, title: title, detail: detail, progress: progress)
        buckets[kind.rawValue] = bucket
        publish()
    }

    public func finish(kind: CacheActivityItem.Kind, id: String) {
        guard var bucket = buckets[kind.rawValue], bucket[id] != nil else { return }
        bucket[id] = nil
        buckets[kind.rawValue] = bucket
        publish()
    }

    public func clear(_ kind: CacheActivityItem.Kind) {
        buckets[kind.rawValue] = [:]
        publish()
    }

    /// 监听整书离线任务流，离线任务在后台运行时也能显示在顶部状态条中。
    public func startObservingOfflineEditions() {
        guard !observingOffline else { return }
        observingOffline = true
        offlineTask = Task { [weak self] in
            do {
                for await list in try await OfflineEditions.shared.observe() {
                    guard !Task.isCancelled else { break }
                    self?.applyOffline(list)
                }
            } catch {
                // 离线目录尚未初始化时忽略，激活后会再次触发观察。
            }
        }
    }

    private func applyOffline(_ list: [OfflineEditionProgress]) {
        var text: [String: CacheActivityItem] = [:]
        var comic: [String: CacheActivityItem] = [:]
        for item in list where item.state == .waiting {
            // 等待 Wi-Fi 或追更关闭时并未实际下载，不计入遮挡状态条。
            if let message = item.message, message == "等待 Wi-Fi 连接" || message == "已关闭追更缓存" { continue }
            let isComic = item.textSaved == 0 && (item.imagesFound > 0 || item.imagesSaved > 0)
            let kind: CacheActivityItem.Kind = isComic ? .comic : .text
            let progress = item.total > 0 ? Double(item.saved) / Double(item.total) : 0
            let entry = CacheActivityItem(
                id: "\(kind.rawValue)|\(item.id)",
                kind: kind,
                title: item.title,
                detail: "\(item.saved)/\(item.total) 章",
                progress: progress
            )
            if isComic { comic[item.id] = entry } else { text[item.id] = entry }
        }
        buckets[CacheActivityItem.Kind.text.rawValue] = text
        buckets[CacheActivityItem.Kind.comic.rawValue] = comic
        publish()
    }

    private func publish() {
        items = buckets.values.flatMap { $0.values }.sorted { lhs, rhs in
            if lhs.kind.order != rhs.kind.order { return lhs.kind.order < rhs.kind.order }
            return lhs.id < rhs.id
        }
    }
}
