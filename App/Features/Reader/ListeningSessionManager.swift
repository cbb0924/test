import AVFoundation
import Combine
import SwiftUI

/// App-level coordinator for background TTS narration across tabs.
/// Keeps narration running when the user leaves `ReaderView`, handles background
/// chapter continuation and progress persistence, and drives the floating dock.
@MainActor
final class ListeningSessionManager: ObservableObject {
    static let shared = ListeningSessionManager()

    struct ActiveSession: Identifiable, Equatable {
        let id = UUID()
        var book: Book
        var source: BookSource?
        var chapters: [BookChapter]
        var chapterIndex: Int
        var chapterTitle: String
        var spokenOffset: Int
        var engineLabel: String

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.book.bookUrl == rhs.book.bookUrl
                && lhs.chapterIndex == rhs.chapterIndex
                && lhs.chapterTitle == rhs.chapterTitle
                && lhs.spokenOffset == rhs.spokenOffset
                && lhs.engineLabel == rhs.engineLabel
        }
    }

    struct BackgroundContinuationConfig {
        let engineKind: EngineKind
        let replaceRules: [ReplaceRule]
        let usesReplaceRules: Bool
        let chineseConverterMode: ChineseConverterMode
        let followsSystemRate: Bool
        let speechRate: Int
        let streamsHTTPAudio: Bool
        let voiceIdentifier: String
        let ignoresAudioFocus: Bool
        let pausesForPhoneCalls: Bool
        let resumeTransientInterruptions: Bool
        let mediaButtonPerNext: Bool
        var remainingChapters: Int
        weak var library: BookLibraryModel?

        enum EngineKind {
            case system
            case offline
            case bank(OfflineVoice)
            case edge(EdgeSpeechVoice)
            case http(HttpTTS)
        }
    }

    let speech = ReaderSpeechController()

    @Published private(set) var session: ActiveSession?
    @Published private(set) var isReaderAttached = false
    @Published private(set) var isSpeaking = false
    @Published private(set) var isPaused = false
    @Published private(set) var speakerName: String?
    @Published private(set) var sleepRemainingSeconds = 0
    @Published var reopenRequest: ActiveSession?

    var showsFloatingDock: Bool {
        session != nil && (isSpeaking || isPaused) && !isReaderAttached
    }

    private var cancellables: Set<AnyCancellable> = []
    private var backgroundConfig: BackgroundContinuationConfig?
    private var backgroundLoadTask: Task<Void, Never>?
    private let chapterCoordinator = ChapterContentCoordinator()
    private let localBookService = LocalBookService()

    private init() {
        speech.$isSpeaking
            .sink { [weak self] value in
                self?.isSpeaking = value
                self?.cleanupIfStopped()
            }
            .store(in: &cancellables)
        speech.$isPaused
            .sink { [weak self] value in
                self?.isPaused = value
                self?.cleanupIfStopped()
            }
            .store(in: &cancellables)
        speech.$speaker
            .sink { [weak self] value in self?.speakerName = value }
            .store(in: &cancellables)
        speech.$sleepTimerRemainingSeconds
            .sink { [weak self] value in self?.sleepRemainingSeconds = value }
            .store(in: &cancellables)
    }

    func isTracking(bookURL: String) -> Bool {
        session?.book.bookUrl == bookURL
    }

    func updateForegroundSession(
        book: Book,
        source: BookSource?,
        chapters: [BookChapter],
        chapterIndex: Int,
        chapterTitle: String,
        spokenOffset: Int,
        engineLabel: String
    ) {
        backgroundLoadTask?.cancel()
        backgroundLoadTask = nil
        isReaderAttached = true
        session = ActiveSession(
            book: book,
            source: source,
            chapters: chapters,
            chapterIndex: chapterIndex,
            chapterTitle: chapterTitle,
            spokenOffset: max(0, spokenOffset),
            engineLabel: engineLabel
        )
    }

    func updateSpokenOffset(_ offset: Int, chapterIndex: Int? = nil, chapterTitle: String? = nil) {
        guard var current = session else { return }
        current.spokenOffset = max(0, offset)
        if let chapterIndex { current.chapterIndex = chapterIndex }
        if let chapterTitle { current.chapterTitle = chapterTitle }
        session = current
    }

    func attachReader(bookURL: String) -> ActiveSession? {
        guard isTracking(bookURL: bookURL) else { return nil }
        backgroundLoadTask?.cancel()
        backgroundLoadTask = nil
        isReaderAttached = true
        return session
    }

    func detachReader(config: BackgroundContinuationConfig) {
        guard session != nil, speech.hasActivePlayback else {
            isReaderAttached = false
            if !speech.hasActivePlayback { clearSession() }
            return
        }
        isReaderAttached = false
        backgroundConfig = config
        installBackgroundHandlers()
    }

    func togglePause() {
        speech.togglePlaybackPause()
    }

    func stopSession() {
        backgroundLoadTask?.cancel()
        backgroundLoadTask = nil
        backgroundConfig = nil
        speech.onPlaybackUnitFinished = nil
        speech.onNextChapter = nil
        speech.onPreviousChapter = nil
        speech.onRemoteStop = nil
        speech.onSleepTimerExpired = nil
        speech.stop()
        clearSession()
    }

    func requestReopenReader() {
        guard let session else { return }
        reopenRequest = session
    }

    func clearSession() {
        session = nil
        isReaderAttached = false
        backgroundConfig = nil
    }

    private func cleanupIfStopped() {
        if !speech.isSpeaking && !speech.isPaused && !speech.awaitsContinuation && !isReaderAttached {
            session = nil
            backgroundConfig = nil
        }
    }

    private func installBackgroundHandlers() {
        speech.onPlaybackUnitFinished = { [weak self] in
            self?.handleBackgroundUnitFinished()
        }
        speech.onNextChapter = { [weak self] in
            self?.moveBackgroundChapter(direction: 1)
        }
        speech.onPreviousChapter = { [weak self] in
            self?.moveBackgroundChapter(direction: -1)
        }
        speech.onRemoteStop = { [weak self] in
            self?.stopSession()
        }
        speech.onSleepTimerExpired = { [weak self] in
            self?.stopSession()
        }
    }

    private func handleBackgroundUnitFinished() {
        guard var config = backgroundConfig else {
            stopSession()
            return
        }
        if config.remainingChapters > 0 {
            config.remainingChapters -= 1
            backgroundConfig = config
            if config.remainingChapters == 0 {
                stopSession()
                return
            }
        }
        moveBackgroundChapter(direction: 1)
    }

    private func moveBackgroundChapter(direction: Int) {
        guard let active = session, let config = backgroundConfig else {
            stopSession()
            return
        }
        let targetIndex = nextReadableChapterIndex(from: active.chapterIndex, direction: direction, in: active.chapters)
        guard let targetIndex else {
            stopSession()
            return
        }
        let chapter = active.chapters[targetIndex]
        let nextChapterURL = nextReadableChapterIndex(from: targetIndex, direction: 1, in: active.chapters)
            .map { active.chapters[$0].url }

        backgroundLoadTask?.cancel()
        speech.beginContinuation()

        backgroundLoadTask = Task { [weak self] in
            guard let self else { return }
            let rawText = await self.loadChapterText(
                book: active.book,
                chapter: chapter,
                source: active.source,
                nextChapterURL: nextChapterURL
            )
            guard !Task.isCancelled, !self.isReaderAttached, self.speech.awaitsContinuation else { return }
            guard let rawText, !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                self.stopSession()
                return
            }
            let sanitized = ContentSanitizer().process(
                book: active.book,
                chapter: chapter,
                content: rawText,
                rules: config.usesReplaceRules ? config.replaceRules : [],
                chineseConverterMode: config.chineseConverterMode
            )
            let prose = ChapterInlineMedia(sanitized.content).textForReading(
                sanitized.content as NSString,
                range: NSRange(location: 0, length: sanitized.content.utf16.count)
            )
            guard !prose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                self.moveBackgroundChapter(direction: direction)
                return
            }

            var updatedBook = active.book
            updatedBook.durChapterIndex = targetIndex
            updatedBook.durChapterTitle = chapter.title
            updatedBook.durChapterPos = 0
            self.session = ActiveSession(
                book: updatedBook,
                source: active.source,
                chapters: active.chapters,
                chapterIndex: targetIndex,
                chapterTitle: chapter.title,
                spokenOffset: 0,
                engineLabel: active.engineLabel
            )
            if let library = config.library {
                await library.updateProgress(for: active.book, chapter: chapter, position: 0)
            }
            guard !Task.isCancelled, !self.isReaderAttached, self.speech.awaitsContinuation else { return }
            self.speech.continueWhenReady {
                self.installBackgroundHandlers()
                self.speech.configure(
                    followsSystemRate: config.followsSystemRate,
                    speechRate: config.speechRate,
                    readByPage: false,
                    streamsHTTPAudio: config.streamsHTTPAudio,
                    voiceIdentifier: config.voiceIdentifier,
                    ignoresAudioFocus: config.ignoresAudioFocus,
                    pausesForPhoneCalls: config.pausesForPhoneCalls,
                    resumeTransientInterruptions: config.resumeTransientInterruptions,
                    mediaButtonPerNext: config.mediaButtonPerNext,
                    bookName: active.book.name,
                    chapterTitle: chapter.title,
                    author: active.book.author
                )
                switch config.engineKind {
                case .bank(let voice):
                    self.speech.speakSynthesized(.bank(voice), text: prose, continuesAcrossChapters: true, startSegment: 0)
                case .offline:
                    self.speech.speakSynthesized(.offline, text: prose, continuesAcrossChapters: true, startSegment: 0)
                case .edge(let voice):
                    self.speech.speakSynthesized(.edge(voice), text: prose, continuesAcrossChapters: true, startSegment: 0)
                case .http(let engine):
                    self.speech.speakHTTP(engine: engine, text: prose, continuesAcrossChapters: true, startSegment: 0)
                case .system:
                    self.speech.speak(prose, continuesAcrossChapters: true, startSegment: 0)
                }
            }
        }
    }

    private func nextReadableChapterIndex(from index: Int, direction: Int, in chapters: [BookChapter]) -> Int? {
        var cursor = index + direction
        while chapters.indices.contains(cursor) {
            if !chapters[cursor].isVolume { return cursor }
            cursor += direction
        }
        return nil
    }

    private func loadChapterText(
        book: Book,
        chapter: BookChapter,
        source: BookSource?,
        nextChapterURL: String?
    ) async -> String? {
        if book.origin == "local" {
            return await Task.detached(priority: .userInitiated) { [localBookService] in
                (try? localBookService.loadContent(book: book, chapter: chapter))?.content
            }.value
        }
        guard let source else { return nil }
        let loaded = await chapterCoordinator.load(
            book: book,
            chapter: chapter,
            source: source,
            nextChapterURL: nextChapterURL
        )
        return loaded.report.content
    }
}

