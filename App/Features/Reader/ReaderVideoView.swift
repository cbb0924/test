import AVFoundation
@preconcurrency import AVKit
import Combine
import Foundation
import SwiftUI
import UIKit
#if SWIFT_PACKAGE
import LegadoCore
#endif

struct VideoQualityOption: Identifiable, Equatable {
    let id: String
    let title: String
    let peakBitRate: Double
    let height: Int
    let bandwidth: Int

    static let auto = VideoQualityOption(id: "auto", title: "自动", peakBitRate: 0, height: 0, bandwidth: 0)
}

private struct VideoAutoHideKey: Equatable {
    let token: Int
    let visible: Bool
    let playing: Bool
    let locked: Bool
    let loading: Bool
    let failed: Bool
    let scrubbing: Bool
    let sheet: Bool
}

enum VideoCacheState: Equatable {
    case none
    case downloading(Double)
    case cached
    case failed(String)
}

/// Owns video playback for `bookSourceType == 4` sources: resolves the current
/// episode's stream URL with headers, drives `AVPlayer`, persists position and
/// advances episodes. Mirrors `ReaderAudioSession`'s lifecycle so switching
/// modules or leaving the reader releases the player.
@MainActor
final class ReaderVideoSession: NSObject, ObservableObject, Identifiable, @preconcurrency AVPictureInPictureControllerDelegate {
    let id = UUID()
    let reader: ReaderViewModel
    let player = AVPlayer()
    private let library: BookLibraryModel
    private let activity: ReadingActivityModel

    @Published private(set) var chapterTitle = ""
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var isLive = false
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var qualityOptions: [VideoQualityOption] = [.auto]
    @Published private(set) var selectedQualityID = VideoQualityOption.auto.id
    @Published private(set) var currentQualityTitle = VideoQualityOption.auto.title
    @Published private(set) var isPictureInPictureActive = false
    @Published private(set) var canUsePictureInPicture = false
    @Published private(set) var cacheState: VideoCacheState = .none

    private var loadTask: Task<Void, Never>?
    private var qualityTask: Task<Void, Never>?
    private var cacheObservers: Set<AnyCancellable> = []
    private var currentStream: ResolvedVideoStream?
    private var timeObserver: Any?
    private var itemStatusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var failedObserver: NSObjectProtocol?
    private var active = false
    private var lastSavedMs = -1
    private var lastSaveDate = Date.distantPast
    private var loadGeneration = 0
    private var resumesLiveOnForeground = false
    private var pipController: AVPictureInPictureController?
    private var retainedPlayerView: UIView?
    private var viewAttached = false
    private var backgroundHandoffRequested = false
    private var restoreRequested = false
    private var pendingAutoPlay = true

    init(reader: ReaderViewModel, library: BookLibraryModel, activity: ReadingActivityModel) {
        self.reader = reader
        self.library = library
        self.activity = activity
        super.init()
    }

    var shouldContinueInBackground: Bool {
        active && errorMessage == nil && player.currentItem != nil
            && (backgroundHandoffRequested || pipController?.isPictureInPictureActive == true)
    }

    func markViewAppeared() {
        viewAttached = true
        backgroundHandoffRequested = false
        restoreRequested = false
    }

    func markViewDisappeared() {
        viewAttached = false
    }

    func attach(playerView: UIView, playerLayer: AVPlayerLayer) {
        viewAttached = true
        if retainedPlayerView === playerView, pipController != nil { return }
        if let previous = pipController {
            previous.delegate = nil
            if previous.isPictureInPictureActive { previous.stopPictureInPicture() }
        }
        retainedPlayerView = playerView
        let controller = AVPictureInPictureController(playerLayer: playerLayer)
        controller?.delegate = self
        controller?.canStartPictureInPictureAutomaticallyFromInline = false
        pipController = controller
        canUsePictureInPicture = controller != nil
        isPictureInPictureActive = false
    }

    func startPictureInPicture() {
        guard let controller = pipController, controller.isPictureInPicturePossible,
              !controller.isPictureInPictureActive else { return }
        controller.startPictureInPicture()
    }

