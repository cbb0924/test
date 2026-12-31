import SwiftUI
import UIKit
import ImageIO
import QuartzCore

/// Both layouts save UTF-16 positions in the chapter, independent of visual page order.
struct ReaderComicView: UIViewRepresentable {
    let blocks: [ChapterContentBlock]
    let source: BookSource
    let book: Book
    let chapter: BookChapter
    let background: UIColor
    let foreground: UIColor
    let fontSize: CGFloat
    let requestedPosition: Int
    let jumpPosition: Int?
    let onPosition: (Int, Int, Int) -> Void
    let onTap: () -> Void
    var mode: ComicReadingMode = .vertical
    var hardwareInput: ReaderPageInput?
    var autoPaging = false
    var secondsPerScreen: Double = 8
    var onToggleAutoPaging: () -> Void = {}
    var onPauseAutoPaging: () -> Void = {}
    var onChapter: (Int) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ComicViewport {
        let viewport = ComicViewport()
        let coordinator = context.coordinator
        viewport.onResize = { [weak coordinator] content, bounds in coordinator?.resize(content, to: bounds) }
        let single = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.tapped(_:)))
        let double = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.doubleTapped(_:)))
        double.numberOfTapsRequired = 2
        single.require(toFail: double)
        let hold = UILongPressGestureRecognizer(target: coordinator, action: #selector(Coordinator.held(_:)))
        hold.minimumPressDuration = 0.55
        for gesture in [single, double, hold] {
            gesture.delegate = coordinator
            viewport.addGestureRecognizer(gesture)
        }
        return viewport
    }

    func updateUIView(_ view: ComicViewport, context: Context) {
        context.coordinator.update(self, in: view)
    }

    static func dismantleUIView(_ view: ComicViewport, coordinator: Coordinator) {
        coordinator.stop()
    }

    @MainActor
    final class Coordinator: NSObject, UITableViewDataSource, UITableViewDelegate,
                             UICollectionViewDataSource, UICollectionViewDelegate, UIGestureRecognizerDelegate {
        private var owner: ReaderComicView
        private weak var table: UITableView?
        private weak var tableZoom: ComicZoomView?
        private weak var pager: UICollectionView?
        private var imageRows: [Int] = []
        /// 行号 -> 图片序号（0 起），用于纵向模式预取前后图片行。
        private var imageIndexByRow: [Int: Int] = [:]
        private var pageByRow: [Int] = []
        private var ratios: [Int: CGFloat] = [:]
        /// 文字行高度缓存（按行号），避免每次行高查询重复做文本排版测量。
        private var textHeights: [Int: CGFloat] = [:]
        private var restorePosition: Int?
        private var lastJump: Int?
        private struct Progress: Equatable {
            let position: Int
            let page: Int
            let count: Int
        }
        private var lastPublished: Progress?
        private var dragStart: CGFloat?
        private var displayLink: CADisplayLink?
        private var timestamp: CFTimeInterval = 0
        private var elapsed: TimeInterval = 0
        private var remainder: CGFloat = 0
        private let images = NSCache<NSString, UIImage>()
        /// 单个图片加载任务；priority 可在被可见页复用时提升，避免预取占住解码名额。
        @MainActor
        private final class InflightImage {
            let id = UUID()
            var priority: TaskPriority
            var task: Task<UIImage, Error>?
            init(priority: TaskPriority) { self.priority = priority }
        }
        private var inflight: [String: InflightImage] = [:]
        /// 当前屏幕上显示的图片行，用于快速滑动时清理已经离开视口的加载任务。
        private var displayedRows: Set<Int> = []
        private var ratioPreloadTask: Task<Void, Never>?
        /// 解码目标宽度（像素）：对齐实际显示宽度，不再按竖屏最长边放大导致超大位图解码与纹理上传。
        private func decodeWidth() -> CGFloat {
            let screen = UIScreen.main
            let width = table?.bounds.width ?? pager?.bounds.width ?? 0
            let logical = width > 1 ? width : screen.bounds.width
            return min(2560, max(720, ceil(logical * screen.scale)))
        }
        /// 合并同一轮事件循环内的多张图片尺寸更新，避免逐张触发表格重排。
        private var geometryUpdateScheduled = false
        private var pendingGeometryRows: Set<Int> = []
        /// 滚动过程中对连续位置上报做节流，减少 SwiftUI 大视图重算；页码变化和停止滚动时立即上报。
        private var publishCoalesce: DispatchWorkItem?
        private var lastPublishTimestamp: CFTimeInterval = 0
        /// 用户正在纵向拖动表格（用于边界越界切章判定）。
        private var edgeDragActive = false
        /// 一次拖动只触发一次边界切章，避免章节切换前或回弹时重复触发。
        private var edgeTurnConsumed = false

        init(_ owner: ReaderComicView) {
            self.owner = owner
            super.init()
            // 缓存更多已解码页面，来回翻页时无需重新读取与解码。
            images.totalCostLimit = 160 * 1024 * 1024
        }

        func update(_ next: ReaderComicView, in viewport: ComicViewport) {
            let chapterChanged = owner.chapter.id != next.chapter.id || owner.chapter.index != next.chapter.index
            let changed = chapterChanged || owner.blocks != next.blocks || viewport.content == nil
            let layoutChanged = owner.mode != next.mode || viewport.content == nil
            let styleChanged = owner.fontSize != next.fontSize || owner.foreground != next.foreground ||
                owner.background != next.background
            let newJump = (chapterChanged || next.jumpPosition != lastJump) && next.jumpPosition != nil
            let reload = changed || layoutChanged || styleChanged
            owner = next
            if changed {
                imageRows = []
                imageIndexByRow = [:]
                pageByRow = next.blocks.indices.map { row in
                    if case .image = next.blocks[row].content {
                        imageIndexByRow[row] = imageRows.count
                        imageRows.append(row)
                    }
                    return max(1, imageRows.count)
                }
                ratios = [:]
                pendingGeometryRows.removeAll()
                geometryUpdateScheduled = false
                displayedRows.removeAll()
                publishCoalesce?.cancel()
                publishCoalesce = nil
                if chapterChanged { lastPublished = nil }
                ratioPreloadTask?.cancel()
                cancelInflight()
            }
            if reload || newJump {
                restorePosition = newJump ? next.jumpPosition : lastPublished?.position ?? next.requestedPosition
                dragStart = nil
                resetClock()
                currentZoom?.reset()
            }
            lastJump = next.jumpPosition
            if layoutChanged { install(in: viewport) }
            if reload {
                textHeights = [:]
                table?.backgroundColor = next.background
                pager?.backgroundColor = next.background
                table?.reloadData()
                pager?.reloadData()
                preloadCachedRatios()
            }
            if reload || newJump {
                DispatchQueue.main.async { [weak self] in self?.restore() }
            }
            next.hardwareInput?.turn = { [weak self] direction in
                self?.pause()
                self?.turn(direction)
            }
            if next.autoPaging, displayLink == nil {
                currentZoom?.reset()
                let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
                link.add(to: .main, forMode: .common)
                displayLink = link
            } else if !next.autoPaging {
                stopClock()
            }
        }

        private func install(in viewport: ComicViewport) {
            table = nil
            tableZoom = nil
            pager = nil
            if owner.mode == .vertical {
                let list = UITableView(frame: .zero, style: .plain)
                list.separatorStyle = .none
                list.register(ComicRowCell.self, forCellReuseIdentifier: "comic")
                list.estimatedRowHeight = 0
                list.isPrefetchingEnabled = false
                // 章节内容不足一屏时也允许橡皮筋越界拖动，保证仍能继续上滑/下滑切章。
                list.alwaysBounceVertical = true
                list.dataSource = self
                list.delegate = self
                let zoom = ComicZoomView(content: list)
                configure(zoom, pairedWith: list)
                table = list
                tableZoom = zoom
                viewport.content = zoom
            } else {
                let layout = UICollectionViewFlowLayout()
                layout.scrollDirection = .horizontal
                layout.minimumLineSpacing = 0
                layout.minimumInteritemSpacing = 0
                let pages = UICollectionView(frame: .zero, collectionViewLayout: layout)
                pages.semanticContentAttribute = .forceLeftToRight
                pages.isPagingEnabled = true
                pages.alwaysBounceHorizontal = true
                pages.showsHorizontalScrollIndicator = false
                pages.isPrefetchingEnabled = false
                pages.register(ComicPageCell.self, forCellWithReuseIdentifier: "comic")
                pages.delegate = self
                pages.dataSource = self
                pager = pages
                viewport.content = pages
            }
            let scroll: UIScrollView? = table ?? pager
            scroll?.accessibilityIdentifier = "reader.comic"
            scroll?.contentInsetAdjustmentBehavior = .never
        }

        func stop() {
            stopClock()
            publishCoalesce?.cancel()
            publishCoalesce = nil
            ratioPreloadTask?.cancel()
            ratioPreloadTask = nil
            cancelInflight()
            displayedRows.removeAll()
            images.removeAllObjects()
            table?.delegate = nil
            table?.dataSource = nil
            pager?.delegate = nil
            pager?.dataSource = nil
        }

        private var currentZoom: ComicZoomView? {
            if let tableZoom { return tableZoom }
            guard let pager, let item = currentItem else { return nil }
            return (pager.cellForItem(at: IndexPath(item: item, section: 0)) as? ComicPageCell)?.zoom
        }

        private func configure(_ zoom: ComicZoomView, pairedWith scroll: UIScrollView) {
            zoom.pairedScroll = scroll
            zoom.onZoom = { [weak self] in self?.pause() }
        }

        @objc func tapped(_ tap: UITapGestureRecognizer) {
            guard let view = tap.view, view.bounds.width > 0 else { return }
            let x = tap.location(in: view).x / view.bounds.width
            if pager != nil, x < 1 / 3 || x > 2 / 3 {
                turn(owner.mode.horizontalStep(forVisualDirection: x < 0.5 ? -1 : 1))
            } else {
                owner.onTap()
            }
        }

        @objc func doubleTapped(_ tap: UITapGestureRecognizer) {
            guard let zoom = currentZoom else { return }
            pause()
            zoom.toggle(at: tap.location(in: zoom))
        }

        @objc func held(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began else { return }
            owner.onToggleAutoPaging()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var view = touch.view
            while let current = view {
                if current is UIControl { return false }
                view = current.superview
            }
            return true
        }

        // MARK: - Reusable strip rows and horizontal pages

        func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { owner.blocks.count }

        func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
            switch owner.blocks[indexPath.row].content {
            case .image:
                return max(100, tableView.bounds.width * (ratios[indexPath.row] ?? 1.4))
            case .text(let text):
                if let cached = textHeights[indexPath.row] { return cached }
                let rect = (text as NSString).boundingRect(with: CGSize(width: max(1, tableView.bounds.width - 32), height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: [.font: UIFont.systemFont(ofSize: owner.fontSize)], context: nil)
                let height = ceil(rect.height) + 24
                textHeights[indexPath.row] = height
                return height
            }
        }

        func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
            let cell = tableView.dequeueReusableCell(withIdentifier: "comic", for: indexPath) as! ComicRowCell
            cell.backgroundColor = owner.background
            configure(cell.artwork, row: indexPath.row)
            return cell
        }

        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
            imageRows.count
        }

        /// Reversing the indices is its own inverse. The chapter and saved image numbers stay in source order.
        private func mappedIndex(_ index: Int) -> Int {
            owner.mode == .rightToLeft ? imageRows.count - 1 - index : index
        }

        func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "comic", for: indexPath) as! ComicPageCell
            configure(cell.zoom, pairedWith: collectionView)
            let index = mappedIndex(indexPath.item)
            let row = imageRows[index]
            configure(cell.artwork, row: row)
            // Include any prose between pictures without introducing phantom image pages.
            let start = index == 0 ? 0 : row
            let end = index + 1 < imageRows.count ? imageRows[index + 1] : owner.blocks.count
            if end - start > 1 {
                cell.artwork.setNotes(owner.blocks[start..<end].compactMap {
                    if case .text(let text) = $0.content { return text }
                    return nil
                }.joined(separator: "\n"))
            }
            return cell
        }

        private func configure(_ artwork: ComicArtwork, row: Int) {
            artwork.reset()
            artwork.caption.textColor = owner.foreground
            artwork.caption.font = .systemFont(ofSize: owner.fontSize)
            switch owner.blocks[row].content {
            case .text(let text):
                artwork.setPageBackground(.reader(owner.background))
                artwork.caption.text = text
            case .image(let address):
                artwork.setPageBackground(.image)
                let page = pageByRow[row]
                artwork.picture.accessibilityLabel = "漫画第\(page)张"
                artwork.picture.accessibilityIdentifier = "reader.comic.image.\(page)"
                artwork.retryIdentifier = "reader.comic.retry.\(page)"
                artwork.onRetry = { [weak self, weak artwork] in
                    guard let self, let artwork else { return }
                    self.load(address, row: row, artwork: artwork)
                }
                artwork.onRetry?()
            }
        }

        private func load(_ address: String, row: Int, artwork: ComicArtwork) {
            artwork.task?.cancel()
            artwork.task = nil
            artwork.setRetryVisible(false)
            artwork.caption.text = nil
            let source = owner.source, book = owner.book, chapter = owner.chapter
            let key = "\(source.id)|\(chapter.url)|\(address)"
            if let image = images.object(forKey: key as NSString) {
                artwork.show(image)
                updateSize(image, row: row)
                prefetchNeighbors(of: row)
                return
            }
            // 未加载完成的图片显示黑底 + 旋转刷新图标，图片到达后直接替换。
            artwork.setLoading(true)
            prefetchNeighbors(of: row)
            artwork.task = Task { [weak self, weak artwork] in
                guard let self else { return }
                do {
                    let control = self.imageTask(
                        for: address, key: key, source: source, book: book, chapter: chapter,
                        priority: .userInitiated
                    )
                    guard let task = control.task else { return }
                    let image = try await task.value
                    try Task.checkCancellation()
                    guard let artwork, self.owner.chapter.id == chapter.id else { return }
                    artwork.show(image)
                    self.updateSize(image, row: row)
                } catch is CancellationError {
                    guard !Task.isCancelled, let artwork, self.owner.chapter.id == chapter.id else { return }
                    // 共享任务被清理（如快速滚动离开预取窗口）时，仍在屏幕上的图片重新排队。
                    self.load(address, row: row, artwork: artwork)
                } catch {
                    guard !Task.isCancelled, let artwork, self.owner.chapter.id == chapter.id else { return }
                    artwork.setLoading(false)
                    artwork.caption.text = "图片加载失败\n\(error.localizedDescription)"
                    artwork.setRetryVisible(true)
                }
            }
        }

        /// 共享的同页加载任务：可见页与预加载复用同一次读取与解码，避免重复加载。
        private func imageTask(
            for address: String, key: String, source: BookSource, book: Book, chapter: BookChapter,
            priority: TaskPriority = .userInitiated
        ) -> InflightImage {
            if let existing = inflight[key] {
                if priority.rawValue > existing.priority.rawValue { existing.priority = priority }
                return existing
            }
            let targetWidth = decodeWidth()
            let control = InflightImage(priority: priority)
            control.task = Task<UIImage, Error>(priority: priority) { [weak self, weak control] in
                let data = try await ChapterImageLoader().load(address, source: source, book: book, chapter: chapter)
                try Task.checkCancellation()
                let image = try await Self.decodeImage(
                    data, targetWidth: targetWidth, priority: control?.priority ?? priority
                )
                try Task.checkCancellation()
                self?.store(image, forKey: key)
                return image
            }
            inflight[key] = control
            let entryID = control.id
            if let task = control.task {
                Task { [weak self] in
                    _ = try? await task.value
                    guard let self, self.inflight[key]?.id == entryID else { return }
                    self.inflight.removeValue(forKey: key)
                }
            }
            return control
        }

        private func cancelInflight() {
            for entry in inflight.values { entry.task?.cancel() }
            inflight.removeAll()
        }

        private func store(_ image: UIImage, forKey key: String) {
            let cost = (image.cgImage?.bytesPerRow ?? 0) * (image.cgImage?.height ?? 0)
            images.setObject(image, forKey: key as NSString, cost: max(cost, 1))
        }

        /// 限制并发解码并缩小解码尺寸：既保证放大清晰度，又避免超大位图解码与纹理上传拖慢滑动。
        private nonisolated static func decodeImage(_ data: Data, targetWidth: CGFloat, priority: TaskPriority) async throws -> UIImage {
            await ComicImageDecodeGate.shared.acquire(priority: priority)
            do {
                try Task.checkCancellation()
                let task = Task.detached(priority: priority) {
                    try Task.checkCancellation()
                    let image = try Self.decodeSyncImage(data, targetWidth: targetWidth)
                    try Task.checkCancellation()
                    return image
                }
                let image = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    task.cancel()
                }
                try Task.checkCancellation()
                await ComicImageDecodeGate.shared.release()
                return image
            } catch {
                await ComicImageDecodeGate.shared.release()
                throw error
            }
        }

        private nonisolated static func decodeSyncImage(_ data: Data, targetWidth: CGFloat) throws -> UIImage {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                throw ChapterImageError.emptyImage
            }
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let pixelWidth = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
            let pixelHeight = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
            let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            let rotated = (5...8).contains(orientation)
            var scale: CGFloat = 1
            if pixelWidth > 0, pixelHeight > 0 {
                let width = CGFloat(pixelWidth)
                let height = CGFloat(pixelHeight)
                // 只按实际显示像素宽度缩放（对齐安卓按屏幕宽度解码），完整保留长条漫画的清晰度。
                let displayWidth = rotated ? height : width
                scale = min(scale, max(targetWidth, 1) / displayWidth)
                // 限制解码后的总像素数，避免超大图片占用过多内存并拖慢纹理上传。
                let maxPixels: CGFloat = 8_000_000
                if width * height * scale * scale > maxPixels {
                    scale = sqrt(maxPixels / (width * height))
                }
            }
            let longest = max(pixelWidth, pixelHeight)
            let cgImage: CGImage?
            if scale >= 0.999, orientation == 1 {
                // 无需缩放或旋转时直接解码原图，省去缩略图重采样开销。
                let directOptions: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
                cgImage = CGImageSourceCreateImageAtIndex(source, 0, directOptions as CFDictionary)
            } else {
                var options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true
                ]
                if longest > 0 {
                    options[kCGImageSourceThumbnailMaxPixelSize] = max(1, longest * scale)
                }
                cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            }
            guard let decoded = cgImage else {
                throw ChapterImageError.emptyImage
            }
            return UIImage(cgImage: decoded)
        }

        private func imageAddress(at row: Int) -> String? {
            guard owner.blocks.indices.contains(row),
                  case .image(let address) = owner.blocks[row].content else { return nil }
            return address
        }

        /// 预加载当前页前后的相邻图片，已解码结果写入缓存，滑动翻页时可直接显示。
        private func prefetchNeighbors(of row: Int) {
            // 快速滑动时限制同时进行的预加载数量，避免占用带宽与解码资源拖慢当前页。
            guard inflight.count < 6 else { return }
            var targetRows: [Int] = []
            if table != nil {
                guard let ordinal = imageIndexByRow[row] else { return }
                for offset in [-1, 1, 2] {
                    let index = ordinal + offset
                    guard imageRows.indices.contains(index) else { continue }
                    targetRows.append(imageRows[index])
                }
            } else if pager != nil {
                let pageNumber = pageByRow[row]
                guard pageNumber > 0, pageNumber <= imageRows.count else { return }
                let page = mappedIndex(pageNumber - 1)
                for offset in [-1, 1, 2] {
                    let nextPage = page + offset
                    guard imageRows.indices.contains(nextPage) else { continue }
                    targetRows.append(imageRows[mappedIndex(nextPage)])
                }
            }
            guard !targetRows.isEmpty else { return }
            let source = owner.source, book = owner.book, chapter = owner.chapter
            for targetRow in targetRows {
                guard let address = imageAddress(at: targetRow) else { continue }
                let key = "\(source.id)|\(chapter.url)|\(address)"
                if images.object(forKey: key as NSString) != nil || inflight[key] != nil { continue }
                let control = imageTask(
                    for: address, key: key, source: source, book: book, chapter: chapter, priority: .utility
                )
                guard let task = control.task else { continue }
                // 预取完成后立即记录宽高比：尚未布局到的行直接按真实高度排版，减少滚动中重排。
                Task { [weak self] in
                    guard let image = try? await task.value else { return }
                    guard let self, self.owner.chapter.id == chapter.id else { return }
                    self.updateSize(image, row: targetRow)
                }
            }
        }

        /// 允许保留加载任务的行范围：当前可见图片及其前后预取窗口。
        private func allowedImageRows() -> Set<Int> {
            var rows = Set<Int>()
            for row in displayedRows {
                guard let ordinal = imageIndexByRow[row] else { continue }
                for offset in [-1, 0, 1, 2, 3] {
                    let index = ordinal + offset
                    if imageRows.indices.contains(index) { rows.insert(imageRows[index]) }
                }
            }
            return rows
        }

        /// 取消已经滑出预取窗口的加载任务，避免快速滑动时旧任务占满解码并发名额。
        private func pruneInflight() {
            guard !inflight.isEmpty, !displayedRows.isEmpty else { return }
            let keep = allowedImageRows()
            let source = owner.source, chapter = owner.chapter
            var keys = Set<String>()
            for row in keep {
                guard let address = imageAddress(at: row) else { continue }
                keys.insert("\(source.id)|\(chapter.url)|\(address)")
            }
            let stale = inflight.keys.filter { !keys.contains($0) }
            for key in stale {
                inflight[key]?.task?.cancel()
                inflight.removeValue(forKey: key)
            }
        }

        /// 加载章节后提前读取已缓存离线图片的宽高比，避免纵向滚动时行高逐张跳动。
        private func preloadCachedRatios() {
            ratioPreloadTask?.cancel()
            guard let table else { return }
            let source = owner.source, book = owner.book, chapter = owner.chapter
            let blocks = owner.blocks
            let rows = imageRows
            let addresses: [(row: Int, address: String)] = rows.compactMap { row in
                guard blocks.indices.contains(row), case .image(let address) = blocks[row].content else { return nil }
                return (row, address)
            }
            guard !addresses.isEmpty else { return }
            ratioPreloadTask = Task { [weak self] in
                let found = await Self.cachedImageRatios(
                    addresses: addresses, source: source, book: book, chapter: chapter
                )
                guard !Task.isCancelled, let self, self.owner.chapter.id == chapter.id, self.table === table else { return }
                var changedRows: [Int] = []
                for (row, ratio) in found where self.ratios[row] != ratio {
                    self.ratios[row] = ratio
                    changedRows.append(row)
                }
                guard !changedRows.isEmpty else { return }
                self.pendingGeometryRows.formUnion(changedRows)
                self.scheduleGeometryUpdate()
            }
        }

        private nonisolated static func cachedImageRatios(
            addresses: [(row: Int, address: String)], source: BookSource, book: Book, chapter: BookChapter
        ) async -> [Int: CGFloat] {
            let loader = ChapterImageLoader()
            let offlineFiles = OfflineEditionFiles.live
            var ratios: [Int: CGFloat] = [:]
            for item in addresses {
                if Task.isCancelled { break }
                guard let url = loader.cachedFileURL(
                    item.address, source: source, book: book, chapter: chapter, offlineFiles: offlineFiles
                ) else { continue }
                if let ratio = ratio(ofImageAt: url) {
                    ratios[item.row] = ratio
                }
            }
            return ratios
        }

        /// 只读取图片头部记录的像素尺寸（不解码像素），比生成缩略图快很多。
        private nonisolated static func ratio(ofImageAt url: URL) -> CGFloat? {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
                return nil
            }
            let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
            let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
            guard width > 0, height > 0 else { return nil }
            let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            let rotated = (5...8).contains(orientation)
            return CGFloat(rotated ? width / height : height / width)
        }

        private func updateSize(_ image: UIImage, row: Int) {
            let ratio = image.size.height / max(image.size.width, 1)
            guard ratio > 0, abs((ratios[row] ?? 1.4) - ratio) > 0.001 else { return }
            ratios[row] = ratio
            pendingGeometryRows.insert(row)
            scheduleGeometryUpdate()
        }

        private func scheduleGeometryUpdate() {
            guard table != nil, !pendingGeometryRows.isEmpty else { return }
            // 用户滚动过程中不修改表格几何，等滚动停止后合并一次重排，避免每张图片到达都卡一下。
            guard !isUserScrolling else { return }
            guard !geometryUpdateScheduled else { return }
            geometryUpdateScheduled = true
            DispatchQueue.main.async { [weak self] in self?.applyPendingGeometryUpdates() }
        }

        /// 同一轮事件循环里多张图片返回时只做一次表格重排，避免逐张触发布局造成滑动卡顿。
        private func applyPendingGeometryUpdates(ignoreScrollState: Bool = false) {
            geometryUpdateScheduled = false
            guard let table, table === self.table, table.window != nil else {
                pendingGeometryRows.removeAll()
                return
            }
            guard ignoreScrollState || !isUserScrolling, !pendingGeometryRows.isEmpty else { return }
            pendingGeometryRows.removeAll()
            let anchor = table.indexPathsForVisibleRows?.first
            let offset = anchor.map { table.contentOffset.y - table.rectForRow(at: $0).minY } ?? 0
            UIView.performWithoutAnimation {
                table.beginUpdates()
                table.endUpdates()
                if let anchor, anchor.row < self.owner.blocks.count, self.restorePosition == nil {
                    table.contentOffset.y = max(0, min(table.rectForRow(at: anchor).minY + offset,
                        max(0, table.contentSize.height - table.bounds.height)))
                }
            }
            restore()
            publishPosition()
        }

        private func applyDeferredGeometryIfNeeded() {
            guard !pendingGeometryRows.isEmpty else { return }
            geometryUpdateScheduled = false
            applyPendingGeometryUpdates(ignoreScrollState: true)
        }

        func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
            displayedRows.insert(indexPath.row)
            (cell as? ComicRowCell)?.artwork.resumeIfCancelled()
            prefetchNeighbors(of: indexPath.row)
            pruneInflight()
        }

        func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt indexPath: IndexPath) {
            displayedRows.remove(indexPath.row)
            (cell as? ComicRowCell)?.artwork.task?.cancel()
            pruneInflight()
        }

        func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
            guard imageRows.indices.contains(indexPath.item) else { return }
            let row = imageRows[mappedIndex(indexPath.item)]
            displayedRows.insert(row)
            (cell as? ComicPageCell)?.artwork.resumeIfCancelled()
            prefetchNeighbors(of: row)
            pruneInflight()
        }

        func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
            (cell as? ComicPageCell)?.artwork.task?.cancel()
            guard imageRows.indices.contains(indexPath.item) else { return }
            let row = imageRows[mappedIndex(indexPath.item)]
            displayedRows.remove(row)
            pruneInflight()
        }

        // MARK: - Position and navigation

        func resize(_ content: UIView, to bounds: CGRect) {
            // Capture the anchor before changing the scroll view's width or laying out any pages.
            restorePosition = restorePosition ?? lastPublished?.position ?? owner.requestedPosition
            if let pager, let layout = pager.collectionViewLayout as? UICollectionViewFlowLayout {
                layout.itemSize = bounds.size
                layout.invalidateLayout()
            }
            content.frame = bounds
            content.layoutIfNeeded()
            textHeights = [:]
            table?.reloadData()
            restore()
        }

        private var currentItem: Int? {
            guard let pager, pager.bounds.width > 0, !imageRows.isEmpty else { return nil }
            let item = Int((pager.contentOffset.x / pager.bounds.width).rounded())
            return min(max(0, item), imageRows.count - 1)
        }

        private func restore() {
            guard let position = restorePosition, !imageRows.isEmpty else { return }
            let row = owner.blocks.lastIndex(where: { $0.range.location <= position }) ?? 0
            if let table, table.bounds.width > 0, table.bounds.height > 0 {
                table.layoutIfNeeded()
                let range = owner.blocks[row].range
                let fraction = min(max(CGFloat(position - range.location) / CGFloat(max(range.length, 1)), 0), 0.999)
                let rect = table.rectForRow(at: IndexPath(row: row, section: 0))
                table.setContentOffset(CGPoint(x: 0, y: min(rect.minY + rect.height * fraction,
                    max(0, table.contentSize.height - table.bounds.height))), animated: false)
                // Keep the anchor while decoded images replace their estimated heights.
            } else if let pager, pager.bounds.width > 0, pager.bounds.height > 0 {
                pager.layoutIfNeeded()
                let item = mappedIndex(pageByRow[row] - 1)
                pager.setContentOffset(CGPoint(x: CGFloat(item) * pager.bounds.width, y: 0), animated: false)
                restorePosition = nil
            } else { return }
            publishPosition(force: true)
        }

        /// 是否处于用户拖动 / 惯性滑动。
        private var isUserScrolling: Bool {
            for scroll in [table, pager].compactMap({ $0 }) {
                if scroll.isTracking || scroll.isDragging || scroll.isDecelerating { return true }
            }
            return false
        }

        /// 是否处于用户拖动 / 惯性滑动 / 自动翻页过程中。
        private var isScrolling: Bool {
            displayLink != nil || isUserScrolling
        }

        /// 上报阅读位置；滚动过程中统一节流（含图片页码变化），
        /// 避免每张图片切换都触发上层 SwiftUI 大视图重算导致滑动卡顿。
        private func publishPosition(force: Bool = false) {
            let position: Int
            let page: Int
            if table != nil, let restorePosition, !owner.blocks.isEmpty {
                // A short last image cannot be aligned with the top of the viewport.
                let row = owner.blocks.lastIndex(where: { $0.range.location <= restorePosition }) ?? 0
                let range = owner.blocks[row].range
                position = max(range.location, min(restorePosition, NSMaxRange(range) - 1))
                page = pageByRow[row]
            } else if let table, let row = table.indexPathForRow(at: CGPoint(x: 1, y: max(0, table.contentOffset.y) + 1))?.row,
               owner.blocks.indices.contains(row) {
                let rect = table.rectForRow(at: IndexPath(row: row, section: 0))
                let range = owner.blocks[row].range
                let fraction = min(max((table.contentOffset.y - rect.minY) / max(rect.height, 1), 0), 0.999)
                let atBottom = table.contentOffset.y > 0 && table.contentOffset.y + table.bounds.height >= table.contentSize.height - 0.5
                if atBottom, let last = imageRows.last, row < last {
                    position = owner.blocks[last].range.location
                    page = imageRows.count
                } else {
                    position = range.location + Int(CGFloat(range.length) * fraction)
                    page = pageByRow[row]
                }
            } else if let item = currentItem {
                let index = mappedIndex(item)
                position = owner.blocks[imageRows[index]].range.location
                page = index + 1
            } else { return }
            let values = Progress(position: position, page: page, count: imageRows.count)
            guard lastPublished != values else { return }
            let now = CACurrentMediaTime()
            let throttle: CFTimeInterval = 0.25
            if !force {
                // 用户拖动/惯性滑动期间完全不回调上层 SwiftUI，滚动停止后统一上报最终位置，
                // 避免每张图片切换都触发阅读页整棵视图树重算造成掉帧。
                if isUserScrolling { return }
                if isScrolling, now - lastPublishTimestamp < throttle {
                    scheduleCoalescedPublish(after: throttle - (now - lastPublishTimestamp))
                    return
                }
            }
            publishCoalesce?.cancel()
            publishCoalesce = nil
            emitPosition(values, at: now)
        }

        private func emitPosition(_ values: Progress, at timestamp: CFTimeInterval) {
            lastPublishTimestamp = timestamp
            lastPublished = values
            let chapter = owner.chapter.id
            DispatchQueue.main.async { [weak self] in
                guard let self, self.owner.chapter.id == chapter, self.lastPublished == values else { return }
                self.owner.onPosition(values.position, values.page, values.count)
            }
        }

        private func scheduleCoalescedPublish(after delay: TimeInterval) {
            // 已有待执行的合并任务时不再重建，避免滚动每帧取消/创建 DispatchWorkItem。
            guard publishCoalesce == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.publishCoalesce = nil
                guard self.restorePosition == nil else { return }
                self.publishPosition(force: !self.isScrolling)
            }
            publishCoalesce = work
            DispatchQueue.main.asyncAfter(deadline: .now() + max(delay, 0.02), execute: work)
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            if restorePosition == nil { publishPosition() }
        }

        /// 条漫滚动到最底部后继续上滑进入下一章，到达最顶部后继续下滑进入上一章末尾。
        /// 只在手指抬起时触发，避免切章过程中新章节继续接收同一手势而滑动；同时收回越界偏移并暂停滚动。
        private func handleEdgeTurnOnRelease(_ scroll: UIScrollView) -> Bool {
            guard edgeDragActive, !edgeTurnConsumed, restorePosition == nil else { return false }
            guard let direction = ComicEdgeTurnPolicy.direction(
                offsetY: scroll.contentOffset.y,
                contentHeight: scroll.contentSize.height,
                boundsHeight: scroll.bounds.height,
                topInset: scroll.adjustedContentInset.top,
                bottomInset: scroll.adjustedContentInset.bottom
            ) else { return false }
            edgeTurnConsumed = true
            // 先回到可滚动边界并暂停滚动，取消橡皮筋回弹与惯性，确保新章节进来时不会自动继续滑动。
            let minimum = -scroll.adjustedContentInset.top
            let maximum = max(minimum, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
            scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x,
                                            y: min(max(scroll.contentOffset.y, minimum), maximum)), animated: false)
            scroll.isScrollEnabled = false
            pause()
            owner.onChapter(direction)
            DispatchQueue.main.async { [weak self] in
                self?.table?.isScrollEnabled = true
            }
            return true
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            restorePosition = nil
            if scrollView === table {
                edgeDragActive = true
                edgeTurnConsumed = false
            }
            if scrollView === pager { dragStart = scrollView.contentOffset.x }
            pause()
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if scrollView === table {
                let turned = handleEdgeTurnOnRelease(scrollView)
                edgeDragActive = false
                if turned { return }
            }
            if !decelerate {
                applyDeferredGeometryIfNeeded()
                if restorePosition == nil { publishPosition(force: true) }
            }
            guard scrollView === pager, let start = dragStart else { return }
            dragStart = nil
            let x = scrollView.contentOffset.x
            let end = max(0, scrollView.contentSize.width - scrollView.bounds.width)
            // Only a new swipe starting on a boundary may leave this chapter.
            if (start <= 1 && x < -24) || (start >= end - 1 && x > end + 24) {
                owner.onChapter(owner.mode.horizontalStep(forSwipeDirection: x < 0 ? 1 : -1))
            }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            applyDeferredGeometryIfNeeded()
            if restorePosition == nil { publishPosition(force: true) }
        }

        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
            applyDeferredGeometryIfNeeded()
            if restorePosition == nil { publishPosition(force: true) }
        }

        private func turn(_ direction: Int) {
            guard direction == -1 || direction == 1 else { return }
            currentZoom?.reset()
            resetClock()
            restorePosition = nil
            if let table, table.bounds.height > 0 {
                let bottom = max(0, table.contentSize.height - table.bounds.height)
                let y = table.contentOffset.y
                if direction > 0 ? y >= bottom - 0.5 : y <= 0.5 {
                    owner.onChapter(direction)
                } else {
                    let target = min(max(0, y + CGFloat(direction) * table.bounds.height), bottom)
                    table.setContentOffset(CGPoint(x: 0, y: target), animated: true)
                }
            } else if let pager, let item = currentItem {
                let next = mappedIndex(item) + direction
                guard imageRows.indices.contains(next) else { owner.onChapter(direction); return }
                let x = CGFloat(mappedIndex(next)) * pager.bounds.width
                pager.setContentOffset(CGPoint(x: x, y: 0), animated: true)
            }
        }

        // MARK: - Automatic paging

        private func resetClock() {
            timestamp = 0
            elapsed = 0
            remainder = 0
        }

        private func stopClock() {
            displayLink?.invalidate()
            displayLink = nil
            resetClock()
        }

        private func pause() {
            guard owner.autoPaging, displayLink != nil else { return }
            stopClock()
            owner.onPauseAutoPaging()
        }

        @objc private func tick(_ link: CADisplayLink) {
            let delta = timestamp == 0 ? 0 : min(0.1, link.timestamp - timestamp)
            timestamp = link.timestamp
            guard delta > 0 else { return }
            let seconds = max(1, owner.secondsPerScreen)
            if let table, table.bounds.height > 0, table.window != nil {
                let visible = table.visibleCells.compactMap { ($0 as? ComicRowCell)?.artwork }
                guard !visible.isEmpty, !visible.contains(where: { $0.isLoading }) else { return }
                if visible.contains(where: { !$0.retry.isHidden }) { pause(); return }
                elapsed += delta
                let bottom = max(0, table.contentSize.height - table.bounds.height)
                if table.contentOffset.y >= bottom - 0.5 {
                    if elapsed >= seconds { turn(1) }
                    return
                }
                restorePosition = nil
                // Carry fractional points across frames even on a pixel-aligned scroll view.
                let target = min(bottom, table.contentOffset.y + table.bounds.height * delta / seconds + remainder)
                table.contentOffset.y = target
                remainder = target - table.contentOffset.y
            } else if let pager, pager.window != nil, let item = currentItem,
                      let cell = pager.cellForItem(at: IndexPath(item: item, section: 0)) as? ComicPageCell {
                guard !cell.artwork.isLoading else { return }
                if !cell.artwork.retry.isHidden { pause(); return }
                elapsed += delta
                if elapsed >= seconds { turn(1) }
            }
        }
    }
}