/// 记录是否有阅读页正在前台显示；用于在阅读正文时隐藏悬浮音乐栏与侧边把手，避免遮挡文字。
@MainActor
final class ReaderVisibilityState: ObservableObject {
    static let shared = ReaderVisibilityState()

    @Published private(set) var activeCount = 0

    var isReaderVisible: Bool { activeCount > 0 }

    private init() {}

    func enter() { activeCount += 1 }

    func leave() { activeCount = max(0, activeCount - 1) }
}

/// 音乐 / 朗读 / 视频同时出声的开关存储在 UserDefaults 中，供音频会话与播放器共享。
enum MediaPlaybackPolicy {
    static let concurrentKey = "allowConcurrentMediaPlayback"

    static var allowsConcurrentPlayback: Bool {
        UserDefaults.standard.bool(forKey: concurrentKey)
    }
}

/// 从悬浮栏或视频小窗恢复播放页时展示的目标。
enum MediaReopenTarget: Identifiable {
    case audio(ReaderAudioSession)
    case video(ReaderVideoSession)

    var id: String {
        switch self {
        case .audio(let session): "audio-\(ObjectIdentifier(session).hashValue)"
        case .video(let session): "video-\(ObjectIdentifier(session).hashValue)"
        }
    }
}

/// 阅读模块的全局媒体宿主：退出播放页后继续持有音频 / 视频会话，
/// 供底部悬浮栏、灵动岛 / 锁屏媒体信息与视频小窗使用；切换模块时统一停止。
@MainActor
final class BackgroundMediaHub: ObservableObject {
    static let shared = BackgroundMediaHub()