    func togglePictureInPicture() {
        guard let controller = pipController else { return }
        if controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        } else {
            startPictureInPicture()
        }
    }

    /// 返回上一页时尝试把视频切入系统小窗，成功返回 true。
    func beginPictureInPictureForHandoff() -> Bool {
        guard let controller = pipController else { return false }
        if controller.isPictureInPictureActive {
            backgroundHandoffRequested = true
            return true
        }
        guard player.currentItem != nil, errorMessage == nil, controller.isPictureInPicturePossible else { return false }
        backgroundHandoffRequested = true
        controller.startPictureInPicture()
        return true
    }

    /// 其他媒体开始播放时暂停视频；即使视频仍在加载，也不会在就绪后自动播放。
    func pauseForOtherMedia() {
        guard active else { return }
        pendingAutoPlay = false
        let playing = player.timeControlStatus == .playing || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        if playing {
            player.pause()
            saveProgress(force: true)
        }
    }

    func notifyDetached(onFinish: (@MainActor (ReaderViewModel) -> Void)?) {
        saveProgress(force: true)
        if let onFinish {
            let reader = reader
            Task { @MainActor in onFinish(reader) }
        }
    }

    var readableIndices: [Int] {
        reader.chapters.indices.filter { !reader.chapters[$0].isVolume }
    }
    var canGoPrevious: Bool { readableIndices.contains { $0 < reader.currentIndex } }
    var canGoNext: Bool { readableIndices.contains { $0 > reader.currentIndex } }
    var episodePosition: String {
        guard let order = readableIndices.firstIndex(of: reader.currentIndex) else { return "" }
        return "第 \(order + 1) / \(readableIndices.count) 集"
    }

    func start() {
        guard !active else { return }
        active = true
        configureAudioSession()
        installObservers()
        observeCacheStore()
        load()
    }

    func stop(onFinish: (@MainActor (ReaderViewModel) -> Void)?) {
        guard active else { return }
        active = false
        resumesLiveOnForeground = false
        saveProgress(force: true)
        let controller = pipController
        pipController = nil
        controller?.delegate = nil
        if controller?.isPictureInPictureActive == true { controller?.stopPictureInPicture() }
        isPictureInPictureActive = false
        canUsePictureInPicture = false
        retainedPlayerView = nil
        backgroundHandoffRequested = false
        restoreRequested = false
        viewAttached = false
        loadTask?.cancel()
        loadTask = nil
        qualityTask?.cancel()
        qualityTask = nil
        // 只取消页面订阅，已完成的后台视频缓存任务继续在 VideoCacheStore 中运行。
        cacheObservers.removeAll()
        currentStream = nil
        qualityOptions = [.auto]
        selectedQualityID = VideoQualityOption.auto.id
        currentQualityTitle = VideoQualityOption.auto.title
        currentTime = 0
        duration = 0
        removeObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
        UIApplication.shared.isIdleTimerDisabled = false
        BackgroundMediaHub.shared.deactivateAudioSessionIfIdle()
        if let onFinish {
            let reader = reader
            Task { @MainActor in onFinish(reader) }
        }
    }

    func select(_ index: Int) {
        guard active, reader.chapters.indices.contains(index), !reader.chapters[index].isVolume else { return }
        saveProgress(force: true)
        reader.select(index: index)
        load()
    }

    func move(_ direction: Int) {
        let indices = readableIndices
        let target = direction > 0
            ? indices.first(where: { $0 > reader.currentIndex })
            : indices.last(where: { $0 < reader.currentIndex })
        if let target { select(target) }
    }

    func retry() { load() }

    // MARK: - 离线缓存与播放单

    /// 把当前集交给缓存仓库后台缓存：退出播放页后仍继续，进度会显示在顶部状态条和「整书离线」页。
    func cacheCurrent() {
        guard let stream = currentStream, let chapter = reader.currentChapter,
              stream.url.scheme?.lowercased() == "http" || stream.url.scheme?.lowercased() == "https" else { return }
        let book = reader.book
        do {
            try VideoCacheStore.shared.enqueue(stream: stream, book: book, chapter: chapter)
            refreshCacheState()
        } catch {
            cacheState = .failed(error.localizedDescription)
        }
    }

    func cancelCache() {
        guard let chapter = reader.currentChapter else { return }
        VideoCacheStore.shared.cancel(bookURL: reader.book.bookUrl, chapterURL: chapter.url)
        refreshCacheState()
    }

    func removeCachedCurrent() {
        guard let chapter = reader.currentChapter else { return }
        VideoCacheStore.shared.remove(bookURL: reader.book.bookUrl, chapterURL: chapter.url)
        VideoCacheStore.shared.clearTaskError(bookURL: reader.book.bookUrl, chapterURL: chapter.url)
        refreshCacheState()
    }

    private func observeCacheStore() {
        cacheObservers.removeAll()
        let store = VideoCacheStore.shared
        store.$tasks
            .sink { [weak self] _ in self?.refreshCacheState() }
            .store(in: &cacheObservers)
        store.$records
            .sink { [weak self] _ in self?.refreshCacheState() }
            .store(in: &cacheObservers)
    }

    private func refreshCacheState() {
        guard active, let chapter = reader.currentChapter, !chapter.isVolume else { return }
        let bookURL = reader.book.bookUrl
        if let task = VideoCacheStore.shared.task(bookURL: bookURL, chapterURL: chapter.url) {
            cacheState = .downloading(task.progress)
        } else if VideoCacheStore.shared.record(bookURL: bookURL, chapterURL: chapter.url) != nil {
            cacheState = .cached
        } else if let message = VideoCacheStore.shared.taskError(bookURL: bookURL, chapterURL: chapter.url) {
            cacheState = .failed(message)
        } else {
            cacheState = .none
        }
    }

    /// 把当前集加入视频播放单，之后在播放单里点一下即可直接播放。
    func addCurrentToPlaylist(folderID: String) throws {
        guard let chapter = reader.currentChapter else { return }
        let book = reader.book
        _ = try MediaLibraryStore.shared.addItem(
            kind: .video, folderID: folderID,
            title: chapter.title.isEmpty ? book.name : chapter.title,
            subtitle: book.name,
            identity: "\(book.bookUrl)|\(chapter.url)",
            bookURL: book.bookUrl, bookName: book.name,
            origin: book.origin == "local" ? nil : book.origin,
            chapterIndex: reader.currentIndex, chapterURL: chapter.url,
            chapterTitle: chapter.title
        )
    }

    func selectQuality(_ option: VideoQualityOption) {
        selectedQualityID = option.id
        currentQualityTitle = option.title
        // HLS uses adaptive bitrate by default (0). Capping to a variant's
        // bandwidth keeps the selected resolution while AVPlayer still adjusts
        // down when the network cannot sustain it.
        player.currentItem?.preferredPeakBitRate = option.peakBitRate
    }

    func togglePlayPause() {
        guard active else { return }
        if player.timeControlStatus == .playing || player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            pendingAutoPlay = false
            player.pause()
        } else {
            BackgroundMediaHub.shared.videoWillStart()
            pendingAutoPlay = true
            player.play()
        }
    }

    func seek(to seconds: Double) {
        guard active else { return }
        let upper = duration > 0 ? duration : seconds
        let bounded = max(0, min(seconds, upper))
        currentTime = bounded
        player.seek(to: CMTime(seconds: bounded, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func pauseForBackground() {
        let playing = player.timeControlStatus == .playing || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        resumesLiveOnForeground = isLive && playing
        player.pause()
        saveProgress(force: true)
    }

    func handleBackground() {
        if pipController?.isPictureInPictureActive == true { return }
        let playing = player.timeControlStatus == .playing || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        if playing, errorMessage == nil, let controller = pipController, controller.isPictureInPicturePossible {
            backgroundHandoffRequested = true
            controller.startPictureInPicture()
            return
        }
        pauseForBackground()
    }

    func resumeAfterBackground() {
        if pipController?.isPictureInPictureActive == true { return }
        guard active, resumesLiveOnForeground else {
            resumesLiveOnForeground = false
            return
        }
        resumesLiveOnForeground = false
        guard isLive else { return }
        if errorMessage != nil || player.currentItem == nil {
            load()
        } else {
            BackgroundMediaHub.shared.videoWillStart()
            pendingAutoPlay = true
            player.play()
        }
    }

    private func configureAudioSession() {
        BackgroundMediaHub.shared.videoWillStart()
        let session = AVAudioSession.sharedInstance()
        let options: AVAudioSession.CategoryOptions = MediaPlaybackPolicy.allowsConcurrentPlayback
            ? [.allowAirPlay, .mixWithOthers]
            : [.allowAirPlay]
        try? session.setCategory(.playback, mode: .moviePlayback, options: options)
        try? session.setActive(true)
    }

    // MARK: - Picture in Picture

    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        isPictureInPictureActive = true
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        isPictureInPictureActive = true
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        isPictureInPictureActive = false
        let handoff = backgroundHandoffRequested
        backgroundHandoffRequested = false
        guard handoff else { return }
        if viewAttached {
            pauseForBackground()
        } else {
            BackgroundMediaHub.shared.stopVideo(self)
        }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        isPictureInPictureActive = false
        let restoring = restoreRequested
        restoreRequested = false
        backgroundHandoffRequested = false
        if !restoring && !viewAttached {
            BackgroundMediaHub.shared.stopVideo(self)
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping @Sendable (Bool) -> Void
    ) {
        restoreRequested = true
        if !viewAttached {
            BackgroundMediaHub.shared.requestReopenVideo(self)
        }
        completionHandler(true)
    }

    private func installObservers() {
        let interval = CMTime(seconds: 1, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in self?.tick(time) }
        }
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let status = player.timeControlStatus
            Task { @MainActor [weak self] in
                self?.isPlaying = status == .playing
                self?.isBuffering = status == .waitingToPlayAtSpecifiedRate
                UIApplication.shared.isIdleTimerDisabled = status == .playing || status == .waitingToPlayAtSpecifiedRate
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            let item = note.object as? AVPlayerItem
            Task { @MainActor [weak self] in
                guard let self, let item, item === self.player.currentItem else { return }
                self.episodeDidFinish()
            }
        }
        failedObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            let item = note.object as? AVPlayerItem
            Task { @MainActor [weak self] in
                guard let self, let item, item === self.player.currentItem else { return }
                self.errorMessage = error?.localizedDescription ?? "视频播放中断，请重试。"
            }
        }
    }

    private func removeObservers() {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        if let failedObserver { NotificationCenter.default.removeObserver(failedObserver) }
        failedObserver = nil
    }

    private func tick(_ time: CMTime) {
        guard active else { return }
        if let item = player.currentItem {
            if item.status == .readyToPlay {
                let rawDuration = item.duration.seconds
                let live = !(rawDuration.isFinite && rawDuration > 0)
                if live != isLive { isLive = live }
                let resolvedDuration = live ? 0 : rawDuration
                if abs(resolvedDuration - duration) > 0.05 { duration = resolvedDuration }
            } else if item.status == .failed, errorMessage == nil {
                errorMessage = item.error?.localizedDescription ?? "视频加载失败。"
            }
        }
        let seconds = time.seconds
        if seconds.isFinite, seconds >= 0 {
            if abs(seconds - currentTime) > 0.15 { currentTime = seconds }
            if !isLive {
                let now = Date()
                if now.timeIntervalSince(lastSaveDate) >= 5 {
                    lastSaveDate = now
                    persist(position: Int((seconds * 1000).rounded()), force: false)
                }
            }
        }
    }

    private func episodeDidFinish() {
        guard active else { return }
        saveProgress(force: true)
        if canGoNext {
            let indices = readableIndices
            if let target = indices.first(where: { $0 > reader.currentIndex }) { select(target) }
        } else {
            isPlaying = false
        }
    }

    private func load() {
        loadTask?.cancel()
        loadGeneration &+= 1
        let generation = loadGeneration
        errorMessage = nil
        isLive = false
        lastSavedMs = -1
        currentTime = 0
        duration = 0
        guard let chapter = reader.currentChapter, !chapter.isVolume else {
            errorMessage = "目录中没有可播放的章节。"
            return
        }
        chapterTitle = chapter.title
        isLoading = true
        let source = reader.imageSource
        refreshCacheState()
        loadTask = Task { [weak self, reader] in
            do {
                // 本地导入的视频直接使用文件 URL 播放，不走书源规则解析。
                if reader.book.origin == "local", let localURL = URL(string: chapter.url), localURL.isFileURL {
                    guard let self, self.active, generation == self.loadGeneration else { return }
                    let stream = ResolvedVideoStream(url: localURL, headers: [:])
                    self.startPlayback(stream: stream, resumeMilliseconds: max(reader.requestedPosition, 0))
                    return
                }
                // 已缓存的视频优先使用本地副本，断网或源站失效时也能观看。
                if let cached = await VideoCacheStore.shared.localStream(bookURL: reader.book.bookUrl, chapterURL: chapter.url) {
                    guard let self, self.active, generation == self.loadGeneration else { return }
                    self.cacheState = .cached
                    self.startPlayback(stream: cached, resumeMilliseconds: max(reader.requestedPosition, 0))
                    return
                }
                let report = try await reader.loadVideoChapter()
                try Task.checkCancellation()
                guard let self, self.active, generation == self.loadGeneration else { return }
                let content = report.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if content.isEmpty {
                    let message = report.diagnostics.first(where: { $0.severity == .error })?.message
                    self.finishLoading(error: message ?? "书源未返回视频地址。")
                    return
                }
                let stream = try await VideoSourceResolver().resolve(
                    rawContent: content,
                    chapter: chapter,
                    book: reader.book,
                    source: source,
                    posterURL: report.supplementalContent
                )
                try Task.checkCancellation()
                guard self.active, generation == self.loadGeneration else { return }
                self.startPlayback(stream: stream, resumeMilliseconds: max(reader.requestedPosition, 0))
            } catch is CancellationError {
            } catch {
                guard let self, self.active, generation == self.loadGeneration else { return }
                self.finishLoading(error: error.localizedDescription)
            }
        }
    }

    private func finishLoading(error: String?) {
        isLoading = false
        errorMessage = error
    }

    private func startPlayback(stream: ResolvedVideoStream, resumeMilliseconds: Int) {
        currentStream = stream
        isLoading = false
        errorMessage = nil
        currentTime = 0
        duration = 0
        pendingAutoPlay = true
        let options: [String: Any] = stream.headers.isEmpty ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": stream.headers]
        let asset = AVURLAsset(url: stream.url, options: options)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 5
        item.preferredPeakBitRate = 0
        item.preferredMaximumResolution = .zero
        qualityTask?.cancel()
        qualityTask = nil
        qualityOptions = [.auto]
        selectedQualityID = VideoQualityOption.auto.id
        currentQualityTitle = VideoQualityOption.auto.title
        itemStatusObservation?.invalidate()
        itemStatusObservation = item.observe(\.status, options: [.new, .initial]) { [weak self] item, _ in
            let status = item.status
            let error = item.error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, self.active, item === self.player.currentItem else { return }
                switch status {
                case .readyToPlay:
                    self.isLoading = false
                    let rawDuration = item.duration.seconds
                    let live = !(rawDuration.isFinite && rawDuration > 0)
                    self.isLive = live
                    self.duration = live ? 0 : rawDuration
                    if live, self.pendingAutoPlay {
                        BackgroundMediaHub.shared.videoWillStart()
                        self.player.play()
                    }
                case .failed:
                    self.isLoading = false
                    self.errorMessage = error ?? "视频加载失败。"
                default:
                    break
                }
            }
        }
        player.replaceCurrentItem(with: item)
        isLoading = true
        qualityTask = Task { [weak self] in
            await self?.loadQualities(from: stream)
        }
        Task { [weak self] in
            // Wait for the item to become ready before seeking and playing so
            // HLS streams start at the saved position instead of the beginning.
            for _ in 0..<150 {
                guard let self, self.active, self.player.currentItem === item else { return }
                if item.status == .readyToPlay { break }
                if item.status == .failed { return }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard let self, self.active, self.player.currentItem === item, item.status == .readyToPlay else { return }
            let rawDuration = item.duration.seconds
            let live = !(rawDuration.isFinite && rawDuration > 0)
            self.isLive = live
            self.duration = live ? 0 : rawDuration
            if !live, resumeMilliseconds > 1000, !stream.url.absoluteString.lowercased().hasSuffix(".mpd") {
                let target = min(Double(resumeMilliseconds) / 1000, max(rawDuration - 2, 0))
                if target > 0 {
                    await self.player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                }
            }
            self.isLoading = false
            if self.pendingAutoPlay {
                BackgroundMediaHub.shared.videoWillStart()
                self.player.play()
            }
        }
    }

    private func loadQualities(from stream: ResolvedVideoStream) async {
        let lowercased = stream.url.absoluteString.lowercased()
        guard lowercased.hasPrefix("http"), lowercased.contains(".m3u8") else { return }
        var request = URLRequest(url: stream.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("bytes=0-262143", forHTTPHeaderField: "Range")
        for (name, value) in stream.headers { request.setValue(value, forHTTPHeaderField: name) }
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            try Task.checkCancellation()
            guard data.count <= 512 * 1_024,
                  let text = String(data: data, encoding: .utf8),
                  text.contains("#EXTM3U"), text.contains("#EXT-X-STREAM-INF") else { return }
            let options = Self.parseQualities(text)
            guard options.count > 1, active else { return }
            qualityOptions = [.auto] + options
            selectedQualityID = VideoQualityOption.auto.id
            currentQualityTitle = VideoQualityOption.auto.title
            player.currentItem?.preferredPeakBitRate = 0
        } catch {
            // Quality probing is best-effort; adaptive playback continues.
        }
    }

    private static func parseQualities(_ text: String) -> [VideoQualityOption] {
        var options: [VideoQualityOption] = []
        var seen = Set<String>()
        var titles = Set<String>()
        var pending: (bandwidth: Int, width: Int, height: Int, name: String?)?
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                let attributes = String(line.dropFirst("#EXT-X-STREAM-INF:".count))
                var bandwidth = 0
                var width = 0
                var height = 0
                var name: String?
                for field in splitAttributes(attributes) {
                    let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                    guard pair.count == 2 else { continue }
                    let key = pair[0].trimmingCharacters(in: .whitespaces).uppercased()
                    let value = pair[1].trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                    switch key {
                    case "BANDWIDTH":
                        bandwidth = Int(value) ?? 0
                    case "RESOLUTION":
                        let parts = value.lowercased().split(whereSeparator: { $0 == "x" || $0 == "*" })
                        if parts.count == 2 {
                            width = Int(parts[0]) ?? 0
                            height = Int(parts[1]) ?? 0
                        }
                    case "NAME":
                        if !value.isEmpty { name = value }
                    default:
                        break
                    }
                }
                pending = (bandwidth, width, height, name)
            } else if !line.isEmpty, !line.hasPrefix("#"), let variant = pending {
                pending = nil
                let identifier = "\(variant.bandwidth)-\(variant.width)-\(variant.height)-\(variant.name ?? "")"
                guard seen.insert(identifier).inserted else { continue }
                let baseTitle: String
                if variant.height > 0 {
                    baseTitle = "\(variant.height)P"
                } else if let name = variant.name {
                    baseTitle = name
                } else if variant.bandwidth > 0 {
                    baseTitle = "\(max(variant.bandwidth / 1_000, 1)) kbps"
                } else {
                    baseTitle = "线路 \(options.count + 1)"
                }
                var title = baseTitle
                if titles.contains(title) {
                    let rate = variant.bandwidth > 0 ? " · \(max(variant.bandwidth / 1_000, 1))k" : " · \(options.count + 1)"
                    title = baseTitle + rate
                }
                titles.insert(title)
                options.append(VideoQualityOption(id: identifier, title: title,
                                                  peakBitRate: Double(variant.bandwidth),
                                                  height: variant.height, bandwidth: variant.bandwidth))
            }
        }
        return options.sorted { lhs, rhs in
            if lhs.height != rhs.height { return lhs.height > rhs.height }
            return lhs.bandwidth > rhs.bandwidth
        }
    }

    private static func splitAttributes(_ text: String) -> [String] {
        var fields: [String] = []
        var current = ""
        var inQuotes = false
        for character in text {
            if character == "\"" {
                inQuotes.toggle()
                current.append(character)
                continue
            }
            if character == ",", !inQuotes {
                fields.append(current)
                current = ""
                continue
            }
            current.append(character)
        }
        if !current.isEmpty { fields.append(current) }
        return fields.filter { !$0.isEmpty }
    }

    private func saveProgress(force: Bool = false) {
        guard !isLive else { return }
        let rawDuration = player.currentItem?.duration.seconds ?? duration
        guard rawDuration.isFinite, rawDuration > 0 else { return }
        let seconds = player.currentTime().seconds
        guard seconds.isFinite, seconds >= 0 else { return }
        persist(position: Int((seconds * 1000).rounded()), force: force)
    }

    /// Throttle duplicate writes but always persist explicit checkpoints.
    private func persist(position: Int, force: Bool) {
        guard !isLive, position > 0, let chapter = reader.currentChapter, !chapter.isVolume else { return }
        if !force, abs(position - lastSavedMs) < 500 { return }
        lastSavedMs = position
        let book = reader.book
        Task { [library] in
            await library.updateProgress(for: book, chapter: chapter, position: position)
        }
    }
}

