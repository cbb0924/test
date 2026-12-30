import Combine
import CryptoKit
import Foundation

/// 书源分组锁的公共约束（非隔离，供错误文案与校验共用）。
public enum SourceGroupLockPolicy {
    public static let minimumPasswordLength = 4
}

/// 书源分组密码锁错误。
public enum SourceGroupLockError: LocalizedError, Sendable {
    case passwordTooShort
    case passwordMismatch

    public var errorDescription: String? {
        switch self {
        case .passwordTooShort: "密码至少需要 \(SourceGroupLockPolicy.minimumPasswordLength) 位"
        case .passwordMismatch: "两次输入的密码不一致"
        }
    }
}

/// 书源分组密码锁：每个分组可以设置独立密码；解锁状态只保留在本次 App 运行期间，
/// 重新进入 App 或调用 `lockAll()` 后重新隐藏，需要再次输入密码。
@MainActor
public final class SourceGroupLockStore: ObservableObject {
    public static let shared = SourceGroupLockStore()
    public static let ungroupedName = "未分组"
    public static let minimumPasswordLength = SourceGroupLockPolicy.minimumPasswordLength

    private static let storageKey = "source.groupLocks.v1"
    /// 书源 -> 分组映射单独持久化，App 启动时无需等待书源异步加载即可正确隐藏分组内容，避免闪现。
    private static let mappingKey = "source.groupMapping.v1"

    private let defaults: UserDefaults
    /// 分组名 -> "salt$hash"
    @Published private var credentials: [String: String]
    /// 本次运行中已经解锁的分组，不写入磁盘。
    @Published public private(set) var unlockedGroups: Set<String> = []
    /// 书源 ID -> 所属分组列表，由 SourceLibraryModel 在目录重建时同步。
    private var sourceGroups: [String: [String]] = [:]
    /// 锁状态每次变化递增，供列表视图刷新过滤结果。
    @Published public private(set) var revision = 0

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let stored = try? JSONDecoder().decode([String: String].self, from: data) {
            credentials = stored
        } else {
            credentials = [:]
        }
        if let data = defaults.data(forKey: Self.mappingKey),
           let stored = try? JSONDecoder().decode([String: [String]].self, from: data) {
            sourceGroups = stored
        }
    }

    /// 已设置密码的分组（无论当前是否解锁）。
    public var protectedGroups: [String] {
        credentials.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// 当前处于隐藏状态的分组。
    public var hiddenGroups: [String] {
        protectedGroups.filter { !unlockedGroups.contains($0) }
    }

    public var hasAnyProtectedGroup: Bool { !credentials.isEmpty }
    public var hasHiddenGroup: Bool { !hiddenGroups.isEmpty }

    public func hasPassword(for group: String) -> Bool {
        credentials[Self.normalized(group)] != nil
    }

    /// 分组是否处于隐藏（已设密码且本次尚未解锁）状态。
    public func isGroupLocked(_ group: String) -> Bool {
        let key = Self.normalized(group)
        return credentials[key] != nil && !unlockedGroups.contains(key)
    }

    /// 设置或更新分组密码；`unlocked` 为 true 时设置后保持解锁状态。
    public func setPassword(_ password: String, for group: String, unlocked: Bool = false) throws {
        let key = Self.normalized(group)
        guard password.count >= Self.minimumPasswordLength else { throw SourceGroupLockError.passwordTooShort }
        let salt = Self.makeSalt()
        credentials[key] = salt + "$" + Self.hash(password: password, salt: salt)
        if unlocked {
            unlockedGroups.insert(key)
        } else {
            unlockedGroups.remove(key)
        }
        persist()
        revision &+= 1
    }

    public func verifyPassword(_ password: String, for group: String) -> Bool {
        let key = Self.normalized(group)
        guard let stored = credentials[key] else { return false }
        let parts = stored.split(separator: "$", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return false }
        return Self.hash(password: password, salt: parts[0]) == parts[1]
    }

    /// 输入正确密码后解锁分组；解锁状态仅在本次运行期间有效。
    @discardableResult
    public func unlock(_ group: String, password: String) -> Bool {
        let key = Self.normalized(group)
        guard verifyPassword(password, for: key) else { return false }
        if unlockedGroups.insert(key).inserted {
            revision &+= 1
        }
        return true
    }

    /// 重新隐藏已解锁的分组，保留密码。
    public func lockGroup(_ group: String) {
        let key = Self.normalized(group)
        guard credentials[key] != nil else { return }
        if unlockedGroups.remove(key) != nil {
            revision &+= 1
        }
    }

    /// 一键上锁：清除本次运行中所有已解锁分组的状态，重新隐藏全部加密分组。
    public func lockAll() {
        guard !unlockedGroups.isEmpty else { return }
        unlockedGroups.removeAll()
        revision &+= 1
    }

    /// 取消隐藏：删除分组密码并清除解锁记录。
    public func removeLock(for group: String) {
        let key = Self.normalized(group)
        let hadPassword = credentials.removeValue(forKey: key) != nil
        let wasUnlocked = unlockedGroups.remove(key) != nil
        guard hadPassword || wasUnlocked else { return }
        persist()
        revision &+= 1
    }

    // MARK: - 书源映射

    /// 同步书源所属分组，供书架、阅读记录与媒体列表判断内容是否属于隐藏分组；同时写入磁盘供下次启动立即生效。
    public func updateSourceGroups(_ mapping: [String: [String]]) {
        guard sourceGroups != mapping else { return }
        sourceGroups = mapping
        if let data = try? JSONEncoder().encode(mapping) {
            defaults.set(data, forKey: Self.mappingKey)
        }
        // 映射变化后通知观察者刷新隐藏过滤结果（书源导入、分组变更等）。
        revision &+= 1
    }

    public func sourceGroups(forSourceID sourceID: String) -> [String] {
        sourceGroups[sourceID] ?? []
    }

    /// 书源是否属于任一当前隐藏的分组；未分组书源使用「未分组」作为锁键。
    public func isSourceLocked(_ sourceID: String) -> Bool {
        guard !sourceID.isEmpty, sourceID != "local" else { return false }
        let groups = sourceGroups[sourceID] ?? []
        if groups.isEmpty { return isGroupLocked(Self.ungroupedName) }
        return groups.contains { isGroupLocked($0) }
    }

    /// 汇总隐藏分组对应的书名集合：书架书籍、阅读记录与媒体库条目分别按保存的来源书源判断。
    public func hiddenBookNames(
        books: [Book],
        records: [ReadRecord] = [],
        mediaItems: [MediaItem] = []
    ) -> Set<String> {
        var names = Set<String>()
        for book in books where isSourceLocked(book.origin) {
            names.insert(book.name)
        }
        for record in records {
            if let origin = record.origin, !origin.isEmpty, isSourceLocked(origin) {
                names.insert(record.bookName)
            }
        }
        for item in mediaItems {
            if let origin = item.origin, !origin.isEmpty, isSourceLocked(origin),
               let name = item.bookName, !name.isEmpty {
                names.insert(name)
            }
        }
        return names
    }

    /// 分组名统一处理：空字符串代表未分组。
    public static func normalized(_ group: String) -> String {
        let trimmed = group.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? ungroupedName : trimmed
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(credentials) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }

    private static func makeSalt() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "") + UUID().uuidString
            .replacingOccurrences(of: "-", with: "")
    }

    private static func hash(password: String, salt: String) -> String {
        var digest = Data((salt + ":" + password).utf8)
        let saltData = Data(salt.utf8)
        for _ in 0..<64 {
            digest = Data(SHA256.hash(data: digest + saltData))
        }
        return digest.base64EncodedString()
    }
}
