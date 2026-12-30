import AVFoundation
import Foundation
import SwiftUI
import UIKit
#if SWIFT_PACKAGE
import LegadoCore
#endif

private struct RSSVideoAutoHideKey: Equatable {
    let token: Int
    let visible: Bool
    let playing: Bool
    let loading: Bool
    let failed: Bool
    let scrubbing: Bool
}

/// Native player for RSS sources whose `type == 2` (video/live). Android opens
/// `VideoPlayerActivity` for these articles; playing them inside WKWebView loses
/// HLS live handling, request headers and full-screen controls.
@MainActor
private final class RSSVideoSession: ObservableObject {
    let article: RssArticle
    let source: RssSource
    let player = AVPlayer()
    private let library: RSSLibraryModel

    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var isLive = false
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0

    private var loadTask: Task<Void, Never>?
    private var timeObserver: Any?
    private var itemStatusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var failedObserver: NSObjectProtocol?
    private var active = false
    private var loadGeneration = 0
    private var lastSavedMs = -1
    private var lastSaveDate = Date.distantPast
    private var resumesLiveOnForeground = false

    init(article: RssArticle, source: RssSource, library: RSSLibraryModel) {
        self.article = article
        self.source = source
        self.library = library
    }

    func start() {
        guard !active else { return }
        active = true
        configureAudioSession()
        installObservers()
        load()
    }

    func stop() {
        guard active else { return }
        active = false
        savePosition(force: true)
        loadTask?.cancel()
        loadTask = nil
        removeObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
        UIApplication.shared.isIdleTimerDisabled = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func retry() { load() }

    func togglePlayPause() {
        guard active else { return }
        if player.timeControlStatus == .playing || player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            player.pause()
        } else {
            player.play()
        }
    }

