# 变动记录（CHANGELOG）

> 每次改动在文件顶部追加一条记录，勿删除历史条目。

## 2026-12-31（缓存进度条移入状态栏细线 + 条漫越界切章改为松手触发且不再续滑）

- **类型**：体验优化 / 修复
- **改动摘要**：
  1. 缓存进度条不再遮挡画面（`App/Features/Media/CacheStatusOverlay.swift`）：去掉顶部黑色胶囊浮层（图标、任务数、百分比与阴影），改为贴合顶部状态栏下沿的 3pt 细进度线（主题强调色填充 + 半透明轨道，左右留 10pt 边距），只占状态栏安全区底部边缘，不覆盖阅读、漫画或视频内容；仍保留 `cache.statusBar` 无障碍标识与进度汇总朗读。
  2. 条漫边界切章改为松手触发（`App/Features/Reader/ReaderComicView.swift`）：去掉拖动过程中 `scrollViewDidScroll` 即时切章，改为在 `scrollViewDidEndDragging` 松手时按 `ComicEdgeTurnPolicy` 判断是否越过顶部 / 底部阈值；切章前先把越界偏移收回到可滚动边界并临时关闭滚动一个事件循环，取消橡皮筋回弹与惯性，避免新章节接手同一手势继续滑动或跳动。
  3. 保持滑到底 / 滑到顶后再滑一下才进入上一章末尾 / 下一章顶部的交互；每次拖动只触发一次，松手后可再次触发；仅响应用户拖动，惯性滑动与自动翻页保持原逻辑。
  4. 更新测试（`Tests/LegadoReaderTests/ReaderScrollGeometryTests.swift`）：覆盖拖动超过阈值但未松手不切章、松手触发一次、偏移收回边界、滚动临时锁定并自动恢复、松手后可再次触发。
- **关键文件**：
  - `App/Features/Media/CacheStatusOverlay.swift`
  - `App/Features/Reader/ReaderComicView.swift`
  - `Tests/LegadoReaderTests/ReaderScrollGeometryTests.swift`