/// Bare `AVPlayerLayer` surface: unlike `VideoPlayer`, it exposes no system
/// transport controls, so the reader can show a single custom overlay (with
/// auto-hide and screen lock) instead of stacking two control bars.
private struct VideoPlayerSurface: UIViewRepresentable {
    let session: ReaderVideoSession

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.backgroundColor = .black
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = session.player
        session.attach(playerView: view, playerLayer: view.playerLayer)
        return view
    }

    func updateUIView(_ view: PlayerView, context: Context) {
        if view.playerLayer.player !== session.player { view.playerLayer.player = session.player }
    }

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as? AVPlayerLayer ?? AVPlayerLayer() }
    }
}

struct ReaderVideoView: View {
    @StateObject private var session: ReaderVideoSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @State private var showsEpisodes = false
    @State private var controlsVisible = true
    @State private var isLocked = false
    @State private var lockHintVisible = false
    @State private var isScrubbing = false
    @State private var scrubTime: Double = 0
    @State private var interactionToken = 0
    @State private var showsAddToPlaylist = false
    private let onFinish: (@MainActor (ReaderViewModel) -> Void)?

    init(model: ReaderViewModel, library: BookLibraryModel, activity: ReadingActivityModel,
         onFinish: (@MainActor (ReaderViewModel) -> Void)? = nil) {
        _session = StateObject(wrappedValue: ReaderVideoSession(reader: model, library: library, activity: activity))
        self.onFinish = onFinish
    }

