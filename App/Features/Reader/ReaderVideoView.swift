import AVFoundation
import AVKit
import SwiftUI
import UIKit
#if SWIFT_PACKAGE
import LegadoCore
#endif

private struct VideoQualityOption: Identifiable, Equatable {
    let id: String
    let title: String
    let peakBitRate: Double
    let height: Int
    let bandwidth: Int

    static let auto = VideoQualityOption(id: "auto", title: "自动", peakBitRate: 0, height: 0, bandwidth: 0)
}

/// Owns video playback for `bookSourceType == 4` sources: resolves the current
/// episode's stream URL with headers, drives `AVPlayer`, persists position and
/// advances episodes. Mirrors `ReaderAudioSession`'s lifecycle so switching
/// modules or leaving the reader releases the player.
@MainActor
private final class ReaderVideoSession: ObservableObject {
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
    @Published private(set) var qualityOptions: [VideoQualityOption] = [.auto]
    @Published private(set) var selectedQualityID = VideoQualityOption.auto.id
    @Published private(set) var currentQualityTitle = VideoQualityOption.auto.title

    private var loadTask: Task<Void, Never>?
    private var qualityTask: Task<Void, Never>?
    private var timeObserver: Any?
    private var itemStatusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var failedObserver: NSObjectProtocol?
    private var active = false
    private var lastSavedMs = -1
    private var lastSaveDate = Date.distantPast
    private var loadGeneration = 0

    init(reader: ReaderViewModel, library: BookLibraryModel, activity: ReadingActivityModel) {
        self.reader = reader
        self.library = library
        self.activity = activity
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
        load()
    }