final class ComicViewport: UIView {
    var onResize: ((UIView, CGRect) -> Void)?
    var content: UIView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let content { addSubview(content) }
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let content, content.frame != bounds, bounds.width > 0, bounds.height > 0 else { return }
        onResize?(content, bounds)
    }
}

/// At 1× the table or collection owns all one-finger pans. Once zoomed, the
/// viewport takes over both axes until a pinch or double tap restores 1×.
private final class ComicZoomView: UIScrollView, UIScrollViewDelegate {
    private let canvas = UIView()
    weak var pairedScroll: UIScrollView?
    var onZoom: (() -> Void)?

    init(content: UIView) {
        super.init(frame: .zero)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = 3
        bouncesZoom = false
        bounces = false
        contentInsetAdjustmentBehavior = .never
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        panGestureRecognizer.isEnabled = false
        addSubview(canvas)
        canvas.addSubview(content)
        content.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard canvas.bounds.size != bounds.size else { return }
        reset()
        canvas.frame = CGRect(origin: .zero, size: bounds.size)
        contentSize = bounds.size
    }

    func reset() {
        guard zoomScale != 1 else { return }
        setZoomScale(1, animated: false)
    }

    func toggle(at point: CGPoint) {
        if zoomScale > 1 {
            setZoomScale(1, animated: true)
        } else {
            let size = CGSize(width: bounds.width / 2, height: bounds.height / 2)
            zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                            width: size.width, height: size.height), animated: true)
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { canvas }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        let zoomed = zoomScale > 1
        if zoomed { onZoom?() }
        if panGestureRecognizer.isEnabled != zoomed { panGestureRecognizer.isEnabled = zoomed }
        if pairedScroll?.isScrollEnabled == zoomed { pairedScroll?.isScrollEnabled = !zoomed }
    }
}