    init(session: ReaderVideoSession, onFinish: (@MainActor (ReaderViewModel) -> Void)? = nil) {
        _session = StateObject(wrappedValue: session)
        self.onFinish = onFinish
    }

    var body: some View {
        GeometryReader { proxy in
            let landscape = proxy.size.width > proxy.size.height
            ZStack {
                Color.black.ignoresSafeArea()
                playerArea
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { handleSurfaceTap() }
                if isLocked {
                    lockedOverlay
                } else if controlsVisible {
                    controlsOverlay(landscape: landscape)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: controlsVisible)
            .animation(.easeInOut(duration: 0.2), value: isLocked)
            .onChange(of: landscape) { _ in
                interactionToken &+= 1
            }
        }
        .background(Color.black.ignoresSafeArea())
        .navigationBarHidden(true)
        .navigationBarBackButtonHidden(true)
        .readingTabBarHidden()
        .statusBarHidden(true)
        .readingHomeIndicatorHidden(true)
        .onAppear {
            session.markViewAppeared()
            BackgroundMediaHub.shared.attachVideoView(session)
            session.start()
            ReaderScreenOrientation.beginVideoOrientation()
        }
        .onDisappear {
            ReaderScreenOrientation.endVideoOrientation()
            session.markViewDisappeared()
            BackgroundMediaHub.shared.detachVideoView(session, onFinish: onFinish)
        }
        .onChange(of: phase) { phase in
            if phase == .background { session.handleBackground() }
            else if phase == .active { session.resumeAfterBackground() }
        }
        .onChange(of: session.chapterTitle) { _ in
            isScrubbing = false
            scrubTime = 0
            showControls()
        }
        .onChange(of: session.errorMessage) { message in
            if message != nil { showControls() }
        }
        .sheet(isPresented: $showsEpisodes) { episodeList }
        .sheet(isPresented: $showsAddToPlaylist) {
            AddToPlaylistSheet(kind: .video, title: session.chapterTitle.isEmpty ? session.reader.book.name : session.chapterTitle) { folder in
                try session.addCurrentToPlaylist(folderID: folder.id)
            }
        }
        .task(id: autoHideKey) {
            guard controlsVisible, !isLocked, session.isPlaying, !isScrubbing, !showsEpisodes,
                  session.errorMessage == nil, !session.isLoading else { return }
            do { try await Task.sleep(nanoseconds: 4_000_000_000) } catch { return }
            guard !Task.isCancelled, !isLocked, session.isPlaying, !isScrubbing, !showsEpisodes else { return }
            withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = false }
        }
        .accessibilityIdentifier("reader.video")
    }