    func seek(to seconds: Double) {
        guard active, !isLive, duration > 0 else { return }
        let bounded = max(0, min(seconds, duration))
        currentTime = bounded
        player.seek(to: CMTime(seconds: bounded, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func pauseForBackground() {
        let playing = player.timeControlStatus == .playing || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        resumesLiveOnForeground = isLive && playing
        player.pause()
        savePosition(force: true)
    }

    func resumeAfterBackground() {
        guard active, resumesLiveOnForeground else {
            resumesLiveOnForeground = false
            return
        }
        resumesLiveOnForeground = false
        guard isLive else { return }
        if errorMessage != nil || player.currentItem == nil {
            load()
        } else {
            player.play()
        }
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
                guard let self else { return }
                self.isPlaying = status == .playing
                self.isBuffering = status == .waitingToPlayAtSpecifiedRate
                UIApplication.shared.isIdleTimerDisabled = self.active && (status == .playing || status == .waitingToPlayAtSpecifiedRate)
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            let item = note.object as? AVPlayerItem
            Task { @MainActor [weak self] in
                guard let self, let item, item === self.player.currentItem else { return }
                if self.isLive {
                    self.errorMessage = "直播已中断，请重试。"
                } else {
                    self.isPlaying = false
                }
            }
        }
        failedObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            let item = note.object as? AVPlayerItem
            Task { @MainActor [weak self] in
                guard let self, let item, item === self.player.currentItem else { return }
                self.errorMessage = error?.localizedDescription ?? "播放失败，请重试。"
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

    private func load() {
        loadTask?.cancel()
        loadGeneration &+= 1
        let generation = loadGeneration
        errorMessage = nil
        isLoading = true
        isLive = false
        lastSavedMs = -1
        currentTime = 0
        duration = 0
        let targetArticle = article
        let targetSource = source
        let targetLibrary = library
        loadTask = Task { [weak self] in
            do {
                let stream = try await targetLibrary.resolveVideoStream(for: targetArticle, source: targetSource)
                try Task.checkCancellation()
                guard let self, self.active, generation == self.loadGeneration else { return }
                self.startPlayback(stream: stream, resumeMilliseconds: max(targetArticle.durPos, 0))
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
        currentTime = 0
        duration = 0
        let options: [String: Any] = stream.headers.isEmpty ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": stream.headers]
        let asset = AVURLAsset(url: stream.url, options: options)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 5
        itemStatusObservation?.invalidate()
        itemStatusObservation = item.observe(\.status, options: [.new, .initial]) { [weak self] item, _ in
            let status = item.status
            let error = item.error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, self.active, item === self.player.currentItem else { return }
                let rawDuration = item.duration.seconds
                let live = !(rawDuration.isFinite && rawDuration > 0)
                switch status {
                case .readyToPlay:
                    self.isLoading = false
                    self.isLive = live
                    self.duration = live ? 0 : rawDuration
                    if live { self.player.play() }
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
        Task { [weak self] in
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
            if !live, resumeMilliseconds > 1000 {
                let target = min(Double(resumeMilliseconds) / 1000, max(rawDuration - 2, 0))
                if target > 0 {
                    await self.player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                }
            }
            self.isLoading = false
            self.player.play()
        }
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
                errorMessage = item.error?.localizedDescription ?? "播放失败，请重试。"
            }
        }
        let seconds = time.seconds
        if seconds.isFinite, seconds >= 0 {
            if abs(seconds - currentTime) > 0.15 { currentTime = seconds }
            if !isLive {
                let now = Date()
                if now.timeIntervalSince(lastSaveDate) >= 5 {
                    lastSaveDate = now
                    savePosition(force: false)
                }
            }
        }
    }

    private func savePosition(force: Bool) {
        guard !isLive else { return }
        let rawDuration = player.currentItem?.duration.seconds ?? duration
        guard rawDuration.isFinite, rawDuration > 0 else { return }
        let seconds = player.currentTime().seconds
        guard seconds.isFinite, seconds >= 0 else { return }
        let position = Int((seconds * 1000).rounded())
        guard position > 0 else { return }
        if !force, abs(position - lastSavedMs) < 500 { return }
        lastSavedMs = position
        let savedArticle = article
        Task { [library] in
            await library.updatePlaybackPosition(for: savedArticle, seconds: position)
        }
    }
}

private struct RSSVideoSurface: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.backgroundColor = .black
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ view: PlayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as? AVPlayerLayer ?? AVPlayerLayer() }
    }
}

struct RSSVideoPlayerView: View {
    @StateObject private var session: RSSVideoSession
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @State private var controlsVisible = true
    @State private var isScrubbing = false
    @State private var scrubTime: Double = 0
    @State private var interactionToken = 0
    private let onClose: () -> Void

    init(article: RssArticle, source: RssSource, library: RSSLibraryModel, onClose: @escaping () -> Void) {
        _session = StateObject(wrappedValue: RSSVideoSession(article: article, source: source, library: library))
        self.onClose = onClose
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
                if controlsVisible {
                    controlsOverlay(landscape: landscape)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: controlsVisible)
            .onChange(of: landscape) { _ in interactionToken &+= 1 }
        }
        .background(Color.black.ignoresSafeArea())
        .navigationBarHidden(true)
        .navigationBarBackButtonHidden(true)
        .readingTabBarHidden()
        .statusBarHidden(true)
        .readingHomeIndicatorHidden(true)
        .onAppear {
            session.start()
            ReaderScreenOrientation.beginVideoOrientation()
        }
        .onDisappear {
            ReaderScreenOrientation.endVideoOrientation()
            session.stop()
        }
        .onChange(of: phase) { phase in
            if phase == .background { session.pauseForBackground() }
            else if phase == .active { session.resumeAfterBackground() }
        }
        .onChange(of: session.errorMessage) { message in
            if message != nil { showControls() }
        }
        .task(id: autoHideKey) {
            guard controlsVisible, session.isPlaying, !isScrubbing, session.errorMessage == nil, !session.isLoading else { return }
            do { try await Task.sleep(nanoseconds: 4_000_000_000) } catch { return }
            guard !Task.isCancelled, session.isPlaying, !isScrubbing, session.errorMessage == nil, !session.isLoading else { return }
            withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = false }
        }
        .accessibilityIdentifier("rss.video")
    }

    private var autoHideKey: RSSVideoAutoHideKey {
        RSSVideoAutoHideKey(token: interactionToken, visible: controlsVisible, playing: session.isPlaying,
                            loading: session.isLoading, failed: session.errorMessage != nil, scrubbing: isScrubbing)
    }

    private var displayTime: Double {
        isScrubbing ? scrubTime : session.currentTime
    }

    private var scrubBinding: Binding<Double> {
        Binding(get: { displayTime }, set: { value in scrubTime = value })
    }

    private func handleSurfaceTap() {
        withAnimation(.easeInOut(duration: 0.2)) { controlsVisible.toggle() }
        interactionToken &+= 1
    }

    private func showControls() {
        if !controlsVisible {
            withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = true }
        }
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
                    .frame(height: landscape ? 128 : 160)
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
            circleButton(systemName: "chevron.backward", label: "返回") { onClose() }
            VStack(alignment: .leading, spacing: 2) {
                Text(session.article.title.isEmpty ? session.source.sourceName : session.article.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(session.source.sourceName)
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
            circleButton(
                systemName: landscape ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                label: landscape ? "退出全屏" : "全屏播放"
            ) {
                ReaderScreenOrientation.toggleVideoOrientation(landscape: landscape)
                interactionToken &+= 1
            }
        }
        .padding(.horizontal, landscape ? 20 : 14)
        .padding(.top, 8)
        .padding(.bottom, 8)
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
        }
        .padding(.horizontal, landscape ? 20 : 14)
        .padding(.top, 8)
        .padding(.bottom, landscape ? 6 : 8)
    }

    private var playerArea: some View {
        ZStack {
            RSSVideoSurface(player: session.player)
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
                        if let url = URL(string: session.article.link) {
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
                    Text("正在解析直播地址…")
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
}