- **验证**：`scripts/check_embedded_js.py` 13 段内嵌 JS 通过；`scripts/tests` 8 项单测通过；改动文件无尾随空格、`git diff --check` 通过；本机为 Windows 无 Xcode，编译与真机手感以 GitHub Actions `Build IPA` 与实机验证为准。
- **构建记录**：提交 `6bf15cb`，GitHub Actions `Build IPA` [run #39](https://github.com/cbb0924/test/actions/runs/52991505521) 结论 `success`（前两次因 macOS 运行器排队 15 分钟未分配被系统取消，第三次重跑成功）；产物 `artifacts/legado-unsigned.ipa`，SHA256 `93dc336fabd6ac9d6a757c302f4f3deb0aaa29ff598e2710ad83bc3e70f66b1d`。

## 2026-12-31（条漫滚动边界越界自动切换上一章 / 下一章）

- **类型**：功能 / 体验优化
- **改动摘要**：
  1. 边界越界切章策略（`Sources/LegadoCore/Book/ReaderInteractionPolicies.swift`）：新增 `ComicEdgeTurnPolicy`，按当前纵向偏移、内容高度、可视高度与内边距判断是否越过顶部 / 底部边界达到 `44pt` 拖动阈值，返回 `1`（下一章）、`-1`（上一章）或 `nil`；内容不足一屏时上下边界重合，两个方向仍可分别触发。
  2. 条漫滚动切章（`App/Features/Reader/ReaderComicView.swift`）：纵向表格开启 `alwaysBounceVertical`，用户拖动过程中到达最底部后继续上滑越界即请求下一章（从新章顶部开始）；到达最顶部后继续下滑越界即请求上一章并定位到上一章末尾（复用现有 `moveChapter(-1, fromPageEdge: true)` 路径）；每次拖动只触发一次，防止回弹或章节切换前重复触发；仅响应用户拖动，惯性滑动与自动翻页不受影响；到达首章 / 末章时由上层现有守卫拦截并自然回弹。
  3. 新增测试：`Tests/LegadoCoreTests/ReaderInteractionPoliciesTests.swift` 覆盖阈值内外、边界内边距、短内容与未布局场景；`Tests/LegadoReaderTests/ReaderScrollGeometryTests.swift` 覆盖纵向漫画上下边界拖动触发、阈值内不触发、单次拖动只触发一次与松手后可再次触发。
- **关键文件**：
  - `Sources/LegadoCore/Book/ReaderInteractionPolicies.swift`
  - `App/Features/Reader/ReaderComicView.swift`
  - `Tests/LegadoCoreTests/ReaderInteractionPoliciesTests.swift`
  - `Tests/LegadoReaderTests/ReaderScrollGeometryTests.swift`
- **验证**：`scripts/check_embedded_js.py` 13 段内嵌 JS 通过；`scripts/tests` 8 项单测通过；改动文件无尾随空格、`git diff --check` 通过；本机为 Windows 无 Xcode，编译与实机手势效果以 GitHub Actions `Build IPA` 与实机验证为准。
- **构建记录**：提交 `1794a9f`，GitHub Actions `Build IPA` [run #38](https://github.com/cbb0924/test/actions/runs/52977700869) 结论 `success`；产物 `artifacts/legado-unsigned.ipa`，SHA256 `fb9369f47f7d150408eda20ad97b8d39fb47cd3e91061f37fb350c436ce3f121`。

## 2026-12-31（修复启动瞬间闪现空书源 / 空书架导入提示页）

- **类型**：修复 / 体验优化
- **改动摘要**：
  1. 书源与书架首次读取完成标记：`SourceLibraryModel`、`BookLibraryModel` 新增 `@Published didFinishInitialLoad`，在首次 `load()` 完成（无论成功或失败）后置为 `true`，供启动页面区分「尚未加载完成」与「确实为空」。
  2. 发现页启动占位（`ExploreView`）：首次读取书源未完成时不再提前渲染「暂无发现书源 / 添加书源」空状态，改为展示与书源列表同布局的轻量骨架占位（含标题右侧数量骨架）；读取完成后再显示真实书源分组或真正的空状态。
  3. 书架页启动占位（`RootTabView` 中 `BookshelfView`）：首次读取书架未完成时不再提前渲染「书架还是空的 / 添加书源」默认引导页，按当前宫格列数 / 列表布局展示骨架占位；读取完成后再显示真实书籍或真正的空书架引导，避免进入 App 时错误页面一闪而过。
- **关键文件**：
  - `App/Features/Sources/SourceLibraryModel.swift`、`App/Features/Books/BookLibraryModel.swift`
  - `App/Features/Explore/ExploreView.swift`、`App/RootTabView.swift`
- **验证**：`scripts/check_embedded_js.py` 13 段内嵌 JS 通过；`scripts/tests` 8 项单测通过；改动文件无尾随空格、`git diff --check` 通过；本机为 Windows 无 Xcode，编译与启动效果以 GitHub Actions `Build IPA` 与实机验证为准。
- **构建记录**：提交 `230f9b4`，GitHub Actions `Build IPA` [run #37](https://github.com/cbb0924/test/actions/runs/52939680760) 结论 `success`；产物 `artifacts/legado-unsigned.ipa`，SHA256 `2dd0b6e61316c2b1a72cb2b293c7a4d0b9e8a05c00bf8ee0dd778a4f2f474ae3`。

## 2026-12-31（漫画滑动逐张卡顿深度优化：对齐安卓解码策略 + 滚动期间零重排/零 SwiftUI 回调）

- **类型**：性能优化 / 修复
- **改动摘要**：
  1. 解码尺寸对齐安卓 Glide 按屏幕宽度解码（`App/Features/Reader/ReaderComicView.swift`）：原 `decodeTargetWidth` 使用竖屏最长边（`max(width, height) * scale * 0.8`）约 2044px，明显大于实际显示像素宽度；改为按阅读区域实际宽度 × 屏幕缩放计算（竖屏约 1179px，上限 2560px），并兼容旋转图片的宽高计算；总像素上限 9M 调整为 8M，减少大图解码耗时、纹理上传与内存抖动；无需缩放且方向正常时直接 `CGImageSourceCreateImageAtIndex` 解码原图，省去缩略图重采样开销。
  2. 滚动期间不再修改表格几何：用户拖动/惯性滑动时 `updateSize` 仅记录真实宽高比、不执行 `beginUpdates/endUpdates`，滚动停止（`scrollViewDidEndDragging` 无惯性 / `didEndDecelerating` / `didEndScrollingAnimation`）后保留顶部行锚点合并执行一次重排；离线缓存比例预读、在线预取完成都通过同一套延迟重排逻辑，解决每张图片到达都触发表格重排卡一下的问题。
  3. 滚动期间不再回调上层 SwiftUI：`ReaderComicView` 位置上报在用户拖动/惯性滑动期间完全暂停（页码变化也不例外），滚动停止时强制上报最终位置；自动翻页仍按 0.25s 节流更新。避免每张图片进入视口都触发 `ReaderView` 整棵大视图重算、进度保存与阅读记录检查，解决「每次出现一张图片卡一次」。
  4. 解码并发按优先级放行：`ComicImageDecodeGate` 等待队列记录任务优先级与排队序号，释放名额时优先放行可见页（`.userInitiated`）再放行预取（`.utility`）；`Task.detached` 解码挂接取消处理，任务被取消时不再继续无意义解码；图片任务支持在预取被可见页复用时提升优先级。
  5. 快速滑动清理过期任务：记录屏幕可见图片行，按「可见行及前后预取窗口」清理已滑出窗口的共享加载任务，避免旧任务占满解码名额与带宽；预取完成后立即记录宽高比，尚未布局到的行直接按真实高度排版，进一步减少滚动中重排；补全加载失败回调的章节一致性与取消错误处理（共享任务被清理时仍在屏幕上的图片自动重新排队）。
- **关键文件**：
  - `App/Features/Reader/ReaderComicView.swift`
- **验证**：`scripts/check_embedded_js.py` 13 段内嵌 JS 通过；`scripts/tests` 8 项单测通过；改动文件无尾随空格、`git diff --check` 通过；本机为 Windows 无 Xcode，编译与真机滑动流畅度以 GitHub Actions `Build IPA` 与实机验证为准。
- **构建记录**：提交 `d99e4c3`，GitHub Actions `Build IPA` [run #36](https://github.com/cbb0924/test/actions/runs/52911497575) 结论 `success`；产物 `artifacts/legado-unsigned.ipa`，SHA256 `32bed0bb50caaf1eae4c8660c549f709c5c36a3fa212160f421dd85ffcb33eaa`。

## 2026-12-31（侧边栏拖动手势与性能修复 + 漫画/图库滑动流畅化与黑底刷新占位 + 冷启动隐藏分组零闪现 + 构建任务排队）

- **类型**：修复 / 性能优化
- **改动摘要**：
  1. 侧边栏拖动不跟随、重影卡顿修复（`App/Features/Modules/ModuleViews.swift`）：把手上次改动将手势挂在 `.position` 之前的视图上，`DragGesture` 默认本地坐标系随把手移动，位移与视图位置形成反馈回路（把手只移动约一半距离并来回抖动）；改为 `DragGesture(minimumDistance: 0, coordinateSpace: .global)` 使用固定屏幕坐标系计算位移，拖动严格跟手。同时去掉透明浮层窗口内的 `.ultraThinMaterial` 毛玻璃与移动阴影（透明窗口上的毛玻璃无法模糊主窗口，且每帧离屏重算模糊会掉帧并留下拖影），把手与面板改用不透明纯色背景，把手去掉拖拽时逐帧动画。
  2. 漫画 / 图库滑动卡顿优化（`App/Features/Reader/ReaderComicView.swift`、`App/Features/Media/MediaCenterViews.swift`）：图片解码改按目标显示宽度缩放（约屏幕像素宽 1.4 倍）并限制总像素数，取消 4096 固定上限避免超大位图解码与纹理上传卡顿；新增解码并发闸门（漫画与图库各自最多同时解码 2 张），可见页 `userInitiated`、预加载 `utility` 低优先级，预加载总数超过 6 个时暂停新的预取；离线/缓存图片宽高比预读改为只读图片头部像素信息，不再逐张生成缩略图；纵向模式按图片序号预取前一张、后两张（修复中间夹文字段落时无法预取到下一张图的问题）；同一轮事件循环内多张图片返回时合并为一次表格行高重排，文字行高度缓存；滚动过程中对连续阅读位置上报节流（5Hz），页码变化与滚动停止时立即上报，减少上层 SwiftUI 大视图重算。
  3. 未加载图片占位统一为「黑底 + 旋转刷新图标」：漫画页在图片未到达时显示纯黑背景与旋转 `arrow.clockwise` 图标（`ComicArtwork` 旋转动画），图片到达后直接替换，不再使用 `UIActivityIndicatorView`；图库缩略图与全屏图片查看同步改为黑底 + 旋转刷新图标（`DesignSystem.swift` 新增通用 `ReadingRefreshIcon`），并清理空白占位。
  4. 冷启动隐藏分组零闪现（`Sources/LegadoCore/Domain/SourceGroupLockStore.swift`）：书源到分组的映射持久化到 `UserDefaults`（`source.groupMapping.v1`），启动时同步读取，书源列表异步加载完成前也能立即判断隐藏分组书源，书架、阅读记录、媒体库不再先显示全部再隐藏；映射变化时递增 `revision` 通知观察者刷新（书源导入、分组调整后立即生效）。
  5. 构建任务排队（`.github/workflows/build-ipa.yml`、`scripts/ci_ipa.py`）：`concurrency` 改为 `cancel-in-progress: false`，同一分支已有打包任务时新任务排队等待其结束，不再取消旧任务或并行运行两个打包任务；`ci_ipa.py --wait` 在等待目标 run 前先等待同工作流其他进行中任务结束并打印进度，避免重复触发或相互影响。
  6. 新增单测：`sourceGroupMappingPersistsAcrossRelaunchForStartupHiding`（分组映射冷启动持久化与变更通知）。
- **关键文件**：
  - `App/Features/Modules/ModuleViews.swift`、`App/Features/Reader/ReaderComicView.swift`、`App/Features/Media/MediaCenterViews.swift`、`App/DesignSystem.swift`
  - `Sources/LegadoCore/Domain/SourceGroupLockStore.swift`
  - `Tests/LegadoCoreTests/SourceGroupLockStoreTests.swift`
  - `.github/workflows/build-ipa.yml`、`scripts/ci_ipa.py`
- **验证**：`scripts/check_embedded_js.py` 13 段内嵌 JS 通过；`scripts/tests` 8 项单测通过；`scripts/ci_ipa.py` 通过 `py_compile`；改动文件无尾随空格、`git diff --check` 通过；本机为 Windows 无 Xcode，编译与真机交互/流畅度以 GitHub Actions `Build IPA` 与实机验证为准。
- **构建记录**：提交 `382c777`（功能提交 `f2995c9`，编译修复 `382c777`：`ReadingRefreshIcon` 移出 `View` 扩展并补充显式初始化方法），GitHub Actions `Build IPA` [run #35](https://github.com/cbb0924/test/actions/runs/52858382702) 结论 `success`；产物 `artifacts/legado-unsigned.ipa`，SHA256 `3dae739427dc728f4fd912964394e2c36d7d12a8c92d46f31412b246a51cd33f`。

## 2026-12-31（隐藏分组过滤补齐阅读记录 / 统计 / 搜索 + 侧边栏交互修复 + 按钮整块可点规则）

- **类型**：修复 / 体验优化 / 规则
- **改动摘要**：
  1. 阅读记录与统计页隐藏分组过滤补齐：`ReadRecord` 新增可选 `origin`（书源地址）与 `bookUrl` 字段（旧记录缺省为空、向后兼容），`ReadingActivityService.addingReadTime` 支持写入并在旧记录缺少来源时补写；`SourceGroupLockStore.hiddenBookNames(books:records:mediaItems:)` 统一汇总书架书籍、阅读记录来源与媒体库条目对应的隐藏书名；`ReadingHistoryView` 与 `ReadingStatisticsView` 均改用该集合，阅读记录按书籍分组、搜索、时间轴及统计页今日阅读 / 总览 / 热力图 / 单日时间轴摘要全部排除隐藏分组书籍的数据；统计模型新增 `statistics(excludingBookNames:)` 与 `heatmapDays(weeks:excludingBookNames:)`。
  2. 书源与书籍搜索过滤隐藏分组：`SearchView`（书架首页搜索）新增 `availableSources` 排除隐藏分组书源，`scopedSources`、书源数量、搜索范围展示、范围选择面板与结果列表（`visibleBooks`）同步过滤并在分组隐藏时忽略已选隐藏分组；发现页「搜索书源」`ExploreSourceSearchView` 结果排除隐藏分组下的书源；`SearchScopeSheet` 的分组与书源列表仅展示未隐藏项。
  3. 侧边栏交互修复：`SidebarHitRegions` 改为 `update(enabled:handle:panel:)` / `contains(_:)`，由 `AppSidebarHost` 在每次布局时同步写入命中区域，并在把手手势结束（点击开合与拖动换边 / 换位置）时立即按最终位置更新，不再依赖 `onChange` 异步回写，解决拖动一次后无法再拖动或点击打开的问题；把手增加 8pt 透明热区并设置 `contentShape`，使贴近边缘点击也能命中；侧边栏关闭、一键上锁、返回 / 设置 / 收起、音乐与朗读快捷按钮补齐 `contentShape` 与更大的点击尺寸，整枚按钮均可点击。
  4. 解锁弹窗与行内按钮整块可点：`GroupLockPromptSheet` 的解锁 / 隐藏 / 修改密码 / 取消隐藏提交按钮撑满整行（`minHeight: 44` + `readingFullHitArea()`），`SourceGroupSelectionView` 分组行、`SearchScopeSheet` 分组 / 书源行、`SourceManagementView` 已隐藏分组行与多选行、阅读记录日期筛选与搜索提示按钮统一补齐整块命中区域；新增通用修饰符 `(View).readingFullHitArea()`（`DesignSystem.swift`）。
  5. 项目规则新增「按钮整块可点」：写入 `.workbuddy/RULES.md` 第 3 节，要求所有按钮与可点行（特别是 `.buttonStyle(.plain)`、Form/List 行内按钮、带胶囊 / 圆形背景的图标按钮）整个视觉区域可响应点击，label 需撑满并配合 `.readingFullHitArea()` / `.contentShape(Rectangle())`，必要时增大点击尺寸。
  6. 新增单测：`hiddenBookNamesIncludeShelfBooksAndReadRecords`、`readRecordStoresOriginAndDecodesLegacyPayload`（覆盖隐藏书名汇总、解锁恢复、记录保存来源与旧记录 JSON 兼容解码）。
- **关键文件**：
  - `Sources/LegadoCore/Domain/LibraryModels.swift`、`Sources/LegadoCore/Domain/SourceGroupLockStore.swift`、`Sources/LegadoCore/Persistence/ReadingActivityRepository.swift`
  - `App/Features/Activity/ReadingActivityModel.swift`、`ReadingHistoryView.swift`、`ReadingStatisticsView.swift`
  - `App/RootTabView.swift`、`App/Features/Explore/ExploreView.swift`、`App/Features/Sources/GroupLockViews.swift`、`SourceManagementView.swift`
  - `App/Features/Modules/ModuleViews.swift`、`App/DesignSystem.swift`、`.workbuddy/RULES.md`
  - `Tests/LegadoCoreTests/SourceGroupLockStoreTests.swift`
- **验证**：`scripts/check_embedded_js.py` 13 段内嵌 JS 通过；`scripts/tests` 8 项单测通过；改动文件无尾随空格、`git diff --check` 通过；本机为 Windows 无 Xcode，编译与实机交互以 GitHub Actions `Build IPA` 与实机验证为准。
- **构建记录**：提交 `df4d04c`（修复提交 `d8e245f`），GitHub Actions `Build IPA` [run #33](https://github.com/cbb0924/test/actions/runs/52847044457) 结论 `success`；产物 `artifacts/legado-unsigned.ipa`，SHA256 `035853b42987d0aae5df860c7b63e44737b1ec2e6b05eff29d5512f5d8694eaf`。

## 2026-12-31（书源分组密码锁与隐藏内容过滤 + 侧边栏一键上锁 + 发现页取消置顶 + 书源分组选择 + 漫画与图库翻页卡顿优化）

- **类型**：功能 / 体验优化 / 修复
- **改动摘要**：
  1. 书源分组密码锁：新增 `SourceGroupLockStore`（`Sources/LegadoCore/Domain/SourceGroupLockStore.swift`），每个书源分组可单独设置 4 位以上密码（CryptoKit SHA256 加盐迭代 64 次存储于 `UserDefaults` 的 `source.groupLocks.v1`），各分组密码互不相同；已解锁分组仅保存在内存，App 重启或执行「一键上锁」后全部重新隐藏；无分组书源归入「未分组」，`local` 本地书源永不锁定；同一书源属于多个分组时任一分组锁定即视为锁定。
  2. 发现页分组长按操作：`ExploreView` 分组文件夹新增长按菜单——未设密码时提供「隐藏」（设置密码），已隐藏时可「解锁 / 修改密码 / 取消隐藏」，本次会话已解锁时可「重新隐藏 / 修改密码 / 取消隐藏」；隐藏后的分组文件夹只显示锁图标与「已隐藏」胶囊，点击弹出密码输入框（`GroupLockPromptSheet`），验证通过后本会话内保持展开，其下书源正常显示与使用。
  3. 发现页书源取消置顶：书源长按菜单的置顶项改为状态切换，已置顶显示「取消置顶」（`SourceLibraryModel.unpinFromTop` 移除置顶标记并重置自定义排序），未置顶仍为「置顶」。
  4. 全 App 隐藏内容过滤：书源管理页、书架、阅读记录（书籍分组、搜索与阅读时间轴）、书香/媒体中心（歌曲、视频播放单、图库文件夹与全屏查看）、整书离线页（音乐 / 视频 / 图库 / 文字漫画缓存记录与任务）以及缓存下载的书源选择列表，均按 `SourceGroupLockStore.isSourceLocked` 过滤隐藏分组下的书源及其书籍、记录与缓存；`GroupLockContentFilter` 统一处理媒体库条目（按 `bookURL`、`bookName`、来源书源）与文件夹（整夹条目全部隐藏才隐藏，旧版无来源字段的图库条目按文件夹名兜底）。
  5. 书源管理页与侧边栏：书源管理页分组筛选显示 `🔒` 前缀并列出「已隐藏的分组」入口，选择锁定分组或点击隐藏分组时弹出密码框，解锁后自动选中；侧边栏新增「隐私锁定」卡片，显示已隐藏分组与加密数量并提供「一键上锁」，把所有已解锁分组重新锁定（含本次会话输入过密码的分组）。
  6. 书源编辑页分组选择：`SourceEditorView` 的 `bookSourceGroup` 字段由纯文本输入改为 `SourceGroupSelectionView`，可从已有分组多选勾选，也可在底部输入名称现场新增分组，保存回写为逗号分隔的分组字符串。
  7. 漫画 / 图库翻页卡顿优化：`ReaderComicView` 协调器改为共享同页 inflight 图片解码任务、取消旧任务、图片缓存由 48MB 提升至 160MB、加载当前页后预取相邻页（纵向 `row+1/row+2`、分页模式前后各一页）、离线缓存图片在后台批量预读宽高比并保留可见锚点一次刷新行高，避免逐张 `beginUpdates/endUpdates` 抖动；`ChapterImageLoader` 新增 `cachedFileURL` 供离线比例预读；`MediaCenterViews` 新增 `MediaImageCache`（`NSCache` + `CGImageSourceCreateThumbnailAtIndex` 后台缩略图解码）与 `MediaThumbnailView`，图库文件夹缩略图与全屏查看改为异步解码缓存，不再在主线程同步 `UIImage(contentsOfFile:)`；图库缓存图片时写入来源书源（`bookURL`、`bookName`、`origin`）以便隐藏过滤。
- **关键文件**：
  - `Sources/LegadoCore/Domain/SourceGroupLockStore.swift`（新建）、`App/Features/Sources/GroupLockViews.swift`（新建：密码弹窗、分组多选、内容过滤）
  - `App/Features/Explore/ExploreView.swift`、`App/Features/Sources/SourceLibraryModel.swift`、`SourceManagementView.swift`、`SourceEditorView.swift`
  - `App/RootTabView.swift`、`App/Features/Activity/ReadingActivityModel.swift`、`ReadingHistoryView.swift`、`App/Features/Media/MediaCenterViews.swift`、`App/Features/Settings/LibraryTransferViews.swift`、`App/Features/Modules/ModuleViews.swift`、`App/Features/Reader/ReaderComicView.swift`
  - `Sources/LegadoCore/Book/ChapterImages.swift`、`Sources/LegadoCore/Media/MediaLibrary.swift`、`GalleryCacheService.swift`、`Sources/LegadoCore/Persistence/ReadingActivityRepository.swift`
  - `Tests/LegadoCoreTests/SourceGroupLockStoreTests.swift`（新建）、`Package.swift`、`Legado.xcodeproj/project.pbxproj`
- **验证**：`scripts/check_embedded_js.py` 13 段内嵌 JS 通过；`scripts/tests` 8 项单测通过；改动及新增文件无尾随空格、`git diff --check` 通过；新增 `SourceGroupLockStoreTests` 覆盖分组独立密码与重启重锁、`lockAll`/`lockGroup`/`removeLock`、短密码拒绝、多分组与未分组映射、图库缓存来源记录、阅读时间轴排除隐藏书籍；`Legado.xcodeproj/project.pbxproj` 已登记 `SourceGroupLockStore.swift` 与 `GroupLockViews.swift`，`Package.swift` 的 `LegadoAppModels` 已排除 `Sources/GroupLockViews.swift`；本机为 Windows 无 Xcode，编译与实机效果以 GitHub Actions `Build IPA` 与实机验证为准。
- **构建记录**：提交 `738b41c`（功能提交 `961816d`，随后修复 `SourceGroupLockError` 的并发隔离与书源分组绑定可选值编译错误），GitHub Actions `Build IPA` [run #31](https://github.com/cbb0924/test/actions/runs/52841402513) 结论 `success`；产物 `artifacts/legado-unsigned.ipa`（SHA256 `72ba4a0736977ef9f279cffbef65c583ae927e475b96ddc2d0add4b469e151ce`）。

## 2026-12-30（书架列数记忆 + 发现页书源分组 + 后台缓存与全局缓存状态条 + 置顶动效统一 + 书源兼容与审计）

- **类型**：修复 / 功能 / 体验优化
- **改动摘要**：
  1. 书架布局记忆：`BookshelfView` 新增 `@AppStorage("bookshelfLastGridLayout")`，切到列表后再点宫格会恢复上次选择的列数，不再退回自动列数；首次进入仍默认自动列数。
  2. 发现页书源分组：`ExploreView` 按书源分组（`SourceCatalogIndex.Entry.groups` 首项，未分组排最后）以文件夹样式展示，新增组头（文件夹图标、组名、书源数量、展开箭头），可点击收起 / 展开，默认全部展开；组内仍保留原书源行、置顶徽章、长按菜单与删除确认定位。
  3. 书架操作页点击区域：`BookshelfActionSheet` 的操作行与「书架布局」按钮内容撑满整行并设置 `contentShape(Rectangle())`，点击按钮右侧空白区域同样生效。
  4. 后台缓存不中断：`VideoCacheStore` 与 `AudioTrackCache` 改为 `ObservableObject`，缓存任务由 Store 持有并发布任务进度 / 错误，播放页仅通过 Combine 订阅，退出视频或音频播放页不再取消缓存；使用后台任务申请延长执行时间，队列清空后释放。整书离线页面新增「音乐缓存任务」「视频缓存任务」分区，展示进度并支持取消；模块切换时统一取消未完成任务。
  5. 全局缓存状态条：新增 `CacheActivityCenter` 与 `CacheStatusOverlayView`，汇总文字 / 漫画整书离线、音乐、视频、图库图片缓存任务的数量与总进度，显示在全局浮层窗口顶部（手机状态栏区域），支持多类任务并行时的平均进度与自动隐藏。
  6. 置顶动画统一：歌单 / 播放单 / 图库文件夹（`MediaCollectionHomeView`）与文件夹条目（`MediaFolderDetailView`）的左滑置顶改为与长按置顶一致的弹簧动画，并通过行标识重置已滑开的行，修复左滑点置顶后行卡住再跳到顶部的问题。
  7. 书源脚本兼容优化：新增 `RhinoScriptCompatibility`，在 JavaScript 规则与 `jsLib` 执行前为 Rhino 允许的数组解构箭头参数补括号（`.map([a,b] => ...)` → `.map(([a,b]) => ...)`），跳过字符串 / 正则 / 注释 / 模板字面量，覆盖 6 个发现页脚本报 `Malformed arrow function parameter list` 的书源；`jsLib` 支持 `{ "库名": "脚本地址" }` JSON 配置，对 CryptoJS 注入内嵌离线实现 `EmbeddedCryptoJS`（3.1.9-1），修复 4 个使用 `CryptoJS.AES/MD5` 的书源；`BookExploreService.parseKinds` 解析前清理 NUL / 零宽字符并修复漏写起始引号的分类标题，修复 `读万卷书`、`免费小说` 等旧 JSON5 分类无法解析的问题。
  8. 书源整体审计（`bookSource_cleaned_202612271322.json`，537 条）：首页探测 479 条可访问、29 条网络超时、19 条 403 反爬、8 条 404（多为 API 根路径）、1 条 500、1 条非 http 地址；手机端「解析成功但无分类 / 加载失败」主因为上述 6 个 JS 探索脚本语法、4 个 CryptoJS jsLib、旧 JSON5 控制字符与缺失引号，另有 2 个书源的 `jsLib` 自身存在 `let` 与参数重名（书旗小说（知秋）、长佩文学）属源数据问题，403 站点需登录或换源。
- **关键文件**：
  - `App/RootTabView.swift`、`App/Features/Explore/ExploreView.swift`、`App/Features/Media/MediaCenterViews.swift`
  - `Sources/LegadoCore/Media/CacheActivityCenter.swift`（新建）、`VideoCacheStore.swift`、`GalleryCacheService.swift`
  - `App/Features/Media/CacheStatusOverlay.swift`（新建）、`App/Features/Modules/ModuleViews.swift`、`ModuleCoordinator.swift`
  - `Sources/LegadoCore/Book/AudioBookModels.swift`、`App/Features/Reader/ReaderAudioView.swift`、`ReaderVideoView.swift`、`App/Features/Settings/LibraryTransferViews.swift`、`App/LegadoApp.swift`
  - `Sources/LegadoCore/RuleEngine/RhinoScriptCompatibility.swift`（新建）、`EmbeddedCryptoJS.swift`（新建）、`JavaScriptRuleEvaluator.swift`、`Sources/LegadoCore/Explore/BookExploreService.swift`
  - `Tests/LegadoCoreTests/MediaLibraryTests.swift`、`JavaScriptRuleEvaluatorTests.swift`、`BookExploreServiceTests.swift`、`Legado.xcodeproj/project.pbxproj`
- **验证**：`scripts/check_embedded_js.py` 13 段内嵌 JS 通过；`scripts/tests` 8 项单测通过；改动及新增文件无尾随空格、`git diff --check` 通过；原型算法对 537 条书源全量脚本验证：仅 6 个脚本发生改动且均由语法错误变为 Node 可解析，其余脚本保持原样；`Legado.xcodeproj/project.pbxproj` 已登记新增的 `RhinoScriptCompatibility.swift`、`EmbeddedCryptoJS.swift` 及前序 `CacheActivityCenter.swift`、`CacheStatusOverlay.swift`；本机为 Windows 无 Xcode，新增 Swift 单测与功能需以 GitHub Actions `Build IPA` 与实机验证为准。
- **构建记录**：提交 `2a23902`，GitHub Actions `Build IPA` [run #29](https://github.com/cbb0924/test/actions/runs/52758857012) 结论 `success`；产物 `artifacts/legado-unsigned.ipa`（SHA256 `704cfd5262367fc461f459eb621fcd68edd3e7cfdbfe80cec74c5ec9b8f7d4c0`）。

## 2026-12-30（歌单返回修复 + AES-128 加密 HLS 缓存 + 文件夹置顶与滑动删除动画 + 滚动条去白杠 + 全局侧边栏）

- **类型**：修复 / 功能 / 体验优化
- **改动摘要**：
  1. 音乐歌单返回：`MediaCollectionHomeView` 支持 `showsCloseButton`，`MediaMusicView` 作为 `fullScreenCover` 根页面时左上角显示「关闭」按钮（调用 `dismiss()`），解决进入「我的歌单」后无返回键、左右滑无效无法退出的问题；从整书离线页面推入时仍使用系统返回。
  2. 加密 HLS 缓存：`VideoCacheStore.downloadHLS` 支持 `#EXT-X-KEY:METHOD=AES-128`：解析 `URI` 与 `IV`（缺省按 `#EXT-X-MEDIA-SEQUENCE` 推导序列号 IV），带请求头下载密钥（兼容 16 字节原始密钥、十六进制与 Base64 文本），用 CommonCrypto AES-128-CBC（PKCS7，失败回退无填充）解密分片后以明文写入并重写清单（移除密钥行）；`#EXT-X-MAP` 分片解密失败时保留原始内容兼容未加密初始化分片；SAMPLE-AES / FairPlay 等 DRM 仍明确提示不支持；新增 `VideoCacheError.decryptionFailed` 并调整 `encryptedPlaylist` 文案。
  3. 文件夹（歌单 / 播放单 / 图库）置顶与删除体验：`MediaCollectionHomeView` 左滑操作补齐「置顶 / 取消置顶、重命名、删除」，并新增长按菜单（`contextMenu`）提供同样操作；删除按钮去掉 `role: .destructive` 改为红色非破坏样式并禁用全滑删除，避免弹确认框时行瞬间消失再闪回；确认删除与取消都带弹簧动画，并用行标识刷新让已滑开的行平滑收回；文件夹详情页条目的左滑「移除」同样改为非破坏按钮并补取消/确认动画。
  4. 自绘滚动条：移除 `DraggableScrollBarOverlay` 滑块上叠加的两个白色小竖条，仅保留胶囊底与描边。
  5. 侧边栏全局化：`AppSidebarHost` 改由独立浮层窗口 `SidebarOverlayWindow` 承载（`SidebarOverlayInstaller` / `SidebarOverlayInstallerView`，挂在 `RootTabView` 背景），`AppSidebarEnvironment` 在 `LegadoApp.init` 中共享应用级模型；`SidebarHitRegions` 仅让把手和展开面板接收触摸、其余位置 `hitTest` 穿透，使侧边栏在阅读正文、音乐播放、视频播放等全屏模态页面也能显示；展开面板改为顶部模块名与关闭按钮固定、中间内容（实时状态 / 当前模块 / 媒体快捷控制）可滚动、底部「返回 / 设置 / 收起」固定，新增 `SidebarNavigationBack.goBack()` 实现返回上一级（优先回退最上层页面内导航栈，否则关闭最上层模态页），「收起」改为强调色填充 + 主色文字，不再使用灰色文字；同步更新 `SidebarSettingsView` 说明文案。
- **涉及文件**：`Sources/LegadoCore/Media/VideoCacheStore.swift`、`App/Features/Media/MediaCenterViews.swift`、`App/Compatibility.swift`、`App/Features/Modules/ModuleViews.swift`、`App/Features/Settings/OtherSettingsView.swift`、`App/LegadoApp.swift`、`App/RootTabView.swift`。
- **验证**：`scripts/tests` 8 项单测通过；`scripts/check_embedded_js.py` 13 段内嵌 JS 通过；改动文件无尾随空格、`git diff --check` 通过；加密 HLS 与侧边栏浮层行为需以 GitHub Actions `Build IPA` 与实机验证为准。
- **构建记录**：提交 `f1f2e52`，GitHub Actions `Build IPA` [run #28](https://github.com/cbb0924/test/actions/runs/52749605168) 结论 `success`；产物 `artifacts/legado-unsigned.ipa`（SHA256 `46929143803b221718edbb182481d5160fcf6207c3a92bd625c39933e99812da`）。

## 2026-12-30（整书离线统一媒体缓存 + 音乐歌单 / 视频播放单 / 图库文件夹 + 视频与图片缓存 + 发现页下拉刷新修复 + 目录自绘滚动条）

- **类型**：功能 / 修复 / 体验优化
- **改动摘要**：
  1. 阅读模块「整书离线」页面（书架右上角 → 整书离线）改造为统一媒体缓存中心：除文字书与漫画的整书离线任务外，新增「音乐缓存（`AudioTrackCache`）」「视频缓存（`VideoCacheStore`）」「图片缓存 · 图库文件夹（`MediaLibraryStore`）」三个分区；顶部按「全部 / 文字 / 漫画 / 音乐 / 视频 / 图片」分段筛选，每行加类型小标签（`MediaTypeTag`：文字、漫画、音乐、视频、图片）；每条记录都支持导出（`MediaExportResultView` 可分享或存储到文件）、移除，视频缓存还支持直接点开全屏播放。
  2. 新增媒体库存储 `MediaLibraryStore`（`Sources/LegadoCore/Media/MediaLibrary.swift`）：按音乐歌单、视频播放单、图片图库三种类型维护自定义文件夹与条目，支持新建 / 重命名 / 删除文件夹（删除后自动补回默认文件夹）、文件夹与条目置顶、文件夹与条目上下移动、条目跨文件夹移动、从本机导入音频 / 视频 / 图片文件、从相册导入图片、缓存图片书到图库；数据持久化在 `Application Support/Legado/MediaLibrary/library.json`。
  3. 音乐歌单：新增 `MediaQueuePlayer`（`MediaQueuePlayerModel` / `MediaQueuePlayerView`），在音乐播放页右上角菜单新增「加入歌单」与「我的歌单」入口，可把当前曲目加入已有或新建的歌单文件夹；歌单页按列表顺序跨书、跨本地文件连续播放，支持顺序播放、单曲循环、随机播放、列表循环（默认列表循环，模式记忆到 `UserDefaults.mediaQueuePlayMode`），支持拖动进度、上一首 / 下一首、移除条目，模块切换时通过 `MediaQueuePlaybackCenter.stopAll()` 统一停止。
  4. 视频缓存 + 视频播放单：新增 `VideoCacheStore`（`Sources/LegadoCore/Media/VideoCacheStore.swift`），支持直链视频文件下载与 HLS（主清单选最高码率变体、分片与 `#EXT-X-MAP` 改写为本地相对路径、本地回环 HTTP 服务支持 Range 播放）；视频播放页右上角菜单新增「缓存本集 / 取消缓存 / 删除离线缓存 / 加入视频播放单」，顶栏显示「已缓存 / 缓存 N%」标签；已缓存的视频再次打开时优先从本地副本播放；视频播放单里的条目点击后直接全屏进入播放（`MediaVideoPlayerScreen`，兼容本地文件、已缓存视频与在线书源）。
  5. 图片缓存 + 图库：新增 `GalleryCacheService`（`Sources/LegadoCore/Media/GalleryCacheService.swift`），可把整本图片书 / 漫画的章节图片按书自动建同名图库文件夹逐张落盘并显示进度；图库文件夹支持从相册多选导入、导入图片文件、缓存图片书、查看单张图片（`MediaImageViewerScreen`）与导出（单张导出，文件夹整体打 ZIP 导出）。
  6. 修复发现页书源列表下拉刷新卡在加载中、需返回重进才显示的问题：`ExploreSourceViewModel.reload()` 改为独立新建 Task 执行且不再继承调用方取消（仅取消旧的 reload 任务），并通过序号判断丢弃过期结果；`ExploreView` 的 `.idle` 状态补充 `.task { await model.load() }` 自动重试。
  7. 书籍详情页移除自绘滚动条，恢复系统滚动指示条；阅读页目录（`ReaderTableOfContents`）、书籍详情页目录列表（`BookDetailChapterList`）与 EPUB 目录（`EPUBReaderView.tocSheet`）改用 `ScrollView + LazyVStack` 并接入自绘可拖动滚动条（`.readingScrollBarResolver` / `.readingDraggableScrollBar`）。
  8. 模块切换清理：`ReaderModuleLifecycle.deactivate()` 增加停止歌单播放器与视频本地回环服务。
- **关键文件**：
  - `Sources/LegadoCore/Media/MediaLibrary.swift`（新建：文件夹 / 条目模型、持久化、导入、归档导出）
  - `Sources/LegadoCore/Media/VideoCacheStore.swift`（新建：视频直链与 HLS 缓存、本地回环播放服务、导出）
  - `Sources/LegadoCore/Media/GalleryCacheService.swift`（新建：图片书批量缓存到图库）
  - `Sources/LegadoCore/Book/AudioBookModels.swift`（`AudioCacheEntry` 索引、`entries()` / `exportURL(for:)` / `remove(entryID:)`）
  - `App/Features/Media/MediaCenterViews.swift`（新建：类型标签、导出页、加入歌单面板、媒体解析器、歌单 / 播放单 / 图库首页与文件夹详情、图片查看、视频播放页）
  - `App/Features/Media/MediaQueuePlayer.swift`（新建：音乐歌单播放模型与播放页）
  - `App/Features/Settings/LibraryTransferViews.swift`（`OfflineBooksView` 统一缓存中心）
  - `App/Features/Reader/ReaderAudioView.swift`、`ReaderVideoView.swift`、`ReaderSupport.swift`、`EPUBReaderView.swift`
  - `App/Features/Explore/ExploreSourceViewModel.swift`、`ExploreView.swift`、`App/Features/Books/BookDetailView.swift`
  - `App/Features/Modules/ModuleCoordinator.swift`、`Package.swift`、`Legado.xcodeproj/project.pbxproj`
  - `Tests/LegadoCoreTests/MediaLibraryTests.swift`（新建）、`Tests/LegadoAppModelsTests/ExploreRegressionTests.swift`
  - `.workbuddy/CHANGELOG.md`
- **验证**：`scripts/check_embedded_js.py` 13 段内嵌 JS 通过；`scripts/tests` 8 项单测通过；改动与新增 Swift 文件无尾随空格、`git diff --check` 通过；`project.pbxproj` 新增文件引用 / 构建文件 / `Sources` 编译阶段登记与引用次数已核对；本机为 Windows 无 Xcode，功能与新增单测需以 GitHub Actions `Build IPA` 与实机验证为准。
- **构建记录**：功能提交 `591e13b`（run #26 因 macOS runner 排队超时被取消后重跑，暴露 `AudioBookModels.remove(forKey:)` 条件绑定非可选值编译错误）+ 编译修复 `205669d`（顺带消除 `MediaLibraryStore.loadIfNeeded` 未使用 `try?` 结果警告），GitHub Actions `Build IPA` [run #27](https://github.com/cbb0924/test/actions/runs/52742145661) 结论 `success`；产物 `artifacts/legado-unsigned.ipa`（SHA256 `742ca780fac3ee6f62338a393c0314102a743241fbb1594e82c6afd78851dc3f`）。

- **类型**：修复 / 功能
- **改动摘要**：
  1. 修复音乐书源解析失败：Hi歌曲音乐网播放页已改为 `const encodedUrl = "..."`（Base64 中含转义斜杠 `\/`），而书源旧规则只匹配 `let code`，不匹配时返回播放页地址，内置兜底正则也被转义斜杠截断，最终把 HTML 页面交给 AVPlayer 导致「操作已停止」/无法播放。
  2. 扩展 `AudioBookSourceResolver.extractEmbeddedAudioURL`：兼容 `encodedUrl / code / audioUrl / playUrl / musicUrl` 变量及对象字段，按 JS 字符串规则还原 `\/`、`\uXXXX`、`\xXX` 等转义后解码 Base64；遍历全部候选而不是只取第一个，避免先匹配到分享链接等非音频变量后放弃。
  3. `ReaderViewModel.loadAudioChapter` 识别旧内容缓存中仍保存章节页地址的情况（排除 `.mp3/.m4a` 等直链扩展名），自动强制刷新一次，修复升级后旧缓存仍把播放页 URL 当音频的问题。
  4. 音乐播放页新增缓存功能（`AudioTrackCache`，保存在 `Application Support/Legado/AudioCache`，按书名与章节地址隔离）：底部快捷栏新增「缓存 / 缓存 xx% / 已缓存 / 缓存失败」按钮，下载时显示进度并可轻点取消，已缓存后轻点可确认删除；缓存包含多段音频流，校验 HTTP 内容不是 HTML/JSON 且写入临时目录成功后再原子替换。
  5. 已缓存章节再次打开时直接使用本地文件播放，断网或音源临时失效也能播放；手动「刷新本章」时重新走书源，书源失败时仍回退本地缓存；「清空本章缓存」会同时清理解析缓存与音频缓存；切换章节、停止播放或切换模块时取消未完成的缓存任务并清理临时文件；本地导入音乐不显示缓存按钮。
- **关键文件**：
  - `Sources/LegadoCore/Book/AudioBookModels.swift`（Base64 兜底提取、JS 字符串反转义、`AudioTrackCache`）
  - `App/Features/Reader/ReaderViewModel.swift`（旧播放页地址缓存自动刷新）
  - `App/Features/Reader/ReaderAudioView.swift`（播放页缓存状态、快捷按钮、确认框与离线回退）
  - `Tests/LegadoCoreTests/AudioBookTests.swift`（转义 Base64 提取、书源规则回退与缓存读写测试）
  - `.workbuddy/CHANGELOG.md`
- **验证**：`scripts/check_embedded_js.py` 13 段内嵌 JS 通过；`scripts/tests` 8 项单测通过；改动文件无尾随空格、`git diff --check` 通过；已用线上 `higequ.com` 播放页 HTML 验证新正则能解码出可访问的 kuwo CDN 音频直链（HTTP 206，`audio/mpeg`）；本机为 Windows 无 Xcode，音频缓存实际下载 / 离线播放与旧缓存刷新需在 IPA 构建安装后验证。
- **构建记录**：提交 `fb62e2e`，GitHub Actions `Build IPA` [run #25](https://github.com/cbb0924/test/actions/runs/52718239495) 结论 `success`；产物 `artifacts/legado-unsigned.ipa`（SHA256 `d8d1ef0563f2717aa92e84e9c113260dddd18b27ac53fb6593998c33cc0aba0c`）。

## 2026-12-30（我的设置搜索 + 侧边功能栏 + 阅读悬浮栏优化 + 自绘可拖动滚动条 + 音乐列表循环默认）

- **类型**：功能 / 体验优化 / 性能与耗电优化
- **改动摘要**：
  1. 「我的」页签新增设置搜索框（`profile.searchField`）：支持按标题、分类与关键词搜索设置项，覆盖阅读设置、外观、在线朗读、书签、阅读记录、侧边功能栏、书源管理、规则订阅、替换净化、AI 净化、MCP 与局域网服务、TXT 目录规则、文件管理、备份、整书离线、媒体同时播放、其他设置、关于与切换模块等，点击结果直接进入对应设置页；新增独立「外观」设置页与「界面与工具 → 侧边功能栏」入口。
  2. 移除底部常驻音乐悬浮栏，避免遮挡页面内容；阅读正文（`ReaderVisibilityState`）时隐藏朗读悬浮栏与侧边栏把手，退出阅读后恢复；侧边栏把手在音乐 / 朗读播放时显示对应小图标作为播放指示。
  3. 新增 App 级侧边功能栏 `AppSidebarHost`：左右边缘小把手可上下拖动、自由换边并自动吸附最近一侧，向内滑动或轻点展开面板；面板宽度适中，不设置全屏手势，不拦截页面左右滑动与返回操作；不同模块显示不同信息（阅读模块显示书架 / 书源 / 替换规则统计与音乐、朗读快捷控制；网络与拓展模块显示已配置站点；红果模块显示模块信息），阅读模块可直接打开音乐播放页、切换播放模式、暂停 / 停止或打开朗读；面板底部可进入「侧边功能栏」设置页。
  4. 侧边栏性能采样低频且按需：仅在面板展开时通过 `.task` 运行，面板关闭立即停止；固定 3 秒采样一次，并只对已开启的网速 / CPU / 内存项目采样；基础开关在「我的 → 其他设置 → 媒体与界面 → 侧边功能栏」及独立设置页中配置（启用、显示网速、资源占比、内存消耗、媒体快捷控制、恢复默认位置）。
  5. 音乐播放页进度条改为自绘 `AudioSeekBar`：加粗轨道与更大的可拖动圆点，使用高优先级横向拖动手势，拖动实时预览时间、松手跳转，解决原生 Slider 在滚动容器中拖动无反应的问题。
  6. 封装自绘可拖动滚动条 `DraggableScrollBarModel` / `DraggableScrollBarOverlay`：通过 KVO 跟踪 SwiftUI ScrollView 底层 `UIScrollView`，加粗滑块（宽 10 / 拖动 13，最小高度 48）并支持按住拖动定位；已应用于发现页书源列表、发现书源内容页、发现书源搜索页、书籍详情页与搜索结果页，同时隐藏原生细滚动条。
  7. 音乐默认播放模式改为列表循环（列表播完自动回到第一首），并对旧版本默认的顺序播放做每本书一次性迁移，用户仍可手动切回顺序播放。
- **关键文件**：
  - `App/Features/Modules/ModuleViews.swift`（侧边功能栏、低频指标采样、媒体快捷控制）
  - `App/Features/Settings/OtherSettingsView.swift`（`SidebarSettingsView`）
  - `App/RootTabView.swift`（设置搜索、滚动条接入、移除底部音乐悬浮栏）
  - `App/Compatibility.swift`（自绘可拖动滚动条组件）
  - `App/Features/Reader/ListeningSessionManager.swift`、`ReaderView.swift`、`ReaderAudioView.swift`
  - `App/Features/Explore/ExploreView.swift`、`App/Features/Books/BookDetailView.swift`
  - `Sources/LegadoCore/Domain/LibraryModels.swift`、`Sources/LegadoCore/Book/AudioBookModels.swift`
  - `.workbuddy/CHANGELOG.md`
- **验证**：`scripts/check_embedded_js.py` 13 段内嵌 JS 通过；`scripts/tests` 8 项单测通过；`App/Resources` 与 `docs/altstore.json` JSON 校验通过；改动 Swift 文件无尾随空格、括号 / 花括号静态平衡检查通过（`RootTabView` 历史正则字符串除外）、`git diff --check` 通过；本机为 Windows 无 Xcode，实际 UI 拖动、滚动条、侧边栏吸附与低频采样耗电需在 IPA 构建安装后验证。
- **构建记录**：功能提交 `4965de3` + 编译修复 `c60a3ef`（修复侧边栏收起按钮 frame 参数组合；run #23 因 macOS runner 排队超时被取消后重新触发），GitHub Actions `Build IPA` [run #24](https://github.com/cbb0924/test/actions/runs/52712970315) 结论 `success`；产物 `artifacts/legado-unsigned.ipa`（38 MB，SHA256 `5af5b6574c83cc26666cb6e612ced14cd9aa8d8149d91b69860aa88c9186a98c`）。

## 2026-12-30（阅读模块：音乐后台播放悬浮栏 + 锁屏/灵动岛媒体信息 + 视频小窗 + 媒体同时播放开关 + 本地音视频导入）

- **类型**：功能 / 体验优化 / 媒体播放
- **改动摘要**：
  1. 音乐退出播放页后不再中断：新增阅读模块全局媒体宿主 `BackgroundMediaHub`，页面消失时保留 `ReaderAudioSession` 与 `ReaderAudioController` 继续播放并写入进度；底部悬浮音乐栏（`FloatingAudioDockView`，标识 `media.floatingAudioDock`）显示封面、书名、播放状态，支持暂停 / 继续、点击返回播放页与停止；重新打开同一本书的音频页时复用现有会话。
  2. 通知栏 / 控制中心 / 锁屏 / 灵动岛媒体信息：音乐播放时更新 `MPNowPlayingInfoCenter` 元数据与 `playbackState`（播放 / 暂停 / 停止），本地音乐作者回退为「本地音乐」；朗读与音乐同时播放时由正在播放的音乐独占系统媒体信息，音乐停止后恢复朗读信息。
  3. 视频小窗播放：`ReaderVideoSession` 接入 `AVPictureInPictureController`，视频顶栏新增小窗按钮，返回按钮自动尝试切入系统画中画；App 退到后台时优先尝试小窗，失败再暂停；小窗恢复时通过 `BackgroundMediaHub` 重新打开视频播放页，关闭小窗则停止会话；切换模块时统一停止视频与小窗。
  4. 音乐、朗读与视频同时播放：新增设置项 `settings.concurrentMediaPlayback`（`allowConcurrentMediaPlayback`，位于「我的 → 其他设置 → 媒体播放」）。开启后音频会话使用 `mixWithOthers`，音乐 / 朗读 / 视频互不打断；关闭时开始一种播放会暂停其他媒体（包括视频加载完成后不再自动抢占播放），朗读开始或恢复时也会暂停视频。
  5. 本地导入支持音乐与视频：`LocalBookService` 新增 `audioExtensions`（mp3 / m4a / aac / wav / flac / aiff / aif）与 `videoExtensions`（mp4 / mov / m4v / 3gp），导入后按 `Book.type` 1（音乐）/ 4（视频）生成单章节本地书；本地文件选择器开放音频与视频类型，导入确认页显示「音乐 / 视频」标签，本地详情页显示「本地音乐 / 本地视频」，阅读模块直接以文件 URL 播放本地音视频并支持后台音乐播放与小窗视频。
  6. 模块切换清理逻辑保持不变：`ReaderModuleLifecycle.deactivate()` 在停止朗读后调用 `BackgroundMediaHub.shared.stopAll()`，清空音乐会话、视频会话、小窗与待恢复目标。
- **关键文件**：
  - `App/Features/Reader/ListeningSessionManager.swift`（`MediaPlaybackPolicy`、`MediaReopenTarget`、`BackgroundMediaHub`、`FloatingAudioDockView`）
  - `App/Features/Reader/ReaderAudioView.swift`、`ReaderAudioController.swift`、`ReaderSpeechController.swift`
  - `App/Features/Reader/ReaderVideoView.swift`、`ReaderViewModel.swift`
  - `App/Features/Settings/OtherSettingsView.swift`、`App/Features/Modules/ModuleCoordinator.swift`
  - `App/RootTabView.swift`、`App/Features/Books/LocalBookDetailView.swift`、`App/Compatibility.swift`
  - `Sources/LegadoCore/LocalBook/LocalBookService.swift`
  - `.workbuddy/CHANGELOG.md`
- **验证**：`scripts/check_embedded_js.py` 13 段内嵌 JS 通过；`scripts/tests` 8 项单测通过；`App/Resources` 与 `docs/altstore.json` JSON 校验通过；改动 Swift 文件无尾随空格、括号 / 花括号静态平衡检查通过、`git diff --check` 通过；本机为 Windows 无 Xcode，Swift 实际编译与真机播放 / 画中画 / 灵动岛交互需在 IPA 构建安装后验证。
- **构建记录**：功能提交 `fd8ccca`（其后 `48ed450` 补充 `AVFoundation` 导入、`194fe7a` 修复 `LocalBookService` 扩展名集合类型推断，流水线中途失败日志已修复重跑），GitHub Actions `Build IPA` [run #21](https://github.com/cbb0924/test/actions/runs/52699542130) 结论 `success`；产物 `artifacts/legado-unsigned.ipa`（38 MB，SHA256 `b0592b8d0208fdb166dbe277659bd5770cf37d0676b4dc57878f0d62b5ea5e7d`）。

## 2026-12-30（红果去更新与默认页签 + 视频/音乐书源修复 + 发现页与网络浏览器优化）

- **类型**：功能 / 体验优化 / 书源兼容 / 缺陷修复
- **改动摘要**：
  1. 红果模块彻底移除在线更新相关逻辑：删除 `Updates/UpdateRules.swift`、`UpdateService.swift`、`UpdateTransfer.swift`、`UpdateView.swift`；同步清理 `HongguoModuleRuntime` 更新取消、缓存统计中的「安装包」分类、存储设置清理项、「我的」页检查更新入口与「关于软件」版本更新区；新增「进入红果时默认页签」设置（首页 / 发现 / 片单 / 我的），通过 `UserDefaults` 键 `hongguo.defaultTab` 持久化，进入模块创建 `AppModel` 时自动切换到所选页签。
  2. 茶杯狐狸等只调用 `startBrowserAwait` 的旧式视频书源修复：`VideoSourceResolver` 新增 `extractEmbeddedPlaybackURL(fromHTML:)` / `looksLikePlayableContent(_:)`，从播放页 `player_aaaa` 配置优先提取当前集直链（`url`，兼容转义/JSON 字段）；`NetworkBookService` 在正文规则返回「请刷新查看内容」等占位文案时自动替换为页面内嵌媒体直链并标记 `ChapterContentReport.isVideoContent`；`ReaderViewModel` 检测到后自动切换原生视频播放模式，并对旧缓存中的占位文案强制重新解析直链。
  3. 阅读模块发现书源分类页排版优化：`ExploreSourceView` 分类切换改为等高胶囊标签；菜单分组改为卡片容器，标题加色条，控件改为自适应等高网格（`.url` / `.button` / `.toggle` / `.select` 统一圆角、边框、最小高度与文字缩放，避免错位）；右上角刷新按钮改为圆形浅底图标按钮，加载时保持 40×40 占位。
  4. 音乐 / 听书书源播放修复：`AudioBookSourceResolver` 新增 `extractEmbeddedAudioURL(fromHTML:)`，支持 Base64（含 URL-safe 与补位）或 `<audio>`/`<source>` 直链兜底；`NetworkBookService` 在音乐书源正文结果只是页面 URL 或空内容时改用页面内嵌音频直链。实测 `音乐和听书书源.json`：Hi歌曲 Base64 解码直链带书源请求头返回 `206 audio/mpeg`（ID3 头）；哔哩哔哩听书 jsLib 在 Node 模拟桥接环境完成 WBI 搜索、分 P 列表与 `biliAudioUrl` 取流，音频流返回 `206`（ISO Media），纯 JS MD5 / WBI 签名通过。
  5. 网络模块内置浏览器优化：`WebModuleBrowserView` 隐藏页面顶部导航栏与名称、隐藏系统底部标签栏（依赖 `ReaderInteractivePopEnabler` 保留右滑退出网页），底部改为单个胶囊浏览器栏集成后退 / 前进 / 刷新或停止 / 返回模块首页 / Safari 打开；关闭 `WKWebView` 自身横滑手势避免抢占右滑退出；新增 `WKDownloadDelegate` 下载处理：识别 `Content-Disposition: attachment`、不可直接展示 MIME 与常见压缩包/文档/安装包扩展名，下载到临时目录并在完成后弹出系统文件导出面板，顶部显示下载状态，退出页面停止加载并清理状态。
- **关键文件**：
  - `Modules/Hongguo/Sources/HongguoModule/Updates/*`（删除全部 4 个文件）
  - `Modules/Hongguo/Sources/HongguoModule/HongguoModuleBridge.swift`、`Core/CacheStorage.swift`、`UI/AppModel.swift`、`UI/MyView.swift`、`UI/SettingsView.swift`
  - `Sources/LegadoCore/Book/VideoSourceResolver.swift`、`AudioBookModels.swift`、`NetworkBookService.swift`
  - `App/Features/Reader/ReaderViewModel.swift`、`App/Features/Explore/ExploreView.swift`、`App/Features/Modules/WebModuleViews.swift`
  - `.workbuddy/CHANGELOG.md`
- **验证**：`scripts/check_embedded_js.py` 13 段内嵌 JS 通过；`scripts/tests` 8 项单测通过；`App/Resources` 与 `docs/altstore.json` JSON 校验通过；改动 Swift 文件无尾随空格、`git diff --check` 通过；茶杯狐狸真实播放页提取 m3u8 后 curl 返回 `206` 且 `Content-Type: application/vnd.apple.mpegurl`；Hi歌曲真实播放页解码 mp3 后 curl 返回 `206 audio/mpeg`；Bilibili 听书 jsLib `node --check` 通过并在模拟桥接下成功取到 m4s 音频地址且 curl 返回 `206`；本机为 Windows 无 Xcode，App 内实际点击交互需在 IPA 安装后确认。
- **构建记录**：代码提交 `28715d3` + WebKit 代理回调签名修正 `f5d3aae`，GitHub Actions `Build IPA` [run #18](https://github.com/cbb0924/test/actions/runs/52689229781) 结论 `success`；产物 `artifacts/legado-unsigned.ipa`（37 MB，SHA256 `fc596534fc3e182b8a9b7eba9f7d8d307a24859570724a5bee38e9cb1b287060`）。

## 2026-12-30（规则：后续功能开发注释统一使用中文）

- **类型**：规则
- **改动摘要**：
  1. 在 `.workbuddy/RULES.md` 代码规范中新增注释要求：后续功能开发新增或修改的注释统一使用中文，仅保留复杂规则、平台兼容与非显然取舍处的简洁中文说明。
  2. 同步更新项目规则记忆。
- **关键文件**：
  - `.workbuddy/RULES.md`
  - `.workbuddy/CHANGELOG.md`
- **验证**：仅规则与文档改动，无代码/资源/脚本变化；`git diff --check` 通过。
- **构建记录**：本次不触发 GitHub Actions（提交信息带 `[skip ci]`）。

## 2026-12-30（新增红果 App 独立模块与多模块切换）

- **类型**：功能 / 架构 / 依赖与样式隔离
- **改动摘要**：
  1. 将 `hongguo-ios-main` 的完整功能接入为独立模块目录 `Modules/Hongguo`（本地 Swift Package 产品 `HongguoModule`），红果源码、JS 协议资源、品牌资源与许可证均收拢在模块内；通过 `HongguoModuleRootView` / `HongguoModuleBridge` 暴露给阅读 App，避免与阅读 App 的 `RootView`、`AppModel`、`SettingsView`、`PlayerView` 等类型重名冲突。
  2. 「我的 → 切换模块」新增「红果 App」卡片；切换后整页进入红果独立根视图（首页 / 发现 / 片单 / 我的），红果「我的」页也新增「切换模块」入口可返回阅读 App 或其他模块。模块切换协议补充 `HongguoModuleLifecycle`，停用旧模块时回收播放器、推荐预加载、账号请求与网络监听、更新任务、本地预约弹层、音频会话、屏幕方向锁、通知代理、`URLCache` 以及窗口深浅色覆盖。
  3. 样式隔离：移除阅读 App 根节点对外的全局 `.tint` / `toggleStyle` 覆盖，改由阅读、网络、拓展模块各自设置；红果模块使用自己的主题、背景、TabBar 与窗口外观覆盖，退出模块时把窗口 `overrideUserInterfaceStyle` 还原为跟随系统，避免主题串色。`LegadoAppDelegate` 在红果模块激活时返回红果的屏幕方向锁，其他模块继续使用阅读 App 的方向策略。
  4. 数据隔离：红果全部 `UserDefaults` 键统一加 `hongguo.` 前缀；本地预约通知标识改为 `hongguo.reservation.`；播放缓存、渐进缓存、离线下载、首页回看帧目录统一改为 `Hongguo...` 前缀；Keychain service 继续使用红果独立 `com.ooiua.hongguo.ios.*` 命名空间。
  5. 依赖与编译冲突处理：红果使用 `NavigationStack` 等 iOS 16 API，App 与测试 target 及根 `Package.swift` 最低版本由 iOS 15 提升至 iOS 16；红果模块使用 Swift tools 5.9 / Swift 5 语言模式并链接 zlib，JS 与 BrandLogo 资源通过 SwiftPM 资源包和 `Bundle.module` 读取；移除仅在 iOS 27 SDK 可用的 `pixelBufferAndDisplayTime` 分支以兼容当前 Xcode 26.6 构建机；关闭红果独立 App 入口及启动自动检查红果新版本弹窗，避免宿主 App 版本号与红果清单冲突；`Info.plist` 已具备红果所需的本地网络、相册写入、后台音频与 ATS 权限。
  6. 更新 `ModuleSwitchTests` 覆盖红果模块标题与页签；同步更新项目规则与开发文档中的最低 iOS 版本说明。
- **关键文件**：
  - `Modules/Hongguo/Package.swift`、`Modules/Hongguo/Sources/HongguoModule/HongguoModuleBridge.swift`
  - `Modules/Hongguo/Sources/HongguoModule/**`（红果独立模块源码、`Resources/*.js`、`Assets.xcassets`）
  - `App/Features/Modules/AppModule.swift`、`App/Features/Modules/ModuleCoordinator.swift`
  - `App/RootTabView.swift`、`App/LegadoApp.swift`、`Legado.xcodeproj/project.pbxproj`、`Package.swift`
  - `Tests/LegadoAppModelsTests/ModuleSwitchTests.swift`
  - `.workbuddy/RULES.md`、`.workbuddy/CHANGELOG.md`、`docs/DEVELOPMENT.md`
- **验证**：红果 4 个 JS 资源 `node --check` 通过；`scripts/check_embedded_js.py` 13 段内嵌 JS 通过；`scripts/tests` 8 项单测通过；红果资源目录 JSON 校验通过；Swift 改动文件括号/花括号静态平衡检查通过；`git diff --check` 与尾随空格检查干净。
- **构建记录**：commit `cb43612`（其后仅 `8cec8f7` 规则文档提交带 `[skip ci]`），GitHub Actions `Build IPA` [run #16](https://github.com/cbb0924/test/actions/runs/52669000753) 结论 `success`（前两次排队 15 分钟未分配到 macOS runner 被系统取消，第 3 次重跑成功）；产物 `artifacts/legado-unsigned.ipa`（SHA256 `67b0d110b306b0eb3dd5d8ecb036126ca18f2f4d0e89550fa019694cb34f2004`）。

## 2026-12-30（视频返回闪黑修复 + 直播书源原生播放 + 双电脑路径规则）

- **类型**：体验修复 / 功能补全 / 规则
- **改动摘要**：
  1. 修复播放视频后 App 样式变黑、返回时闪黑 1–2 秒：移除 `ReaderVideoView` 的 `.preferredColorScheme(.dark)`，视频页不再通过 SwiftUI 外观偏好覆盖整个窗口/导航栈，只保留视频区域自身黑色背景；返回阅读/书架立即使用 App 配置外观。
  2. 对齐安卓 `ReadRss` / `VideoPlay` / `RssSource.type == 2` 的直播与视频订阅源逻辑：
     - `VideoSourceResolver` 新增 `resolveRSS`，支持 `ruleContent` 为空时直接播放文章链接、正文规则解析地址、相对地址补全、`url🧧{headers}` 与 JSON 地址/请求头、书源自定义 `header` 与 Cookie；对 RTMP/RTSP 与 DASH（mpd）给出明确不支持提示。
     - `RSSLibraryModel` 新增 `resolveVideoStream` 与 `updatePlaybackPosition`，直播/视频文章的播放进度按毫秒写入 RSS 阅读记录与收藏。
     - 新增 `RSSVideoPlayerView`：使用原生 `AVPlayer` 播放 HLS（m3u8）直播与点播流，注入请求头；提供直播标识、无进度条/禁止拖动/不保存直播进度、后台暂停与直播回前台续播、失败重试、横竖屏全屏与锁屏控制区；支持从历史 `durPos` 续播点播视频。
     - RSS 文章详情在 `article.type == 2` 或 `source.type == 2` 时直接进入原生播放器；RSS 源编辑器的类型文案改为「视频 / 直播」并补充配置说明。
  3. 普通视频/直播书源（`bookSourceType == 4`）补充直播处理：直播流跳过续播定位与进度持久化，播放器就绪即起播，后台暂停后回到前台自动续播；等待就绪超时提升到 15 秒。
  4. 项目规则补充两台电脑的路径对照：电脑 A 为 `D:\workbudySpace\IPhoneApp\legado-ios-main` / `D:\workbudySpace\IPhoneApp\read---backup-develop`，电脑 B 为 `F:\workbudySpace\iphone\test` / `F:\workbudySpace\iphone\read---backup-develop`；并同步更新项目规则记忆。
- **关键文件**：
  - `App/Features/Reader/ReaderVideoView.swift`
  - `App/Features/RSS/RSSVideoPlayerView.swift`（新增，已加入 Xcode 工程并排除出 SPM 页面模型 target）
  - `App/Features/RSS/RSSLibraryModel.swift`、`App/Features/RSS/RSSViews.swift`、`App/Features/RSS/RSSSourceEditorView.swift`
  - `Sources/LegadoCore/Book/VideoSourceResolver.swift`
  - `Tests/LegadoCoreTests/RSSRegressionTests.swift`、`Tests/LegadoAppModelsTests/RSSLibraryRegressionTests.swift`
  - `.workbuddy/RULES.md`、`.workbuddy/CHANGELOG.md`、`Legado.xcodeproj/project.pbxproj`、`Package.swift`
- **验证**：`scripts/check_embedded_js.py` 13 段内嵌 JS 通过；`App/Resources` JSON 校验通过；`scripts/tests` 8 项单测通过；`git diff --check` 与尾随空格检查干净；新增 RSS 直播解析与播放进度测试随 CI 构建校验。
- **构建记录**：commit `31d496f` 触发的 run #12 经确认取消；本次改动随后随红果模块集成提交 `cb43612` 一并编译，GitHub Actions `Build IPA` [run #16](https://github.com/cbb0924/test/actions/runs/52669000753) 结论 `success`；产物 `artifacts/legado-unsigned.ipa`（SHA256 `67b0d110b306b0eb3dd5d8ecb036126ca18f2f4d0e89550fa019694cb34f2004`）。

## 2026-12-30（项目规则同步与路径更新）

- **类型**：规则 / 文档
- **改动摘要**：
  1. 将项目规则同步合并到当前项目规则，并将仓库与安卓参考项目路径更新为本机实际路径（`D:\workbudySpace\IPhoneApp\legado-ios-main`、`D:\workbudySpace\IPhoneApp\read---backup-develop`）。
  2. 明确 App 显示名称保持「阅读」；多模块入口补充搜索框编码等入口也需按需创建、独立隔离并彻底回收的要求。
  3. 明确后续任何规则新增/修改必须同步更新 `.workbuddy/RULES.md` 与 `.workbuddy/CHANGELOG.md`，并同步到项目规则中。
  4. 明确仅规则/文档变更不涉及代码与资源时，提交信息加 `[skip ci]`，不触发 GitHub Actions 构建。
- **关键文件**：
  - `.workbuddy/RULES.md`
  - `.workbuddy/CHANGELOG.md`
- **验证**：仅规则与文档改动，无代码/资源/脚本变化；`git diff --check` 与尾随空格检查干净。
- **构建记录**：本次不触发 GitHub Actions（提交信息带 `[skip ci]`）。

## 2026-12-30（修复 JS 引导脚本语法错误导致书源大面积报错）

- **类型**：缺陷修复 / 规则引擎 / 构建门禁
- **根因**：`74a278b` 在 `JavaScriptRuleEvaluator` 非原始多行字符串中新增 `return lines.join('\r\n');`，Swift 把 `\r\n` 解析成真实换行写入 JS 单引号字符串，导致 `java` 兼容引导脚本语法错误（`SyntaxError: Unexpected EOF`）。该脚本每次规则求值都会执行，失败后异常残留到 `exceptionMessage`：带 jsLib 的书源报「书源 jsLib 执行失败：SyntaxError: Unexpected EOF」（如 LissAV），其余书源报 JavaScript/类型错误，且 `java.getString`/`java.ajaxAll`/`java.post`/`java.get` 等包装函数全部缺失。
- **改动**：
  1. 修正 XHR `getAllResponseHeaders` 中的换行为 `'\\r\\n'`，引导脚本恢复可解析。
  2. 引导脚本执行后增加异常检查：初始化失败直接报「书源脚本环境初始化失败：…」并清理 `context.exception`，不再把引导错误误报成 jsLib/规则失败；jsLib 执行后同样清理异常状态。
  3. 新增 `scripts/check_embedded_js.py`：按 Swift 字符串转义规则解码 `JavaScriptRuleEvaluator.swift`、`WebKitSourceExecutor.swift` 中的内嵌 JS 字面量并用 `node --check` 校验；接入 `Build IPA` 工作流构建前步骤，防止同类转义错误再次进入构建。
  4. 新增单测 `runtimeBootstrapInitializesJavaHelpersAndXMLHttpRequest`，覆盖引导脚本加载、`java.getString/ajaxAll/connect/post` 与 `XMLHttpRequest.getAllResponseHeaders()`。
- **关键文件**：
  - `Sources/LegadoCore/RuleEngine/JavaScriptRuleEvaluator.swift`
  - `Tests/LegadoCoreTests/JavaScriptRuleEvaluatorTests.swift`
  - `scripts/check_embedded_js.py`、`.github/workflows/build-ipa.yml`
- **验证**：`scripts/check_embedded_js.py` 13 段内嵌 JS 全部通过（含故意还原错误时的回归捕获）；用解码后的真实脚本在 Node 中模拟完整初始化顺序（java 块、cookie、javaImporter 引导、source、infoMap、book、bindJSON）全部加载成功，LissAV 的 jsLib 与 `LS_base()` 返回 `https://lissav.sbs/asian/zh-CN`；`scripts/tests` 8 项单测通过；`git diff --check` 与尾随空格检查干净。
- **构建记录**：commit `2f77332`，GitHub Actions `Build IPA` [run #11](https://github.com/cbb0924/test/actions/runs/52576807970) 结论 `success`；产物 `artifacts/legado-unsigned.ipa`（SHA256 `740b0deb80ee36b414c5d8d0253e0d05e1ca0e63b44174528e5a4052b37096eb`）。

## 2026-12-30（发现页置顶书源标签）

- **类型**：功能 / 书源列表
- **改动摘要**：
  1. 发现页书源列表为置顶的书源增加「置顶」小标签：`ExploreSourceRow` 名称旁显示 `pin.fill` + 「置顶」胶囊（珊瑚色文字/浅底，深浅色模式自适应，`accessibilityLabel("已置顶")`）。
  2. 显式持久化置顶状态：新增 `PinnedSourceStore`（`UserDefaults` key `explore.pinnedSourceIDs`），`SourceLibraryModel.pinToTop` 记录置顶源并让序号恒为 `min(当前最小序号, 0) - 1`（保证置顶项始终排在最前）；删除书源时同步清理；`SourceCatalogIndex.Entry` 新增 `isPinned`，随目录索引重建刷新 UI。
  3. 新增单测 `pinToTopMarksSourcePinnedAndPersistsAcrossLaunches`：置顶后排序与标签状态、重启后保持、删除后清理。
- **关键文件**：
  - `App/Features/Sources/SourceLibraryModel.swift`、`App/Features/Explore/ExploreView.swift`
  - `Tests/LegadoAppModelsTests/SourceCatalogIndexTests.swift`
- **验证**：`git diff --check` 与尾随空格检查干净；`scripts/tests` 8 项单测通过；Swift 单测随 CI 构建校验。
- **构建记录**：commit `a46256d`，GitHub Actions `Build IPA` [run #10](https://github.com/cbb0924/test/actions/runs/52563718070) 结论 `success`（前两次尝试排队阶段未分配到 macOS runner 被取消，第 3 次成功）；产物 `artifacts/legado-unsigned.ipa`（SHA256 `4372ca156acc5f06fa501b746d1110400396fdd8195343c2b8e384f162d16053`）。

## 2026-12-30（视频全屏播放体验 + 书源脚本兼容层补全）

- **类型**：体验修复 / 规则引擎 / 书源兼容
- **改动摘要**：
  1. 视频页默认竖屏：`beginVideoOrientation()` 改为锁定竖屏，不再自动横屏；用户点击全屏按钮后手动进入横屏，退出全屏回到竖屏。
  2. 视频页真正全屏：隐藏导航栏返回键、底部标签栏、状态栏与 Home Indicator（`.navigationBarHidden(true)` / `.readingTabBarHidden()` / `.statusBarHidden(true)` / `.readingHomeIndicatorHidden(true)`），移除系统原生播放控件层（`VideoPlayer` → 自定义 `AVPlayerLayer` 视图），只保留一套自定义控制栏，视频区域 `ignoresSafeArea()` 铺满屏幕。
  3. 控制栏交互：点击画面显示/隐藏控制层，播放中 4 秒无操作自动隐藏（暂停、拖动进度、选集弹层/加载中/错误时不隐藏）；顶部为返回、书名/章节、直播标识、清晰度菜单、锁屏、全屏切换；底部为进度条（当前时间/总时长/可拖动）与上一集/下一集/选集；中间为播放/暂停按钮。
  4. 锁屏防误触：新增锁定按钮，锁定后全屏透明层拦截一切触摸，只保留右侧锁图标（点击解锁），误触屏幕仅提示「屏幕已锁定，点击锁图标解锁」。
  5. 书源脚本兼容（`bookSource_cleaned_202612271322.json` 复查）：放开 `eval(` 限制（仅保留 `while(true)`/`while(1)`/`for(;;)`/`Function` 构造拦截）；`JavaString`/字节编解码支持 GBK/GB2312/GB18030、Big5、Shift-JIS、Windows-1252；新增 `__legadoUnescapeEntities` / `__legadoEncodeCharset` / `__legadoDecodeCharset`；DOM 元素方法新增 `parent()`、`previousElementSibling()`、`nextElementSibling()`、`not()`、`className()`、`elementSiblingIndex()`；`java.connect` / `java.ajaxAll` 返回带 `statusCode()/header()/body()/raw()` 的 Response 对象；新增 `XMLHttpRequest`、`OkHttpClient/Request/Response`、`cn.hutool.crypto.digest.DigestUtil`、`cn.hutool.core.codec.Base64`、`android.text.TextUtils`、`android.util.Base64` 全局 `android` 命名空间、`java.math.BigInteger`、`List.subList()`、`Book.setReverseToc/putCustomVariable/getCustomVariable`；`java.ajaxTestAll` 改为兼容新 Response 形态。
- **关键文件**：
  - `App/Features/Reader/ReaderVideoView.swift`、`App/Features/Reader/ReaderSupport.swift`
  - `Sources/LegadoCore/RuleEngine/JavaScriptRuleEvaluator.swift`、`Sources/LegadoCore/RuleEngine/HTMLRuleEvaluator.swift`
  - `Tests/LegadoCoreTests/JavaScriptRuleEvaluatorTests.swift`、`Tests/LegadoCoreTests/NestedRuleBridgeTests.swift`
- **验证**：`node --check` 校验 `scriptDOMBootstrap` / `javaImporterBootstrap` 通过；Node 模拟 harness 12 项断言通过（Hutool MD5/Base64、TextUtils、android Base64、BigInteger、OkHttp 请求、JavaImporter 导入、eval 等）；`scripts/tests` 8 项单测通过；`git diff --check` 与尾随空格检查干净；书源复查报告 `bookSource_audit_recheck/report.md`（537 条全部判定可用）。
- **构建记录**：commit `74a278b` 的 `Build IPA` run #9 在排队阶段因 macOS runner 容量不足被取消；该提交无后续改动，随 `a46256d` 的 [run #10](https://github.com/cbb0924/test/actions/runs/52563718070) 一并编译通过。

## 2026-12-29（视频横屏/清晰度、删除确认定位、字数标签与书源依赖补全）

- **类型**：功能 / 体验修复 / 规则引擎 / 书源兼容
- **改动摘要**：
  1. 发现页书源长按删除改为锚定所选书源行的悬浮确认卡片：优先显示在目标行下方，空间不足自动翻到上方，左右限制在屏幕安全边距内；点击遮罩取消。
  2. 视频播放页支持横屏全屏：进入视频页自动切换横屏，横屏时标题栏覆盖在视频上方，支持手动横屏/竖屏切换，退出后恢复竖屏并放开旋转；`ReaderScreenOrientation` 补充 iOS 15 强制旋转与视频方向控制。
  3. 视频清晰度：解析 HLS 主播放列表中的多清晰度（`RESOLUTION`/`BANDWIDTH`），标题栏提供「自动 / 1080P / 720P …」切换；默认 `preferredPeakBitRate = 0` 自适应码率，选择具体清晰度时按对应带宽上限播放。
  4. 书籍列表字数标签：新增 `SearchBook.wordCountDisplay` 格式化「万字/字」；搜索结果行、发现书源书籍行新增 `BookWordCountBadge` 胶囊标签（无有效字数时不显示）。
  5. 书源卡片整行可点：`SearchBookRow` / `ExploreBookRow` 补 `frame(maxWidth: .infinity)` + `contentShape(Rectangle())`，搜索结果行改为 `NavigationLink` 直连详情页。
  6. 书源依赖补全：`java` 桥新增 `aesBase64DecodeToString`（4/6 参）、`aesBase64DecodeToByteArray`、`aesEncodeToBase64String`、`aesEncodeArgsBase64Str`、`aesDecodeToString`、`aesEncodeToString`、`aesDecodeArgsBase64Str`、`aesEncodeToByteArray`、`aesEncodeToBase64ByteArray`、`desBase64DecodeToString`、`desDecodeToString`、`desEncodeToString`、`desEncodeToBase64String`、`tripleDESEncodeBase64Str`、`tripleDESDecodeStr`、`tripleDESEncodeArgsBase64Str`、`tripleDESDecodeArgsBase64Str`、`digestHex`、`digestBase64Str`、`HMacHex`、`HMacBase64`；`createSymmetricCrypto` / `Cipher` 扩展支持 AES / DES / DESede 的 ECB / CBC（PKCS5Padding / PKCS7Padding / NoPadding），新增原生 `__legadoCipher` / `__legadoHmac`；补充 `java.t2s` / `java.s2t`（繁简转换）、`java.toNumChapter`（章节中文数字转阿拉伯数字）、`java.openUrl`、`java.sleep`、`java.base64Decoder`、`java.refreshTocUrl`、`java.reLoginView` / `reUiView` / `upLoginData` / `searchBook` / `showBrowser` / `getThemeConfig` 的安全实现或降级。
  7. 爱看吧等书源目录解析：修复 JS 规则输入中 HTML 元素数组在 JSC 桥接下缺少 `size()/get()/text()/attr()` 的问题（统一转换 `result/$/src` 的数组绑定并幂等挂载方法）；`BookUpdateCoordinator` 在目录首页已成功时把后续分页 / `nextTocUrl` 错误降级为 warning 并保留目录；`BookDetailViewModel` 自动找源只探测最多 18 个可搜索同类型书源并限时 12 秒，避免「当前源不可用」无限刷新。
  8. 我的 → 切换模块新增「启动时恢复上次模块」开关（默认关闭：每次启动默认进入阅读 App；开启后进入上次使用的模块），`AppModule.launchModule` + `RootTabView` 启动时一次性应用。
- **关键文件**：
  - `App/Features/Explore/ExploreView.swift`、`App/RootTabView.swift`、`App/Features/Modules/AppModule.swift`、`App/Features/Modules/ModuleViews.swift`
  - `App/Features/Books/BookDetailViewModel.swift`、`Sources/LegadoCore/Book/BookUpdateCoordinator.swift`、`Sources/LegadoCore/Domain/SearchBook.swift`
  - `Sources/LegadoCore/RuleEngine/JavaScriptRuleEvaluator.swift`
  - `App/Features/Reader/ReaderSupport.swift`、`App/Features/Reader/ReaderVideoView.swift`
  - `Tests/LegadoCoreTests/BookSourceSwitchServiceTests.swift`、`Tests/LegadoCoreTests/JavaScriptRuleEvaluatorTests.swift`、`Tests/LegadoAppModelsTests/ModuleSwitchTests.swift`
- **验证**：JS 兼容层经 Node 语法检查与模拟 harness 断言通过（AES/CBC、AES/ECB、3DES/CBC 加解密、digestHex、HMacBase64）；`scripts/tests` 8 项单测通过；`git diff --check` 与尾随空格检查干净。
- **构建记录**：commit `8ea8ffd`，GitHub Actions `Build IPA` [run #8](https://github.com/cbb0924/test/actions/runs/52544950278) 结论 `success`（前 4 次尝试排队阶段未分配到 macOS runner 被取消，第 5 次成功）；产物 `artifacts/legado-unsigned.ipa`（SHA256 `7d6073696c1fa3cdb988f85dca25c66250b73ced02c2b554425cd5d1e13d91c9`）。

## 2026-12-29（多模块 / 视频播放 / 书源审计与依赖兼容层）

- **类型**：功能 / 规则引擎 / 书源数据
- **改动摘要**：
  1. 视频/直播书源可正常解析播放：新增 `VideoSourceResolver`，识别直链、`{url,headers}` JSON、首行 URL + 头部、`<js>` 规则结果；规则引擎 `java` 桥新增 `htmlFormat`；新增 `ReaderVideoView`（`VideoPlayer` + `AVURLAssetHTTPHeaderFieldsKey` 头部注入、选集、自动下一集、后台暂停、毫秒级进度持久化），`ReaderViewModel.isVideoBook`，「开始播放 / 继续播放」入口。
  2. 规则引擎内置 JDK-lite 兼容层：`JavaString`（字符集编解码）、`ArrayList / HashMap / LinkedHashMap / StringBuilder`、`ByteArrayInputStream / ByteArrayOutputStream`、`MessageDigest`（MD5/SHA-1/256/384/512）、`SecureRandom`、`ByteBuffer`、`UUID`、`Integer`、`System`、`URLDecoder`、`Arrays.copyOf/copyOfRange`，并挂载 `java.lang/util/security/io/net/nio` 命名空间；原生 block 新增 `__legadoDigest / __legadoRandomBytes`。`JavaImporter` 白名单保持不变（`java.io.File` 等仍不可导入）。
  3. 书源审计脚本 `scripts/audit_book_sources.py` 改造：`UNSUPPORTED` 收紧为真正不支持的接口（文件读写、验证码、非对称加密、Nashorn Java.type、java.io 文件流、zip 流、BigInteger、java.security 非对称/签名、Windows/进程/反射、Android 专属、org.json、第三方包、java.net 网络类）；修复 `{{ }}` 模板与 `##正则##替换` 导致的 JS 语法误报；JSON 转义字符串解析；新增自动修复（零宽字符清理、解构箭头函数补括号），仅复检通过才保留。
  4. 书架/发现 UI：书架右上角按钮改为操作面板；发现页书源长按操作组（置顶/编辑/登录/搜索/刷新/删除）；移除「从喜欢的书源开始」卡片；发现搜索改为搜索书源；类型徽标支持听书/漫画/文件/视频。
  5. 多模块：我的 → 切换模块（阅读 App / 网络模块 / 拓展 App）；`AppModule`、`WebModuleStore`、`ModuleCoordinator`、`ModuleViews`、`WebModuleViews`（WKWebView 浏览器：前进/后退/刷新/进度/标题），切换时 `ListeningSessionManager.shared.stopSession()` 停听书并销毁旧视图树，模块数据按模块前缀隔离。
  6. 阅读器：漫画/视频隐藏底部配置栏；小说底部改为**当前章节进度**可拖动进度条（`ReaderChapterProgressSlider`），左右为上一章/下一章。
  7. 书源清理结果（`bookSource_202612271322.json` 689 条）：保留 **537** 条（可用 533 + 自动修复 4），剔除无法访问 74、重复 69、脚本不兼容 4、视频能力不支持 3、规则缺失 2；详见 `docs/book-source-audit.md`。
- **关键文件**：
  - `Sources/LegadoCore/RuleEngine/JavaScriptRuleEvaluator.swift`、`Sources/LegadoCore/Book/VideoSourceResolver.swift`、`Sources/LegadoCore/Book/NetworkBookService.swift`
  - `App/Features/Reader/ReaderVideoView.swift`、`ReaderView.swift`、`ReaderSupport.swift`、`ReaderViewModel.swift`、`App/Features/Books/BookDetailView.swift`
  - `App/Features/Modules/*`、`App/RootTabView.swift`、`App/Features/Explore/ExploreView.swift`
  - `Tests/LegadoCoreTests/JavaScriptRuleEvaluatorTests.swift`、`Tests/LegadoAppModelsTests/ModuleSwitchTests.swift`
  - `scripts/audit_book_sources.py`、`docs/book-source-audit.md`、`Legado.xcodeproj/project.pbxproj`、`Package.swift`
- **验证**：`python -m py_compile scripts/audit_book_sources.py`、`scripts/tests` 8 项单测通过、书源 JSON 与 plist 校验通过、尾随空格与 `git diff --check` 干净；规则引擎 JDK-lite polyfill 经 Node 模拟 harness 验证（MD5/字节编解码/集合/流全部断言通过）。
- **构建记录**：commit `9f370fd` 首次构建失败（`VideoSourceResolver.swift` JSON 可选值未解包），修复提交 `ef865b9` 后 GitHub Actions `Build IPA` [run #7](https://github.com/cbb0924/test/actions/runs/52525397152) 结论 `success`；产物 `artifacts/legado-unsigned.ipa`（SHA256 `2ab30df8af9d5c88a7321645d1092a1b2fca4bc1abdaf45bf2c7d37958515086`）。

## 2026-12-29

- **类型**：规则 / 工程
- **改动摘要**：建立项目规则与变动记录机制，配置 GitHub Actions IPA 构建与自动下载流程。
- **关键文件**：
  - `.workbuddy/RULES.md`：项目长期规则（分层规范、编译门禁、收尾流程、安卓参考项目、多模块架构约束）。
  - `.workbuddy/CHANGELOG.md`：本变动记录。
  - `scripts/ci_ipa.py`：等待 `Build IPA` 工作流并下载解压 `legado-unsigned-ipa` 产物的辅助脚本（不包含凭据）。
- **验证**：`python -m py_compile scripts/ci_ipa.py`；`python scripts/ci_ipa.py --info-only` 查询工作流正常。
- **构建记录**：commit `39b16fb`，GitHub Actions `Build IPA` [run #5](https://github.com/cbb0924/test/actions/runs/52514641374) 结论 `success`；产物已下载到 `artifacts/legado-unsigned.ipa`（SHA256 `e9f5e4cd45cf6acca0a7739ea2cde1b7adb4f6371f2327bd8d8cdfeac27353af`）。
