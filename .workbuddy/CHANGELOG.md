# 变动记录（CHANGELOG）

> 每次改动在文件顶部追加一条记录，勿删除历史条目。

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