    private var autoHideKey: VideoAutoHideKey {
        VideoAutoHideKey(token: interactionToken, visible: controlsVisible, playing: session.isPlaying,
                         locked: isLocked, loading: session.isLoading, failed: session.errorMessage != nil,
                         scrubbing: isScrubbing, sheet: showsEpisodes)
    }

    private var displayTime: Double {
        isScrubbing ? scrubTime : session.currentTime
    }

    private var scrubBinding: Binding<Double> {
        Binding(get: { displayTime }, set: { value in scrubTime = value })
    }

    private func handleSurfaceTap() {
        guard !isLocked, !showsEpisodes else { return }
        withAnimation(.easeInOut(duration: 0.2)) { controlsVisible.toggle() }
        interactionToken &+= 1
    }

    private func showControls() {
        guard !isLocked else { return }
        if !controlsVisible {
            withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = true }
        }
        interactionToken &+= 1
    }

    private func lockScreen() {
        withAnimation(.easeInOut(duration: 0.2)) {
            isLocked = true
            controlsVisible = false
            lockHintVisible = false
        }
    }

    private func unlockScreen() {
        withAnimation(.easeInOut(duration: 0.2)) {
            isLocked = false
            controlsVisible = true
            lockHintVisible = false
        }
        interactionToken &+= 1
    }

    private func toggleOrientation(landscape: Bool) {
        ReaderScreenOrientation.toggleVideoOrientation(landscape: landscape)
        interactionToken &+= 1
    }

    private func timeText(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3_600
        let minutes = (total % 3_600) / 60
        let remainder = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remainder)
        }
        return String(format: "%02d:%02d", minutes, remainder)
    }

    // MARK: - Overlays

    /// Locked state: a transparent full-screen layer swallows stray touches so
    /// nothing beneath (seek bar, episode list, exit) can be triggered by
    /// accident; only the lock button unlocks.
    private var lockedOverlay: some View {
        ZStack {
            Color.black.opacity(0.001)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.15)) { lockHintVisible = true }
                }
            if lockHintVisible {
                Text("屏幕已锁定，点击锁图标解锁")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color.black.opacity(0.68), in: Capsule())
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
            HStack {
                Spacer(minLength: 0)
                Button { unlockScreen() } label: {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(Color.black.opacity(0.55), in: Circle())
                        .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 0.5))
                        .contentShape(Circle())
                }
                .accessibilityLabel("解锁屏幕")
                .padding(.trailing, 16)
            }
        }
        .task(id: lockHintVisible) {
            guard lockHintVisible else { return }
            do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) { lockHintVisible = false }
        }
    }

    private func controlsOverlay(landscape: Bool) -> some View {
        ZStack {
            VStack(spacing: 0) {
                LinearGradient(colors: [Color.black.opacity(0.72), Color.black.opacity(0)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: landscape ? 84 : 104)
                    .allowsHitTesting(false)
                Spacer(minLength: 0)
                LinearGradient(colors: [Color.black.opacity(0), Color.black.opacity(0.78)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: landscape ? 128 : 180)
                    .allowsHitTesting(false)
            }
            .ignoresSafeArea()
            VStack(spacing: 0) {
                topBar(landscape: landscape)
                Spacer(minLength: 0)
                if session.isBuffering, session.errorMessage == nil {
                    ProgressView()
                        .tint(.white)
                        .accessibilityLabel("缓冲中")
                }
                Spacer(minLength: 0)
                bottomBar(landscape: landscape)
            }
            if session.errorMessage == nil, !session.isLoading {
                Button {
                    session.togglePlayPause()
                    showControls()
                } label: {
                    Image(systemName: session.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 25, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 62, height: 62)
                        .background(Color.black.opacity(0.4), in: Circle())
                        .overlay(Circle().stroke(.white.opacity(0.22), lineWidth: 0.5))
                        .contentShape(Circle())
                }
                .accessibilityLabel(session.isPlaying ? "暂停" : "播放")
            }
        }
    }

    private func topBar(landscape: Bool) -> some View {
        HStack(spacing: 10) {
            circleButton(systemName: "chevron.backward", label: "返回") {
                _ = session.beginPictureInPictureForHandoff()
                dismiss()
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(session.reader.book.name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(session.chapterTitle.isEmpty ? session.reader.book.name : session.chapterTitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .allowsHitTesting(false)
            if session.isLive {
                Text("直播")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.red.opacity(0.85), in: Capsule())
                    .accessibilityLabel("直播")
            }
            cacheBadge
            if session.qualityOptions.count > 1 {
                qualityMenu
            }
            videoMenu
            if session.canUsePictureInPicture {
                circleButton(systemName: session.isPictureInPictureActive ? "pip.exit" : "pip.enter",
                             label: session.isPictureInPictureActive ? "退出小窗播放" : "小窗播放") {
                    session.togglePictureInPicture()
                }
            }
            circleButton(systemName: "lock.open.fill", label: "锁定屏幕") { lockScreen() }
            circleButton(
                systemName: landscape ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                label: landscape ? "退出全屏" : "全屏播放"
            ) { toggleOrientation(landscape: landscape) }
        }
        .padding(.horizontal, landscape ? 20 : 14)
        .padding(.top, landscape ? 8 : 8)
        .padding(.bottom, 8)
    }

    @ViewBuilder private var cacheBadge: some View {
        switch session.cacheState {
        case .cached:
            Text("已缓存")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(ReadingTheme.accent.opacity(0.85), in: Capsule())
                .accessibilityLabel("已缓存到本地")
        case .downloading(let progress):
            Text("缓存 \(Int((progress * 100).rounded()))%")
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.18), in: Capsule())
                .accessibilityLabel("正在缓存 \(Int((progress * 100).rounded()))%")
        default:
            EmptyView()
        }
    }

    private var videoMenu: some View {
        Menu {
            switch session.cacheState {
            case .downloading:
                Button("取消缓存", systemImage: "xmark.circle", role: .destructive) { session.cancelCache() }
            case .cached:
                Button("删除离线缓存", systemImage: "trash", role: .destructive) { session.removeCachedCurrent() }
            case .none, .failed:
                Button("缓存本集", systemImage: "arrow.down.circle") { session.cacheCurrent() }
            }
            if case .failed(let message) = session.cacheState {
                Text(message)
            }
            Divider()
            Button("加入视频播放单", systemImage: "text.badge.plus") { showsAddToPlaylist = true }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(.white.opacity(0.14), in: Circle())
                .contentShape(Circle())
        }
        .accessibilityLabel("缓存、加入播放单")
    }

    private var qualityMenu: some View {
        Menu {
            ForEach(session.qualityOptions) { option in
                Button {
                    session.selectQuality(option)
                    showControls()
                } label: {
                    if option.id == session.selectedQualityID {
                        Label(option.title, systemImage: "checkmark")
                    } else {
                        Text(option.title)
                    }
                }
            }
        } label: {
            Text(session.currentQualityTitle)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(.white.opacity(0.14), in: Capsule())
                .contentShape(Capsule())
        }
        .accessibilityLabel("清晰度 \(session.currentQualityTitle)")
    }

    private func circleButton(systemName: String, label: String, action: @escaping () -> Void) -> some View {
        Button {
            showControls()
            action()
        } label: {
            Image(systemName: systemName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(.white.opacity(0.14), in: Circle())
                .contentShape(Circle())
        }
        .accessibilityLabel(label)
    }

    private func bottomBar(landscape: Bool) -> some View {
        VStack(spacing: 8) {
            if session.isLive {
                HStack(spacing: 6) {
                    Circle().fill(Color.red).frame(width: 6, height: 6)
                    Text("直播中")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.85))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else if session.duration > 0 {
                HStack(spacing: 10) {
                    Text(timeText(displayTime))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(minWidth: 44, alignment: .trailing)
                    Slider(value: scrubBinding, in: 0...max(session.duration, 1), onEditingChanged: { editing in
                        if editing {
                            scrubTime = session.currentTime
                            isScrubbing = true
                            showControls()
                        } else {
                            isScrubbing = false
                            session.seek(to: scrubTime)
                            showControls()
                        }
                    })
                    .tint(.white)
                    .accessibilityLabel("播放进度")
                    Text(timeText(session.duration))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(minWidth: 44, alignment: .leading)
                }
            }
            HStack(spacing: 8) {
                transportButton(systemName: "backward.end.fill", title: "上一集", enabled: session.canGoPrevious) {
                    session.move(-1)
                    showControls()
                }
                transportButton(systemName: "forward.end.fill", title: "下一集", enabled: session.canGoNext) {
                    session.move(1)
                    showControls()
                }
                Button {
                    showControls()
                    showsEpisodes = true
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: "list.bullet")
                            .font(.system(size: 15, weight: .semibold))
                        Text(session.episodePosition.isEmpty ? "选集" : session.episodePosition)
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("选集")
            }
        }
        .padding(.horizontal, landscape ? 20 : 14)
        .padding(.top, 8)
        .padding(.bottom, landscape ? 6 : 8)
    }

    private func transportButton(systemName: String, title: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: systemName)
                    .font(.system(size: 15, weight: .semibold))
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(title)
    }

    // MARK: - Player surface

    private var playerArea: some View {
        ZStack {
            VideoPlayerSurface(session: session)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let error = session.errorMessage {
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(.white.opacity(0.85))
                    Text(error)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                        .lineLimit(6)
                        .padding(.horizontal, 28)
                    HStack(spacing: 12) {
                        Button("重试") {
                            session.retry()
                            showControls()
                        }
                        .buttonStyle(.borderedProminent)
                        if let url = episodeWebURL {
                            Button("用浏览器打开") { openURL(url) }
                                .buttonStyle(.bordered)
                        }
                    }
                }
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.85))
            } else if session.isLoading {
                VStack(spacing: 12) {
                    ProgressView().tint(.white)
                    Text("正在解析视频地址…")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.75))
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 18)
                .background(Color.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var episodeWebURL: URL? {
        guard let chapter = session.reader.currentChapter, !chapter.url.isEmpty else { return nil }
        return URL(string: chapter.url)
    }

    private var episodeList: some View {
        NavigationView {
            List {
                ForEach(session.readableIndices, id: \.self) { index in
                    let chapter = session.reader.chapters[index]
                    Button {
                        showsEpisodes = false
                        if index != session.reader.currentIndex { session.select(index) }
                    } label: {
                        HStack(spacing: 10) {
                            Text(chapter.title)
                                .lineLimit(2)
                                .foregroundStyle(index == session.reader.currentIndex ? ReadingTheme.accent : Color.primary)
                            Spacer(minLength: 0)
                            if index == session.reader.currentIndex {
                                Image(systemName: "waveform")
                                    .font(.caption)
                                    .foregroundStyle(ReadingTheme.accent)
                            }
                        }
                        .frame(minHeight: 40)
                    }
                    .buttonStyle(.plain)
                }
            }
            .listStyle(.plain)
            .navigationTitle("选集 · \(session.reader.book.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { showsEpisodes = false }
                }
            }
        }
        .onDisappear { showControls() }
    }
}
