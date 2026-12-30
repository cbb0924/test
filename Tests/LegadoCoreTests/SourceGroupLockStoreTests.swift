import Foundation
import Testing
@testable import LegadoCore

@MainActor
struct SourceGroupLockStoreTests {
    private func makeDefaults() -> UserDefaults {
        let suite = "SourceGroupLockStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @Test func groupPasswordsAreIndependentAndSurviveRelaunch() throws {
        let defaults = makeDefaults()
        let store = SourceGroupLockStore(defaults: defaults)
        try store.setPassword("test-1111", for: "测试")
        try store.setPassword("other-2222", for: "其他")

        #expect(store.isGroupLocked("测试"))
        #expect(store.isGroupLocked("其他"))
        #expect(store.hasPassword(for: "测试"))
        #expect(!store.verifyPassword("test-1111", for: "其他"))
        #expect(!store.unlock("测试", password: "other-2222"))
        #expect(store.isGroupLocked("测试"))

        #expect(store.unlock("测试", password: "test-1111"))
        #expect(!store.isGroupLocked("测试"))
        #expect(store.isGroupLocked("其他"))
        #expect(store.hiddenGroups == ["其他"])

        // 模拟重新进入 App：内存中的解锁状态清空，密码仍然保留。
        let relaunched = SourceGroupLockStore(defaults: defaults)
        #expect(relaunched.isGroupLocked("测试"))
        #expect(relaunched.isGroupLocked("其他"))
        #expect(relaunched.unlock("其他", password: "other-2222"))

        // 一键上锁清除本次会话的全部解锁状态。
        relaunched.lockAll()
        #expect(relaunched.isGroupLocked("其他"))
        #expect(relaunched.unlock("测试", password: "test-1111"))
        #expect(!relaunched.isGroupLocked("测试"))
        relaunched.lockGroup("测试")
        #expect(relaunched.isGroupLocked("测试"))

        relaunched.removeLock(for: "测试")
        #expect(!relaunched.hasPassword(for: "测试"))
        #expect(!relaunched.isGroupLocked("测试"))
    }

    @Test func shortPasswordIsRejected() {
        let store = SourceGroupLockStore(defaults: makeDefaults())
        #expect(throws: SourceGroupLockError.self) {
            try store.setPassword("123", for: "测试")
        }
        #expect(!store.hasPassword(for: "测试"))
    }

    @Test func sourceGroupsMapToLockedState() throws {
        let store = SourceGroupLockStore(defaults: makeDefaults())
        store.updateSourceGroups([
            "source-a": ["测试", "连载"],
            "source-b": ["其他"],
            "source-c": []
        ])
        try store.setPassword("test-1111", for: "测试")

        #expect(store.isSourceLocked("source-a"))
        #expect(!store.isSourceLocked("source-b"))
        #expect(!store.isSourceLocked("source-c"))
        #expect(!store.isSourceLocked("local"))

        #expect(store.unlock("测试", password: "test-1111"))
        #expect(!store.isSourceLocked("source-a"))

        // 未分组书源使用「未分组」作为锁键。
        try store.setPassword("ungroup-3", for: "")
        #expect(store.isSourceLocked("source-c"))
        #expect(!store.isSourceLocked("source-b"))
    }

    @Test func galleryCacheRecordsBookOrigin() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MediaLibraryStore(root: root)
        store.loadIfNeeded()
        let folder = try store.createFolder(kind: .image, name: "缓存漫画")
        let item = try store.storeImage(
            data: Data([0x89, 0x50, 0x4E, 0x47]), preferredName: "page.png", title: "第 1 话 · 1",
            folderID: folder.id, bookURL: "https://example.com/book/1", bookName: "缓存漫画",
            origin: "https://example.com"
        )
        #expect(item.bookURL == "https://example.com/book/1")
        #expect(item.bookName == "缓存漫画")
        #expect(item.origin == "https://example.com")
    }

    @Test func sourceGroupMappingPersistsAcrossRelaunchForStartupHiding() throws {
        let defaults = makeDefaults()
        let store = SourceGroupLockStore(defaults: defaults)
        try store.setPassword("test-1111", for: "隐藏组")
        store.updateSourceGroups(["source-a": ["隐藏组"], "source-b": ["公开组"]])

        // 模拟 App 冷启动：书源尚未异步加载时，也要立即把隐藏分组书源判定为隐藏，避免先显示再隐藏的闪屏。
        let relaunched = SourceGroupLockStore(defaults: defaults)
        #expect(relaunched.isSourceLocked("source-a"))
        #expect(!relaunched.isSourceLocked("source-b"))

        // 分组映射变化后 revision 递增，观察者据此刷新列表过滤结果。
        let before = relaunched.revision
        relaunched.updateSourceGroups(["source-b": ["隐藏组"]])
        #expect(relaunched.revision != before)
        #expect(relaunched.isSourceLocked("source-b"))
        #expect(!relaunched.isSourceLocked("source-a"))
    }

    @Test func hiddenBookNamesIncludeShelfBooksAndReadRecords() throws {
        let store = SourceGroupLockStore(defaults: makeDefaults())
        store.updateSourceGroups([
            "https://hidden.example": ["隐藏组"],
            "https://open.example": ["公开组"]
        ])
        try store.setPassword("1234", for: "隐藏组")
        let books = [
            Book(bookUrl: "https://hidden.example/1", name: "书架隐藏书", origin: "https://hidden.example"),
            Book(bookUrl: "https://open.example/2", name: "书架公开书", origin: "https://open.example")
        ]
        let records = [
            ReadRecord(deviceId: "d", bookName: "记录隐藏书", origin: "https://hidden.example",
                       readTime: 10, lastRead: 1),
            ReadRecord(deviceId: "d", bookName: "旧记录", readTime: 10, lastRead: 1)
        ]
        #expect(store.hiddenBookNames(books: books, records: records) == ["书架隐藏书", "记录隐藏书"])

        #expect(store.unlock("隐藏组", password: "1234"))
        #expect(store.hiddenBookNames(books: books, records: records).isEmpty)
    }

    @Test func readRecordStoresOriginAndDecodesLegacyPayload() throws {
        let service = ReadingActivityService()
        let now: Int64 = 1_700_000_000_000
        let records = service.addingReadTime(
            60_000, deviceID: "device", bookName: "来源书", now: now, to: [],
            origin: "https://hidden.example", bookURL: "https://hidden.example/1"
        )
        #expect(records.first?.origin == "https://hidden.example")
        #expect(records.first?.bookUrl == "https://hidden.example/1")

        let legacy = #"[{"deviceId":"device","bookName":"旧书","readTime":1000,"lastRead":1000,"dailyReadTimes":{},"chapterEvents":[]}]"#
        let decoded = try JSONDecoder().decode([ReadRecord].self, from: Data(legacy.utf8))
        #expect(decoded.count == 1)
        #expect(decoded.first?.origin == nil)
        #expect(decoded.first?.bookUrl == nil)
    }

    @Test func readingTimelineExcludesHiddenBooks() {
        let record = ReadRecord(
            deviceId: "device",
            bookName: "隐藏书",
            readTime: 60_000,
            lastRead: 1_700_000_000_000,
            dailyReadTimes: ["2023-11-15": 60_000]
        )
        let service = ReadingActivityService()
        #expect(service.timelineDays([record]).count == 1)
        #expect(service.timelineDays([record], excludingBookNames: ["隐藏书"]).isEmpty)
    }
}