    func stop(onFinish: (@MainActor (ReaderViewModel) -> Void)?) {
        guard active else { return }
        active = false
        saveProgress(force: true)
        loadTask?.cancel()
        loadTask = nil
        qualityTask?.cancel()
        qualityTask = nil
        qualityOptions = [.auto]
        selectedQualityID = VideoQualityOption.auto.id
        currentQualityTitle = VideoQualityOption.auto.title
        removeObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
        UIApplication.shared.isIdleTimerDisabled = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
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

    func selectQuality(_ option: VideoQualityOption) {
        selectedQualityID = option.id
        currentQualityTitle = option.title
        // HLS uses adaptive bitrate by default (0). Capping to a variant's
        // bandwidth keeps the selected resolution while AVPlayer still adjusts
        // down when the network cannot sustain it.
        player.currentItem?.preferredPeakBitRate = option.peakBitRate
    }

    func pauseForBackground() {
        player.pause()
        saveProgress(force: true)
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
        try? session.setActive(true)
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
            let duration = item.duration.seconds
            let live = !(duration.isFinite && duration > 0)
            if live != isLive { isLive = live }
            if item.status == .failed {
                let message = item.error?.localizedDescription ?? "视频加载失败。"
                if errorMessage != message { errorMessage = message }
            }
        }
        let seconds = time.seconds
        if seconds.isFinite, seconds >= 0 {
            let now = Date()
            if now.timeIntervalSince(lastSaveDate) >= 5 {
                lastSaveDate = now
                persist(position: Int((seconds * 1000).rounded()), force: false)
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
        guard let chapter = reader.currentChapter, !chapter.isVolume else {
            errorMessage = "目录中没有可播放的章节。"
            return
        }
        chapterTitle = chapter.title
        isLoading = true
        let source = reader.imageSource
        loadTask = Task { [weak self, reader] in
            do {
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
        isLoading = false
        errorMessage = nil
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
                    let duration = item.duration.seconds
                    self.isLive = !(duration.isFinite && duration > 0)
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
            for _ in 0..<40 {
                guard let self, self.active, self.player.currentItem === item else { return }
                if item.status == .readyToPlay { break }
                if item.status == .failed { return }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard let self, self.active, self.player.currentItem === item, item.status == .readyToPlay else { return }
            if resumeMilliseconds > 1000, !stream.url.absoluteString.lowercased().hasSuffix(".mpd") {
                let duration = item.duration.seconds
                let target = duration.isFinite ? min(Double(resumeMilliseconds) / 1000, max(duration - 2, 0)) : Double(resumeMilliseconds) / 1000
                await self.player.seek(to: CMTime(seconds: max(target, 0), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            }
            self.isLoading = false
            self.player.play()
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
        let seconds = player.currentTime().seconds
        guard seconds.isFinite, seconds >= 0 else { return }
        persist(position: Int((seconds * 1000).rounded()), force: force)
    }

    /// Throttle duplicate writes but always persist explicit checkpoints.
    private func persist(position: Int, force: Bool) {
        guard position > 0, let chapter = reader.currentChapter, !chapter.isVolume else { return }
        if !force, abs(position - lastSavedMs) < 500 { return }
        lastSavedMs = position
        let book = reader.book
        Task { [library] in
            await library.updateProgress(for: book, chapter: chapter, position: position)
        }
    }
}

struct ReaderVideoView: View {
    @StateObject private var session: ReaderVideoSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @State private var showsEpisodes = false
    private let onFinish: (@MainActor (ReaderViewModel) -> Void)?

    init(model: ReaderViewModel, library: BookLibraryModel, activity: ReadingActivityModel,
         onFinish: (@MainActor (ReaderViewModel) -> Void)? = nil) {
        _session = StateObject(wrappedValue: ReaderVideoSession(reader: model, library: library, activity: activity))
        self.onFinish = onFinish
    }

    var body: some View {
        GeometryReader { proxy in
            let landscape = proxy.size.width > proxy.size.height
            ZStack {
                Color.black.ignoresSafeArea()
                if landscape {
                    playerArea
                        .ignoresSafeArea()
                    VStack(spacing: 0) {
                        topBar(landscape: true)
                            .background(
                                LinearGradient(colors: [Color.black.opacity(0.72), Color.black.opacity(0)],
                                               startPoint: .top, endPoint: .bottom)
                            )
                        Spacer(minLength: 0)
                    }
                } else {
                    VStack(spacing: 0) {
                        topBar(landscape: false)
                        playerArea
                        bottomBar
                    }
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear {
            session.start()
            ReaderScreenOrientation.beginVideoOrientation()
        }
        .onDisappear {
            ReaderScreenOrientation.endVideoOrientation()
            session.stop(onFinish: onFinish)
        }
        .onChange(of: phase) { phase in
            if phase == .background { session.pauseForBackground() }
        }
        .sheet(isPresented: $showsEpisodes) { episodeList }
        .accessibilityIdentifier("reader.video")
    }

    private func topBar(landscape: Bool) -> some View {
        HStack(spacing: 10) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.backward")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(.white.opacity(0.14), in: Circle())
                    .contentShape(Circle())
            }
            .accessibilityLabel("返回")
            VStack(alignment: .leading, spacing: 2) {
                Text(session.reader.book.name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(session.chapterTitle.isEmpty ? session.reader.book.name : session.chapterTitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if session.isLive {
                Text("直播")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.red.opacity(0.85), in: Capsule())
                    .accessibilityLabel("直播")
            }
            if session.qualityOptions.count > 1 {
                Menu {
                    ForEach(session.qualityOptions) { option in
                        Button {
                            session.selectQuality(option)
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
            Button {
                ReaderScreenOrientation.toggleVideoOrientation(landscape: landscape)
            } label: {
                Image(systemName: landscape ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(.white.opacity(0.14), in: Circle())
                    .contentShape(Circle())
            }
            .accessibilityLabel(landscape ? "切换竖屏" : "切换横屏")
            Button { showsEpisodes = true } label: {
                Label("选集", systemImage: "list.bullet")
                    .labelStyle(.iconOnly)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(.white.opacity(0.14), in: Circle())
                    .contentShape(Circle())
            }
            .accessibilityLabel("选集")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var playerArea: some View {
        ZStack {
            VideoPlayer(player: session.player)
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
                        Button("重试") { session.retry() }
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

    private var bottomBar: some View {
        HStack(spacing: 8) {
            Button { session.move(-1) } label: {
                Label("上一集", systemImage: "backward.end.fill")
                    .font(.system(size: 14, weight: .medium))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .disabled(!session.canGoPrevious)
            .opacity(session.canGoPrevious ? 1 : 0.35)

            Button { showsEpisodes = true } label: {
                Text(session.episodePosition.isEmpty ? "选集" : session.episodePosition)
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(minWidth: 108, minHeight: 44)
            }

            Button { session.move(1) } label: {
                Label("下一集", systemImage: "forward.end.fill")
                    .font(.system(size: 14, weight: .medium))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .disabled(!session.canGoNext)
            .opacity(session.canGoNext ? 1 : 0.35)
        }
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .padding(.horizontal, 14)
        .padding(.top, 4)
        .padding(.bottom, 6)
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
    }
}
