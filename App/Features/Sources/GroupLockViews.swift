import SwiftUI

/// 分组密码弹窗的类型：隐藏分组、解锁、修改密码或取消隐藏。
enum GroupLockPrompt: Identifiable {
    case setPassword(group: String)
    case unlock(group: String)
    case changePassword(group: String)
    case removeLock(group: String)

    var group: String {
        switch self {
        case .setPassword(let group), .unlock(let group), .changePassword(let group), .removeLock(let group):
            return group
        }
    }

    var id: String {
        let kind: String
        switch self {
        case .setPassword: kind = "set"
        case .unlock: kind = "unlock"
        case .changePassword: kind = "change"
        case .removeLock: kind = "remove"
        }
        return "\(kind)|\(group)"
    }
}

/// 输入或设置分组密码的弹窗；隐藏、解锁、修改密码、取消隐藏共用。
struct GroupLockPromptSheet: View {
    let prompt: GroupLockPrompt
    var onCompleted: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var locks = SourceGroupLockStore.shared
    @State private var currentPassword = ""
    @State private var password = ""
    @State private var confirmPassword = ""
    @State private var errorMessage: String?
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case current, password, confirm
    }

    var body: some View {
        ReadingNavigationStack {
            Form {
                Section {
                    if needsCurrentPassword {
                        SecureField("当前密码", text: $currentPassword)
                            .textContentType(.password)
                            .focused($focusedField, equals: .current)
                            .submitLabel(.next)
                            .onSubmit { focusedField = .password }
                    }
                    if needsNewPassword {
                        SecureField("新密码（至少 \(SourceGroupLockStore.minimumPasswordLength) 位）", text: $password)
                            .textContentType(.newPassword)
                            .focused($focusedField, equals: .password)
                            .submitLabel(.next)
                            .onSubmit { focusedField = .confirm }
                        SecureField("确认密码", text: $confirmPassword)
                            .textContentType(.newPassword)
                            .focused($focusedField, equals: .confirm)
                            .submitLabel(.done)
                            .onSubmit(submit)
                    } else {
                        SecureField("密码", text: $password)
                            .textContentType(.password)
                            .focused($focusedField, equals: .password)
                            .submitLabel(.done)
                            .onSubmit(submit)
                    }
                } header: {
                    Text(sectionTitle)
                } footer: {
                    Text(footerText)
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
                Section {
                    Button(action: submit) {
                        Text(actionTitle)
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .readingFullHitArea()
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity)
                    .foregroundStyle(isDestructive ? Color.red : ReadingTheme.accent)
                    .accessibilityIdentifier("groupLock.submit")
                }
            }
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .onAppear {
            DispatchQueue.main.async {
                focusedField = needsCurrentPassword ? .current : .password
            }
        }
    }

    private var needsCurrentPassword: Bool {
        switch prompt {
        case .changePassword, .removeLock: true
        case .setPassword, .unlock: false
        }
    }

    private var needsNewPassword: Bool {
        switch prompt {
        case .setPassword, .changePassword: true
        case .unlock, .removeLock: false
        }
    }

    private var isDestructive: Bool {
        if case .removeLock = prompt { return true }
        return false
    }

    private var navigationTitle: String {
        switch prompt {
        case .setPassword: "隐藏分组"
        case .unlock: "解锁分组"
        case .changePassword: "修改密码"
        case .removeLock: "取消隐藏"
        }
    }

    private var sectionTitle: String {
        switch prompt {
        case .setPassword(let group):
            group == SourceGroupLockStore.ungroupedName ? "为未分组设置密码" : "为「\(group)」设置密码"
        case .unlock(let group), .changePassword(let group), .removeLock(let group):
            group == SourceGroupLockStore.ungroupedName ? "未分组" : "「\(group)」"
        }
    }

    private var footerText: String {
        switch prompt {
        case .setPassword:
            "隐藏后该分组下的书源、书籍、阅读记录以及音乐、视频、图片、漫画等内容都会隐藏，需输入密码才能查看。每个分组密码独立，重新进入 App 后也会保持隐藏。"
        case .unlock:
            "输入密码后本次使用期间不再需要重复输入，重新进入 App 或一键上锁后会再次隐藏。"
        case .changePassword:
            "验证当前密码后为这个分组设置新密码，其他分组的密码不受影响。"
        case .removeLock:
            "取消后该分组不再需要密码，分组下的内容会重新显示。"
        }
    }

    private var actionTitle: String {
        switch prompt {
        case .setPassword: "隐藏分组"
        case .unlock: "解锁"
        case .changePassword: "保存新密码"
        case .removeLock: "取消隐藏"
        }
    }

    private func submit() {
        errorMessage = nil
        switch prompt {
        case .setPassword(let group):
            guard password == confirmPassword else {
                errorMessage = SourceGroupLockError.passwordMismatch.errorDescription
                return
            }
            do {
                try locks.setPassword(password, for: group, unlocked: false)
                complete()
            } catch {
                errorMessage = error.localizedDescription
            }
        case .unlock(let group):
            if locks.unlock(group, password: password) {
                complete()
            } else {
                errorMessage = "密码不正确，请重试"
            }
        case .changePassword(let group):
            guard locks.verifyPassword(currentPassword, for: group) else {
                errorMessage = "当前密码不正确"
                return
            }
            guard password == confirmPassword else {
                errorMessage = SourceGroupLockError.passwordMismatch.errorDescription
                return
            }
            do {
                try locks.setPassword(password, for: group, unlocked: true)
                complete()
            } catch {
                errorMessage = error.localizedDescription
            }
        case .removeLock(let group):
            guard locks.verifyPassword(password, for: group) else {
                errorMessage = "密码不正确，请重试"
                return
            }
            locks.removeLock(for: group)
            complete()
        }
    }

    private func complete() {
        onCompleted()
        dismiss()
    }
}

/// 书源编辑页的分组选择器：从已有分组中多选，也支持现场新增分组。
struct SourceGroupSelectionView: View {
    @EnvironmentObject private var library: SourceLibraryModel
    @Binding var selected: [String]
    @State private var newGroupName = ""
    @State private var errorMessage: String?

    private var availableGroups: [String] {
        var seen = Set<String>()
        var values: [String] = []
        for group in library.groups + selected where seen.insert(group).inserted {
            values.append(group)
        }
        return values
    }

    private var trimmedNewGroup: String {
        newGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        List {
            Section {
                if availableGroups.isEmpty {
                    Text("还没有分组，可在下方新建。")
                        .foregroundStyle(.secondary)
                }
                ForEach(availableGroups, id: \.self) { group in
                    Button {
                        toggle(group)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: selected.contains(group) ? "folder.fill" : "folder")
                                .foregroundStyle(ReadingTheme.accent)
                            Text(group)
                                .foregroundStyle(.primary)
                            Spacer()
                            if selected.contains(group) {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(ReadingTheme.accent)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .readingFullHitArea()
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("sourceEditor.group.\(group)")
                }
            } header: {
                Text("选择分组（可多选）")
            } footer: {
                Text("未选择任何分组时书源归入「未分组」。")
            }
            Section("新建分组") {
                HStack {
                    TextField("分组名称", text: $newGroupName)
                        .submitLabel(.done)
                        .onSubmit(addGroup)
                    Button("添加") { addGroup() }
                        .frame(minWidth: 56, minHeight: 44)
                        .readingFullHitArea()
                        .disabled(trimmedNewGroup.isEmpty)
                }
                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .navigationTitle("分组")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func toggle(_ group: String) {
        if let index = selected.firstIndex(of: group) {
            selected.remove(at: index)
        } else {
            selected.append(group)
        }
        errorMessage = nil
    }

    private func addGroup() {
        let name = trimmedNewGroup
        guard !name.isEmpty else { return }
        guard !selected.contains(name) else {
            errorMessage = "已选择该分组"
            return
        }
        selected.append(name)
        newGroupName = ""
        errorMessage = nil
    }
}

/// 根据书源分组锁计算隐藏的书籍与媒体内容，供书架、阅读记录、媒体库和离线列表共用。
@MainActor
struct GroupLockContentFilter {
    let groupLocks: SourceGroupLockStore
    let hiddenBookURLs: Set<String>
    let hiddenBookNames: Set<String>

    init(groupLocks: SourceGroupLockStore? = nil, books: [Book]) {
        let groupLocks = groupLocks ?? SourceGroupLockStore.shared
        self.groupLocks = groupLocks
        var urls = Set<String>()
        var names = Set<String>()
        for book in books where groupLocks.isSourceLocked(book.origin) {
            urls.insert(book.bookUrl)
            names.insert(book.name)
        }
        hiddenBookURLs = urls
        hiddenBookNames = names
    }

    /// 书籍来源、书籍地址或书名命中隐藏分组时返回 true。
    func isHidden(origin: String?, bookURL: String? = nil, bookName: String? = nil) -> Bool {
        if let origin, !origin.isEmpty, origin != "local", groupLocks.isSourceLocked(origin) {
            return true
        }
        if let bookURL, !bookURL.isEmpty, hiddenBookURLs.contains(bookURL) {
            return true
        }
        if let bookName, !bookName.isEmpty, hiddenBookNames.contains(bookName) {
            return true
        }
        return false
    }

    func isHidden(_ item: MediaItem) -> Bool {
        isHidden(origin: item.origin, bookURL: item.bookURL, bookName: nil)
    }

    /// 文件夹内所有条目都被隐藏时隐藏文件夹；没有条目的空文件夹保持显示。
    func isFolderHidden(_ folder: MediaFolder, items: [MediaItem]) -> Bool {
        guard !items.isEmpty else { return false }
        if items.contains(where: { !isHidden($0) }) { return false }
        // 旧版图库缓存条目没有记录来源，使用文件夹名（缓存时取书名）兜底判断。
        if items.allSatisfy({ ($0.origin ?? "").isEmpty && ($0.bookURL ?? "").isEmpty }) {
            return hiddenBookNames.contains(folder.name)
        }
        return true
    }
}