    @Published private(set) var audioSession: ReaderAudioSession?
    @Published private(set) var videoSession: ReaderVideoSession?
    @Published private(set) var audioAttached = false
    @Published private(set) var videoAttached = false
    @Published var reopenTarget: MediaReopenTarget?

    private init() {}

    func audioSession(forBookURL bookURL: String, sourceID: String?) -> ReaderAudioSession? {
        guard let session = audioSession, session.reader.book.bookUrl == bookURL,
              session.sourceID == sourceID else { return nil }
        return session
    }

    func attachAudioView(_ session: ReaderAudioSession) {
        audioAttached = true
    }

    func activateAudio(_ session: ReaderAudioSession) {
        if audioSession !== session {
            let previous = audioSession
            audioSession = session
            previous?.stop(onFinish: nil)
        }
    }

    func detachAudioView(_ session: ReaderAudioSession, onFinish: (@MainActor (ReaderViewModel) -> Void)?) {
        audioAttached = false
        if session.shouldContinueInBackground {
            session.checkpoint(continuing: session.player.isPlaying)
            if let onFinish { session.notifyFinish(onFinish) }
        } else {
            if audioSession === session { audioSession = nil }
            if case .audio(let target)? = reopenTarget, target === session { reopenTarget = nil }
            session.stop(onFinish: onFinish)
        }
    }

