import Combine
import Foundation
import SwiftUI
#if SWIFT_PACKAGE
import LegadoCore
#endif

/// 让模块切换时能统一停止歌单播放器，避免后台继续占用音频会话。
@MainActor
enum MediaQueuePlaybackCenter {
    static weak var active: MediaQueuePlayerModel?

    static func stopAll() {
        active?.stop()
        active = nil
    }
}

/// 音乐歌单播放器：按文件夹中的条目顺序（或单曲循环 / 随机 / 列表循环）跨书、跨文件连续播放。
@MainActor
final class MediaQueuePlayerModel: ObservableObject {
    let player = ReaderAudioController()

    @Published private(set) var items: [MediaItem] = []
    @Published private(set) var currentIndex: Int?
    @Published private(set) var playMode: AudioPlayMode = .listLoop
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var currentTitle = ""
    @Published private(set) var currentSubtitle = ""

    private let folderID: String
    private var library: BookLibraryModel?
    private var activity: ReadingActivityModel?
    private var sources: [BookSource] = []
    private var loadTask: Task<Void, Never>?
    private var active = false
    private var started = false

    private static let playModeKey = "mediaQueuePlayMode"

    init(folderID: String) {
        self.folderID = folderID
        if let stored = UserDefaults.standard.object(forKey: Self.playModeKey) as? Int,
           let mode = AudioPlayMode(rawValue: stored) {
            playMode = mode
        } else {
            playMode = .listLoop
        }
    }

    var isPlaying: Bool {
        player.isPlaying && !player.isLoading && !player.isBuffering
    }

    func configure(library: BookLibraryModel, activity: ReadingActivityModel, sources: [BookSource]) {
        self.library = library
        self.activity = activity
        self.sources = sources
    }

    func start(startItemID: String? = nil) {
        items = MediaLibraryStore.shared.items(inFolder: folderID)
        guard !started else { return }
        started = true
        active = true
        MediaQueuePlaybackCenter.active = self
        player.onNextChapter = { [weak self] in self?.next() }
        player.onPreviousChapter = { [weak self] in self?.previous() }
        player.onChapterFinished = { [weak self] in self?.handleFinished() }
        player.onRetry = { [weak self] in self?.reloadCurrent() }
        player.setSpeed(1)
        if let startItemID, let index = items.firstIndex(where: { $0.id == startItemID }) {
            play(index: index)
        } else if !items.isEmpty {
            play(index: 0)
        }
    }

    func stop() {
        guard active || started else { return }
        active = false
        started = false
        loadTask?.cancel()
        loadTask = nil
        isLoading = false
        player.stop()
        if MediaQueuePlaybackCenter.active === self {
            MediaQueuePlaybackCenter.active = nil
        }
    }

    /// 歌单条目增删后同步列表，并尽量保持当前播放曲目指向同一项。
    func syncItems() {
        let updated = MediaLibraryStore.shared.items(inFolder: folderID)
        guard updated != items else { return }
        let currentID = currentIndex.flatMap { items.indices.contains($0) ? items[$0].id : nil }
        items = updated
        if let currentID {
            currentIndex = updated.firstIndex(where: { $0.id == currentID })
        } else if let index = currentIndex, !updated.indices.contains(index) {
            currentIndex = nil
        }
    }

    func play(index: Int) {
        guard active, items.indices.contains(index) else { return }
        loadTask?.cancel()
        currentIndex = index
        let item = items[index]
        currentTitle = item.title
        currentSubtitle = item.displaySubtitle
        errorMessage = nil
        isLoading = true
        player.beginLoading()
        let library = self.library
        let activity = self.activity
        let sources = self.sources
        loadTask = Task { [weak self] in
            do {
                let resolved = try await MediaTrackResolver.resolveAudio(
                    item: item, library: library, activity: activity, sources: sources
                )
                try Task.checkCancellation()
                guard let self, self.active else { return }
                self.isLoading = false
                self.errorMessage = nil
                self.player.load(streams: resolved.streams, book: resolved.book, source: resolved.source,
                                 chapterTitle: resolved.title, savedMilliseconds: 0)
            } catch is CancellationError {
                // 切歌时旧任务被取消，不需要报错
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.isLoading = false
                self.errorMessage = error.localizedDescription
                self.player.fail(error.localizedDescription)
            }
        }
    }

    func next() {
        guard active, let current = currentIndex else { return }
        let indices = Array(items.indices)
        guard let target = indices.first(where: { $0 > current }) ?? indices.first else { return }
        play(index: target)
    }

    func previous() {
        guard active, let current = currentIndex else { return }
        let indices = Array(items.indices)
        guard let target = indices.last(where: { $0 < current }) ?? indices.last else { return }
        play(index: target)
    }

