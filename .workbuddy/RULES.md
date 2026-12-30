# Legado iOS 项目规则

> 本文件适用于两台电脑上的阅读 App（iOS / iPadOS）仓库，长期规则对后续所有改动生效。
>
> 路径对照（两台电脑的工作目录结构相同，仅盘符/目录前缀不同，规则中出现的仓库路径均指当前电脑对应的路径）：
> - 电脑 A：iOS 仓库 `D:\workbudySpace\IPhoneApp\legado-ios-main`，安卓参考项目 `D:\workbudySpace\IPhoneApp\read---backup-develop`
> - 电脑 B：iOS 仓库 `F:\workbudySpace\iphone\test`，安卓参考项目 `F:\workbudySpace\iphone\read---backup-develop`
>
> 规则文件与变动记录随代码一起提交到仓库的 `.workbuddy/` 目录；每次改动必须同步更新 `.workbuddy/CHANGELOG.md`，后续任何规则新增或修改也必须同步更新本文件与 `.workbuddy/CHANGELOG.md`。

## 1. 项目定位

- 本仓库（iOS）是后续持续更新的**阅读 App（iOS / iPadOS）项目**，最低 iOS 16（集成红果 App 模块后不再兼容 iOS 15），Swift 6；App 显示名称保持「阅读」。仓库路径见上方路径对照。
- 主要目录：
  - `App/`：SwiftUI 页面（`App/Features/<Feature>`）、应用入口 `LegadoApp.swift`、`RootTabView.swift`、`DesignSystem.swift` 与资源。
  - `Sources/LegadoCore/`：书源、规则引擎、网络、持久化、搜索、阅读、RSS、同步、TTS 等核心逻辑。
  - `Modules/Hongguo/`：红果 App 独立模块（本地 Swift Package `HongguoModule`，源码、JS 资源与品牌资源均在模块内，与阅读 App 代码/命名空间隔离）。
  - `Tests/LegadoCoreTests/`、`Tests/LegadoAppModelsTests/`、`Tests/LegadoReaderTests/`、`Tests/LegadoReaderUITests/`：核心、页面模型、阅读器与 UI 测试。
  - `scripts/`、`docs/`：自检脚本、CI 辅助脚本与开发文档。
- 详细开发说明见 `docs/DEVELOPMENT.md`，提交前先读相关章节。

## 2. 安卓版参考项目

- 安卓版阅读 App 位于当前电脑对应的 `read---backup-develop` 目录（路径见上方路径对照），是**只读参考**，不要修改、不要提交到本仓库。
- iOS 版做功能补全、交互对齐或修 bug 时，优先到安卓项目中查对应实现（`app/`、`modules/`、书源规则、阅读排版、TTS、同步、导入导出等），理解其数据模型与边界逻辑后再用 Swift 惯用方式实现。
- 参考安卓逻辑不等于照搬：保持 iOS 现有的分层、命名、Swift 6 并发安全与 SwiftUI 架构；两端行为有差异时以 iOS 现有约定为准，并在提交说明里写清取舍。

## 3. 代码规范与分层

- **规范工整、结构清晰、分层明确**：
  - 视图层（`App/Features/**`）只负责界面与交互，不写书源解析、网络、持久化等业务逻辑；业务逻辑放 `Sources/LegadoCore/**` 或独立的 Model/Service。
  - 遵守现有分层边界：`App` 依赖 `LegadoCore`，`LegadoCore` 不反向依赖 UI；跨模块依赖通过协议或值类型注入，避免循环依赖。
  - 新增文件按现有目录归属放置；遵循 Xcode 工程已有的文件组织方式，新增 Swift 文件要确保被对应 target 纳入编译（检查 `project.pbxproj` / `Package.swift` 的 exclude / sources 列表，避免漏编或重复编译）。
  - 命名语义化，一个类型/函数只做一件事；大文件拆分小文件，禁止把大段逻辑堆进已有的巨型视图文件。
  - 保持 Swift 6 并发安全：跨线程状态用 `@MainActor` / `Sendable` / actor 明确隔离；不要在 `View` 里直接做磁盘或网络 IO。
  - 保持 SwiftUI 状态管理约定（`@StateObject` / `@ObservedObject` / `@EnvironmentObject`），新增长生命周期任务必须可取消。
  - 注释规范：后续功能开发新增或修改的注释统一使用中文；不加无意义注释，只在复杂规则、平台兼容、非显然取舍处写简洁中文说明。
  - **按钮整块可点**：所有按钮与可点击行（尤其是 `.buttonStyle(.plain)`、Form/List 行内按钮、带胶囊 / 圆形背景的图标按钮）必须保证整个视觉按钮区域（含背景、图标和文字左右空白）都可响应点击，不能只有文字或图标局部有效；label 需撑满可用宽度（`frame(maxWidth: .infinity)` 或行布局铺满）并使用 `.readingFullHitArea()` / `.contentShape(Rectangle())`，必要时增大 `padding` 或最小点击尺寸（44pt）。
  - 不留尾随空格（`scripts/self-check.sh` 会检查），不提交 `.idea/`、构建产物、证书、个人配置。
- 改动尽量小步聚焦，不顺手重构无关代码；需要较大重构时先保证行为一致并补测试。

## 4. 编译校验与测试

- 本机是 Windows，没有 `xcodebuild` / Swift 工具链；能做的本地静态校验必须先做：
  - 改到的资源 JSON 用 `python -m json.tool` 校验；
  - 改了 `scripts/tests` 相关脚本时运行 `python -m unittest discover -s scripts/tests -v`；
  - 检查 `App` / `Sources` / `Tests` 无尾随空格、无语法明显错误、无遗留调试代码。