    func requestReopenAudio() {
        guard let audioSession else { return }
        reopenTarget = .audio(audioSession)
    }

    func stopAudio() {
        let session = audioSession
        audioSession = nil
        audioAttached = false
        if let session, case .audio(let target)? = reopenTarget, target === session { reopenTarget = nil }
        session?.stop(onFinish: nil)
    }

    func audioWillStart() {
        guard !MediaPlaybackPolicy.allowsConcurrentPlayback else { return }
        videoSession?.pauseForOtherMedia()
    }

    func videoWillStart() {
        guard !MediaPlaybackPolicy.allowsConcurrentPlayback else { return }
        if let audio = audioSession, audio.player.isPlaying { audio.player.pause() }
        if ListeningSessionManager.shared.speech.isSpeaking {
            ListeningSessionManager.shared.speech.togglePlaybackPause()
        }
    }

    /// 朗读开始或恢复时，非同时播放模式下暂停视频。
    func pauseVideoForSpeech() {
        guard !MediaPlaybackPolicy.allowsConcurrentPlayback else { return }
        videoSession?.pauseForOtherMedia()
    }

    /// 仅在没有任何音频 / 视频 / 朗读占用时关闭共享音频会话，避免打断同时播放的媒体。
    func deactivateAudioSessionIfIdle() {
        if audioSession != nil || videoSession != nil { return }
        if ListeningSessionManager.shared.speech.hasActivePlayback { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    var musicOwnsNowPlaying: Bool {
        guard let session = audioSession else { return false }
        return session.player.isPlaying && !session.player.isLoading && session.player.errorMessage == nil
    }

    func attachVideoView(_ session: ReaderVideoSession) {
        if videoSession !== session {
            let previous = videoSession
            videoSession = session
            previous?.stop(onFinish: nil)
        }
        videoAttached = true
    }

    func detachVideoView(_ session: ReaderVideoSession, onFinish: (@MainActor (ReaderViewModel) -> Void)?) {
        videoAttached = false
        if session.shouldContinueInBackground {
            session.notifyDetached(onFinish: onFinish)
        } else {
            if videoSession === session { videoSession = nil }
            if case .video(let target)? = reopenTarget, target === session { reopenTarget = nil }
            session.stop(onFinish: onFinish)
        }
    }

    func requestReopenVideo(_ session: ReaderVideoSession) {
        reopenTarget = .video(session)
    }

    func stopVideo(_ session: ReaderVideoSession? = nil) {
        if let session, videoSession !== session { return }
        let target = videoSession
        videoSession = nil
        videoAttached = false
        if let target, case .video(let pending)? = reopenTarget, pending === target { reopenTarget = nil }
        target?.stop(onFinish: nil)
    }

    func stopAll() {
        reopenTarget = nil
        stopAudio()
        stopVideo()
    }
}

/// 底部悬浮音乐栏：退出播放页后继续显示当前曲目，可暂停、恢复、返回播放页或停止。
struct FloatingAudioDockView: View {
    let session: ReaderAudioSession

    var body: some View {
        FloatingAudioDockLiveView(session: session)
    }
}

private struct FloatingAudioDockLiveView: View {
    @ObservedObject var session: ReaderAudioSession
    @ObservedObject var player: ReaderAudioController
    @State private var pulse = false

    init(session: ReaderAudioSession) {
        _session = ObservedObject(wrappedValue: session)
        _player = ObservedObject(wrappedValue: session.player)
    }

    var body: some View {
        if session.isSessionActive {
            HStack(spacing: 12) {
                Button {
                    BackgroundMediaHub.shared.requestReopenAudio()
                } label: {
                    HStack(spacing: 11) {
                        ZStack(alignment: .bottomTrailing) {
                            BookCoverArtwork(
                                title: session.reader.book.name,
                                author: session.reader.book.author,
                                remoteURL: session.reader.book.displayCoverURL,
                                source: session.reader.imageSource,
                                bookURL: session.reader.book.bookUrl,
                                width: 34,
                                height: 42
                            )
                            Circle()
                                .fill(player.isPlaying ? ReadingTheme.accent : Color.secondary)
                                .frame(width: 10, height: 10)
                                .overlay(Circle().stroke(ReadingTheme.surface, lineWidth: 1.5))
                                .scaleEffect(player.isPlaying && pulse ? 1.15 : 0.92)
                                .offset(x: 2, y: 2)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(session.reader.book.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(ReadingTheme.ink)
                                .lineLimit(1)
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("返回正在播放的《\(session.reader.book.name)》")

                Button {
                    player.togglePlayback()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(ReadingTheme.onAccent)
                        .frame(width: 34, height: 34)
                        .background(ReadingTheme.accentFill, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(player.isPlaying ? "暂停播放" : "继续播放")

                Button {
                    BackgroundMediaHub.shared.stopAudio()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(ReadingTheme.ink.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("停止播放")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(ReadingTheme.surface.opacity(0.72))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(ReadingTheme.accent.opacity(0.18), lineWidth: 0.9)
                    )
                    .shadow(color: .black.opacity(0.12), radius: 14, y: 6)
            }
            .padding(.horizontal, 14)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
            .accessibilityIdentifier("media.floatingAudioDock")
        }
    }

    private var subtitle: String {
        let state = player.isLoading || player.isBuffering ? "正在加载" : (player.isPlaying ? "正在播放" : "已暂停")
        if let title = session.chapter?.title, !title.isEmpty, title != session.reader.book.name {
            return "\(state) · \(title)"
        }
        return state
    }
}

/// Original floating dock displayed above the tab bar while background TTS is active.
struct FloatingListeningDockView: View {
    @ObservedObject var manager: ListeningSessionManager
    @State private var pulse = false

    var body: some View {
        if let session = manager.session, manager.showsFloatingDock {
            HStack(spacing: 12) {
                Button {
                    manager.requestReopenReader()
                } label: {
                    HStack(spacing: 11) {
                        ZStack(alignment: .bottomTrailing) {
                            BookCoverArtwork(
                                title: session.book.name,
                                author: session.book.author,
                                remoteURL: session.book.displayCoverURL,
                                source: session.source,
                                bookURL: session.book.bookUrl,
                                width: 34,
                                height: 46
                            )
                            Circle()
                                .fill(manager.isSpeaking ? ReadingTheme.accent : Color.secondary)
                                .frame(width: 10, height: 10)
                                .overlay(Circle().stroke(ReadingTheme.surface, lineWidth: 1.5))
                                .scaleEffect(manager.isSpeaking && pulse ? 1.15 : 0.92)
                                .offset(x: 2, y: 2)
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(session.book.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(ReadingTheme.ink)
                                    .lineLimit(1)
                                if manager.sleepRemainingSeconds > 0 {
                                    Text(ReaderSpeechController.formattedSleepTimerClock(seconds: manager.sleepRemainingSeconds))
                                        .font(.caption2.weight(.medium).monospacedDigit())
                                        .foregroundStyle(ReadingTheme.accent)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(ReadingTheme.accentSoft.opacity(0.8), in: Capsule())
                                }
                            }
                            Text(statusSubtitle(for: session))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("返回正在朗读的《\(session.book.name)》")

                Button {
                    manager.togglePause()
                } label: {
                    Image(systemName: manager.isPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(ReadingTheme.onAccent)
                        .frame(width: 34, height: 34)
                        .background(ReadingTheme.accentFill, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(manager.isPaused ? "继续朗读" : "暂停朗读")

                Button {
                    manager.stopSession()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(ReadingTheme.ink.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("结束朗读")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(ReadingTheme.surface.opacity(0.72))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(ReadingTheme.accent.opacity(0.18), lineWidth: 0.9)
                    )
                    .shadow(color: .black.opacity(0.12), radius: 14, y: 6)
            }
            .padding(.horizontal, 14)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
            .accessibilityIdentifier("listening.floatingDock")
        }
    }

    private func statusSubtitle(for session: ListeningSessionManager.ActiveSession) -> String {
        let statePrefix = manager.isPaused ? "已暂停" : (manager.speakerName ?? "朗读中")
        if session.chapterTitle.isEmpty {
            return "\(statePrefix) · \(session.engineLabel)"
        }
        return "\(statePrefix) · \(session.chapterTitle)"
    }
}

/// Original in-reader anchor strip shown when the user browses away from active TTS narration.
struct FloatingSpeechFollowBar: View {
    let direction: ListeningFollowTracker.AnchorDirection
    let isNight: Bool
    let isEInk: Bool
    let onReturnToSpeech: () -> Void
    let onResumeFromHere: () -> Void

    private var surfaceFill: Color {
        if isEInk { return .white }
        return isNight ? Color(white: 0.16) : ReadingTheme.surface
    }

    private var foreground: Color {
        if isEInk { return .black }
        return isNight ? Color(white: 0.92) : ReadingTheme.ink
    }

    private var accentColor: Color {
        isEInk ? .black : ReadingTheme.accent
    }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onReturnToSpeech) {
                HStack(spacing: 6) {
                    Image(systemName: direction == .behind ? "arrow.up.to.line" : "arrow.down.to.line")
                        .font(.caption.weight(.bold))
                    Text("回到朗读处")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(foreground)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("reader.speech.returnToLocation")

            Rectangle()
                .fill(foreground.opacity(0.16))
                .frame(width: 0.75, height: 18)

            Button(action: onResumeFromHere) {
                HStack(spacing: 6) {
                    Image(systemName: "play.fill")
                        .font(.caption.weight(.bold))
                    Text("从此处续播")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(accentColor)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("reader.speech.resumeFromHere")
        }
        .background {
            Capsule()
                .fill(surfaceFill.opacity(isEInk ? 1 : 0.96))
                .overlay(Capsule().strokeBorder(foreground.opacity(isEInk ? 0.45 : 0.14), lineWidth: 0.85))
                .shadow(color: isEInk ? .clear : .black.opacity(0.16), radius: 10, y: 4)
        }
    }
}