    func toggle() {
        if player.errorMessage != nil {
            reloadCurrent()
            return
        }
        if player.isPlaying {
            player.pause()
        } else {
            player.play()
        }
    }

    func setPlayMode(_ mode: AudioPlayMode) {
        playMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: Self.playModeKey)
    }

    func reloadCurrent() {
        guard let current = currentIndex else {
            if !items.isEmpty { play(index: 0) }
            return
        }
        play(index: current)
    }

    private func handleFinished() {
        guard active, let current = currentIndex else { return }
        let indices = Array(items.indices)
        if let next = playMode.nextChapterIndex(current: current, readableIndices: indices) {
            play(index: next)
        } else {
            player.pause()
        }
    }
}

/// 音乐歌单播放页：显示当前歌曲、进度、播放模式与歌单列表。
struct MediaQueuePlayerView: View {
    let folderID: String
    let startItemID: String?
    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var activity: ReadingActivityModel
    @EnvironmentObject private var sources: SourceLibraryModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = MediaLibraryStore.shared
    @ObservedObject private var player: ReaderAudioController
    @StateObject private var model: MediaQueuePlayerModel

    init(folderID: String, startItemID: String?) {
        let model = MediaQueuePlayerModel(folderID: folderID)
        _model = StateObject(wrappedValue: model)
        _player = ObservedObject(wrappedValue: model.player)
        self.folderID = folderID
        self.startItemID = startItemID
    }

    var body: some View {
        ReadingNavigationStack {
            List {
                Section {
                    nowPlaying
                }
                Section("歌单列表（\(model.items.count)）") {
                    if model.items.isEmpty {
                        Text("歌单还是空的，可在「我的歌单」里添加歌曲。").foregroundStyle(.secondary)
                    }
                    ForEach(Array(model.items.enumerated()), id: \.element.id) { index, item in
                        Button {
                            model.play(index: index)
                        } label: {
                            HStack(spacing: 10) {
                                Text("\(index + 1)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24, alignment: .trailing)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .lineLimit(1)
                                        .foregroundStyle(model.currentIndex == index ? ReadingTheme.accent : .primary)
                                    let subtitle = item.displaySubtitle
                                    if !subtitle.isEmpty {
                                        Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                Spacer()
                                if model.currentIndex == index && model.isPlaying {
                                    Image(systemName: "waveform")
                                        .foregroundStyle(ReadingTheme.accent)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .swipeActions {
                            Button("移除", role: .destructive) {
                                try? store.removeItem(id: item.id)
                            }
                        }
                    }
                }
            }
            .navigationTitle(store.folder(id: folderID)?.name ?? "音乐歌单")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
            .onAppear {
                model.configure(library: library, activity: activity, sources: sources.sources)
                model.start(startItemID: startItemID)
            }
            .onDisappear { model.stop() }
            .onChange(of: store.items) { _ in model.syncItems() }
        }
    }

    private var nowPlaying: some View {
        VStack(spacing: 12) {
            Text(model.currentTitle.isEmpty ? "未选择歌曲" : model.currentTitle)
                .font(.headline)
                .multilineTextAlignment(.center)
            if !model.currentSubtitle.isEmpty {
                Text(model.currentSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if player.isLoading || player.isBuffering {
                ProgressView()
            }
            if let error = model.errorMessage ?? player.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }
            if player.duration > 0 {
                Slider(
                    value: Binding(get: { min(max(player.currentTime, 0), max(player.duration, 0.1)) },
                                   set: { player.seek(to: $0) }),
                    in: 0...max(player.duration, 0.1)
                )
            }
            HStack {
                Text(audioTime(player.currentTime))
                Spacer()
                Text(player.duration > 0 ? audioTime(player.duration) : "--:--")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            HStack(spacing: 32) {
                Button { model.previous() } label: {
                    Image(systemName: "backward.fill").font(.title3)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("上一首")
                Button { model.toggle() } label: {
                    Image(systemName: model.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 48))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(model.isPlaying ? "暂停" : "播放")
                Button { model.next() } label: {
                    Image(systemName: "forward.fill").font(.title3)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("下一首")
            }
            Menu {
                ForEach(AudioPlayMode.allCases) { mode in
                    Button {
                        model.setPlayMode(mode)
                    } label: {
                        if mode == model.playMode {
                            Label(mode.title, systemImage: "checkmark")
                        } else {
                            Label(mode.title, systemImage: mode.systemImage)
                        }
                    }
                }
            } label: {
                Label(model.playMode.title, systemImage: model.playMode.systemImage)
                    .font(.subheadline)
            }
            .accessibilityLabel("播放模式：\(model.playMode.title)")
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    private func audioTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded(.down))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