- **编译门禁以 GitHub Actions 的 `Build IPA`（`build-ipa.yml`）为准**：每次改代码推送后必须等 macOS runner 的 `xcodebuild` Release 构建成功；失败要立即修复并重跑，不能带着红色构建结束。
- 涉及 `LegadoCore` / 页面模型 / 阅读器逻辑的改动，应补充或更新对应测试（`LegadoCoreTests` / `LegadoAppModelsTests` / `LegadoReaderTests`）；UI 相关改动尽量在已有 UI 测试或自检脚本中覆盖。
- 完成标准：本地静态校验通过 + `Build IPA` 工作流成功 + IPA 已下载。

## 5. 每次改动后的固定收尾流程

每次代码或资源改动结束，必须自动完成以下步骤，不需要用户再次提醒：

1. 按第 4 节完成本地静态校验，并按第 6 节核对多模块影响。
2. 更新 `.workbuddy/CHANGELOG.md`（记录日期、改动内容、涉及文件、验证结果、IPA 构建信息）。
3. `git add` 相关文件并 `git commit`（提交说明简洁描述改了什么、为什么），然后 `git push origin main`。
4. 等待 GitHub Actions `Build IPA` 对该提交构建完成；用仓库内的 `scripts/ci_ipa.py --wait` 等待并检查结论，必须为 `success`；若失败，拉取失败 job 日志定位并修复，再次提交，直到通过。
5. 构建成功后下载 artifact `legado-unsigned-ipa`，解压出 IPA 保存到 `artifacts/`（已被 `.gitignore` 忽略，不提交），在最终回复里给出 IPA 路径、提交号与 Actions 运行链接。
6. `.workbuddy/` 下的规则文件与变动记录必须纳入提交，不能只留在本地。
7. 不提交任何密钥、令牌、Apple ID、证书、`.ipa` 等敏感或大文件。

## 6. 多模块架构要求（「我的」页签切换模块）

后续会为 App 增加**多模块**能力，作为长期架构约束，新增功能时不得违背：

- **入口与形态**：在「我的」页签中提供模块切换入口；用户切换模块后，App 呈现为**另一个完整的独立模块**（相当于 App 里嵌套了另一个 App），而不是在原模块上叠加几个页面。若通过搜索框输入指定编码等其他入口进入独立模块，同样按需创建并通过独立的根视图呈现，不得影响原模块功能与状态。
- **功能隔离**：每个模块拥有独立的页面根、导航栈、状态仓库、数据域与功能集合；模块 A 的模型、服务、页面、路由、设置项不得直接依赖或调用模块 B 的内部实现。新增模块功能只能落在自己的模块目录/命名空间内，不得改动其他模块的行为与数据。
- **可共享部分**：设计系统（颜色、字体、组件样式）、通用基础能力（网络底层、存储底层、日志、通用工具、依赖库）可以复用，但必须保持无模块业务语义；共享层的改动不能破坏任一模块。
- **数据隔离**：各模块的持久化数据、缓存、UserDefaults key、数据库表/文件、通知与深链标识按模块命名空间隔离（如带模块前缀），切换模块不能串数据；删除或重置模块数据只影响该模块。
- **切换时必须彻底回收旧模块**：
  - 切换时先对旧模块执行完整的生命周期 `deactivate / teardown`：取消所有 `Task`、`Timer`、`DispatchWorkItem`、长连接、轮询、下载/缓存队列；
  - 停止 TTS / 音频播放 / 听书会话 / 录音与语音识别、定位、传感器、后台刷新、通知观察者、`NotificationCenter` / KVO 监听；
  - 释放大内存缓存、关闭文件句柄/数据库连接，退出旧模块的弹窗与全屏覆盖；
  - 旧模块的视图树必须真正销毁（例如按模块标识重建根视图，不使用仅隐藏/透明/保活的方式），切换完成后旧模块不得有任何后台任务或定时器继续运行，避免额外耗电。
- **实现约定**：
  - 建立模块注册表（模块 ID、显示名、图标、根视图、入口配置）与统一生命周期协议；每个模块声明自己的后台任务/资源并在停用时注销，禁止用不受控的全局单例长时间驻留。
  - 切换操作要先完整停旧模块、再激活新模块；切换过程可显示轻量过渡态，但不能让两个模块同时处于活跃状态。
  - 只有当前活跃模块允许发起网络、刷新与后台任务；非活跃模块不得被定时唤醒。
  - 多模块相关实现需要按第 3 节分层放在清晰目录中，并为模块切换/生命周期回收补充测试或可验证的自检。

## 7. 文档与变更记录

- `.workbuddy/RULES.md`：本规则文件，规则任何新增/修改都必须同步更新本文件，并同步到当前项目规则中。
- `.workbuddy/CHANGELOG.md`：项目变动记录（按时间倒序或正序清晰追加即可），每次改动必须新增条目，包含：日期、类型（功能/修复/规则/构建）、改动摘要、关键文件、验证方式与结果、对应提交/构建信息。
- 构建与脚本助手：`scripts/ci_ipa.py`（等待 `Build IPA` 工作流并下载解压 IPA，凭据取本机 Git Credential Manager）。
- 仅修改 `.workbuddy/` 规则或文档、不涉及代码与资源时，提交信息加 `[skip ci]`，不触发 GitHub Actions 构建；涉及代码/资源/脚本的改动仍必须执行完整 Build IPA 流程。