private final class ComicRowCell: UITableViewCell {
    let artwork = ComicArtwork()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        isAccessibilityElement = false
        artwork.rowCell = self
        contentView.addSubview(artwork)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        artwork.frame = contentView.bounds
    }
}

private final class ComicPageCell: UICollectionViewCell {
    let artwork = ComicArtwork()
    lazy var zoom = ComicZoomView(content: artwork)

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(zoom)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        zoom.frame = contentView.bounds
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        zoom.reset()
    }
}

/// 限制同时解码的图片数量，并按任务优先级放行：可见页优先于预取，避免预取占住名额。
private actor ComicImageDecodeGate {
    private struct Waiter {
        let priority: TaskPriority
        let sequence: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    static let shared = ComicImageDecodeGate(limit: 2)
    private var active = 0
    private let limit: Int
    private var waiters: [Waiter] = []
    private var nextSequence = 0

    init(limit: Int) { self.limit = limit }

    func acquire(priority: TaskPriority) async {
        if active < limit, waiters.isEmpty {
            active += 1
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            waiters.append(Waiter(priority: priority, sequence: nextSequence, continuation: continuation))
            nextSequence += 1
        }
    }

    func release() {
        if waiters.isEmpty {
            active = max(0, active - 1)
        } else {
            // 选出优先级最高（rawValue 越大越高）且最早排队的等待者，直接把名额交给它。
            var best = 0
            for index in waiters.indices {
                let candidate = waiters[index]
                let current = waiters[best]
                if candidate.priority.rawValue > current.priority.rawValue ||
                    (candidate.priority.rawValue == current.priority.rawValue && candidate.sequence < current.sequence) {
                    best = index
                }
            }
            let next = waiters.remove(at: best)
            next.continuation.resume()
        }
    }
}

private final class ComicArtwork: UIView {
    enum PageBackground {
        case image
        case reader(UIColor)
    }

    weak var rowCell: UITableViewCell?
    let picture = UIImageView()
    let caption = UILabel()
    let loadingIcon = UIImageView()
    let retry = UIButton(type: .system)
    var task: Task<Void, Never>?
    var onRetry: (() -> Void)?
    var retryIdentifier: String?
    /// 是否正在加载图片（黑底 + 旋转刷新图标）。
    private(set) var isLoading = false
    private let notesView = UITextView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        picture.contentMode = .scaleAspectFit
        picture.isAccessibilityElement = true
        caption.numberOfLines = 0
        caption.textAlignment = .center
        let symbol = UIImage.SymbolConfiguration(pointSize: 20, weight: .semibold)
        loadingIcon.image = UIImage(systemName: "arrow.clockwise", withConfiguration: symbol)
        loadingIcon.tintColor = UIColor.white.withAlphaComponent(0.88)
        loadingIcon.contentMode = .center
        loadingIcon.isHidden = true
        loadingIcon.isUserInteractionEnabled = false
        notesView.isEditable = false
        notesView.isSelectable = false
        notesView.isScrollEnabled = false
        notesView.isUserInteractionEnabled = false
        notesView.backgroundColor = .clear
        notesView.textContainerInset = .zero
        notesView.textContainer.lineFragmentPadding = 0
        notesView.isHidden = true
        retry.setTitle("重试图片", for: .normal)
        retry.addTarget(self, action: #selector(retryImage), for: .touchUpInside)
        for view in [picture, caption, notesView, loadingIcon, retry] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let noteHeight = notesView.isHidden
            ? 0
            : min(bounds.height / 4, notesView.sizeThatFits(CGSize(width: bounds.width, height: .greatestFiniteMagnitude)).height)
        notesView.frame = CGRect(x: 0, y: bounds.height - noteHeight, width: bounds.width, height: noteHeight)
        let area = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height - noteHeight)
        picture.frame = area
        caption.frame = area.insetBy(dx: 16, dy: 12)
        loadingIcon.frame = CGRect(x: area.midX - 14, y: area.midY - 14, width: 28, height: 28)
        retry.frame = CGRect(x: 20, y: max(0, area.height - 56), width: max(0, area.width - 40), height: 44)
    }

    /// 图片页使用纯黑底色（未加载时显示黑底 + 刷新图标），文字页沿用阅读背景色。
    func setPageBackground(_ style: PageBackground) {
        switch style {
        case .image: backgroundColor = .black
        case .reader(let color): backgroundColor = color
        }
    }

    func setLoading(_ loading: Bool) {
        isLoading = loading
        loadingIcon.isHidden = !loading
        if loading {
            guard loadingIcon.layer.animation(forKey: "comic.loading.spin") == nil else { return }
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0
            spin.toValue = CGFloat.pi * 2
            spin.duration = 1.0
            spin.repeatCount = .infinity
            spin.isRemovedOnCompletion = false
            loadingIcon.layer.add(spin, forKey: "comic.loading.spin")
        } else {
            loadingIcon.layer.removeAnimation(forKey: "comic.loading.spin")
        }
    }

    func setNotes(_ text: String) {
        notesView.font = caption.font
        notesView.textColor = caption.textColor
        notesView.text = text
        notesView.isHidden = text.isEmpty
        setNeedsLayout()
    }

    func reset() {
        task?.cancel()
        task = nil
        onRetry = nil
        picture.image = nil
        picture.isHidden = true
        caption.text = nil
        notesView.text = nil
        notesView.isHidden = true
        setRetryVisible(false)
        setLoading(false)
        setNeedsLayout()
    }

    func resumeIfCancelled() {
        if task?.isCancelled == true, picture.image == nil, retry.isHidden { onRetry?() }
    }

    func show(_ image: UIImage) {
        picture.image = image
        picture.isHidden = false
        caption.text = nil
        setRetryVisible(false)
        setLoading(false)
    }

    func setRetryVisible(_ visible: Bool) {
        retry.isHidden = !visible
        retry.isAccessibilityElement = visible
        retry.accessibilityElementsHidden = !visible
        retry.accessibilityIdentifier = visible ? retryIdentifier : nil
        // UITableView caches the accessibility children of nested content. Replace
        // the failed row's label and button when an asynchronous retry succeeds.
        if let rowCell {
            if visible { rowCell.accessibilityElements = [caption, retry] }
            else if picture.isHidden { rowCell.accessibilityElements = [caption] }
            else { rowCell.accessibilityElements = [picture] }
        }
    }

    @objc private func retryImage() { onRetry?() }
}
