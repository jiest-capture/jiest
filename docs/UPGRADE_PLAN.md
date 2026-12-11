# Jiest 全量功能升级实施方案（v2.0 Roadmap）

> **适用项目**：`Jiest`  
> **技术基线**：macOS 14.0+、Swift 6.0 (`SWIFT_STRICT_CONCURRENCY = complete`)、AppKit + SwiftUI 混合架构、XcodeGen (`project.yml` + `syncedFolder`)、零外部第三方依赖优先（复用系统框架 `Vision` / `ScreenCaptureKit` / `AVFoundation` / `AppIntents` / `libsqlite3`）。  
> **覆盖范围**：审计报告全部 10 项升级（P0 4 项 + P1 3 项 + P2 3 项），按 4 个里程碑（M1–M4）分阶段交付，并遵循 `docs/ARCHITECTURE.md` 的协议解耦与零文件冲突并行开发规范。

---

## 1. 总体架构原则与工程门禁

1. **契约先行（Core-First）**：每个里程碑启动前，先由 `architect` 一次性补齐 `Sources/Core/Models/` 与 `Sources/Core/Protocols/` 的类型与协议默认实现（`public extension` 保证现有 Stub 与单元测试零破坏），随后各模块工程师零冲突并行落地。
2. **严苛并发零警告**：所有 UI/窗口/Coordinator 严格标注 `@MainActor`；所有编解码、OCR、图像管线、SQLite 索引、图床网络、录屏写入器均为 `Sendable` 或 `actor`；`xcodebuild` 编译必须达到 **0 concurrency warnings**。
3. **三语同步**：所有新增用户可见文案必须同步写入 `Resources/{en,zh-Hans,zh-Hant}.lproj/Localizable.strings` 并在 `docs/I18N_KEYS.md` 登记，确保 `LocalizationTests` 100% 通过。
4. **测试宿主隔离**：新增系统能力（SQLite 路径、App Intents、AXUIElement、录屏流、图床传输、贴图持久化）必须提供协议注入（DI），测试中严禁污染真实 `UserDefaults`、真实 `Application Support` 或弹出 TCC 权限窗。
5. **验收门禁**：每个里程碑合并前必须通过 `./scripts/build.sh test` 全量单测，并更新受影响模块的专项 XCTest。

---

## 2. 里程碑总览与依赖关系

| 里程碑 | 包含能力 | 核心目标 | 涉及模块 |
|---|---|---|---|
| **M1（核心底座与高频痛点）** | `#1` 智能隐私脱敏、`#2` P3 色域 + 分层缓存 + PDF/有损 WebP、`#3` 贴图超级增强、`#4` 持久化 OCR 历史库 + Sidecar 矢量复编辑 | 消除架构隐性短板，高频体验全面超越主流同类截图工具 | `Core`、`Tools`、`Canvas`、`UI`、`System` |
| **M2（视觉与捕获护城河）** | `#5` AXUIElement 控件级捕获、`#6` 结构化 OCR（表格/代码）+ 一键前景抠图 | 发挥 macOS 14+ 原生 Vision 与 Accessibility 极致能力 | `Core`、`Capture`、`Tools`、`UI` |
| **M3（自动化与生态闭环）** | `#7` App Intents + `jiest-cli` + 按应用规则引擎、`#10` 可插拔图床矩阵 + 富文本模板 | 打通 Shortcuts / Raycast / Alfred / AI Agent 与多图床分发 | `Core`、`System`、`UI`、`App`、`project.yml` |
| **M4（产品边界大杀器）** | `#8` 轻量动态录屏（GIF/MP4 + 光标/按键）、`#9` 多图拼贴/左右 Diff 画布 + 教程标注件（键帽/Callout/Mockup） | 补齐 CleanShot X 录屏与产品展示级成图能力 | `Core`、`Capture`、`Canvas`、`UI` |

---

## 3. 分项详细技术方案

### M1-1：`#1` 一键智能隐私脱敏（Auto-Redaction）

#### 1) Core 契约变更
- `Sources/Core/Models/DocumentModels.swift` 新增：
  - `SensitiveEntityKind: String, Sendable, Codable, CaseIterable, Hashable`（`.email`, `.phone`, `.ipv4`, `.ipv6`, `.apiKey`, `.jwt`, `.creditCard`, `.idCard`, `.face`）
  - `SensitiveRegion: Sendable, Codable, Identifiable, Hashable`（`id`, `kind`, `imageBoundingBox: CGRect`, `matchedPreview: String?`, `confidence: Float`）
  - `AutoRedactionConfig: Sendable, Codable, Equatable`（启用的实体集合、默认遮盖方式 `ConcealMode`、模糊强度）
- `Sources/Core/Models/PreferencesModels.swift`：`AppPreferences` 增加 `autoRedactionConfig: AutoRedactionConfig`（带 `decodeIfPresent` 向后兼容）。
- `Sources/Core/Protocols/ToolsProtocols.swift`：在 `OCRServicing` 新增（带默认返回空数组扩展）：
  ```swift
  func detectSensitiveRegions(
      in image: CGImage,
      config: AutoRedactionConfig,
      primaryLanguage: String
  ) async throws -> [SensitiveRegion]
  ```

#### 2) 模块实现
- **`Sources/Tools/SensitiveEntityScanner.swift`（新建）**：
  - 文本类敏感信息：调用 `VisionOCRService.performRecognitionSync` 获取 `VNRecognizedTextObservation`，**关键点在于使用 `candidate.boundingBox(for: range)` 获取子串级精准边界框**（而非整行框，避免误伤同行非敏感字）。
  - 内置高精度正则库：AWS Access Key (`AKIA[0-9A-Z]{16}`)、GitHub Token (`gh[pousr]_[A-Za-z0-9_]{36,}`)、OpenAI/Anthropic Key (`sk-[A-Za-z0-9\-_]{20,}`)、JWT (`eyJ...\.eyJ...\....`)、Bearer Token、Email、中国大陆/国际手机号、IPv4/IPv6、Luhn 校验银行卡号。
  - 人脸检测：当 `.face` 启用时，在同一 `VNImageRequestHandler` 中并行执行 `VNDetectFaceRectanglesRequest`，坐标转换为顶左像素坐标系并做适度外扩（8%）。
- **`Sources/UI/Editor/EditorToolbarsView.swift` & `EditorViewModel.swift`**：
  - 编辑器顶部工具栏 Conceal 下拉及子工具栏新增「一键智能脱敏」按钮（快捷键 `⌘⇧X`），弹出轻量结果摘要 Popover（按类别勾选/取消，点击应用）。
  - 应用时将每个选中的 `SensitiveRegion` 转为独立的 `AnnotationKind.conceal(rect:mode:shape:textBoxes:)`，合并为单次 `CanvasSession` Undo 快照；用户事后可单独选中任意一个打码块微调或删除。

#### 3) 测试验收
- `Tests/JiestTests/Tools/SensitiveEntityScannerTests.swift`：合成含 API Key、邮箱、手机号、IP、JWT 的测试图，验证子串级边界框定位精度、Luhn 误报过滤及全流程并发安全。

---

### M1-2：`#2` Display P3 广色域保真 + 分层渲染缓存 + 矢量 PDF / 有损 WebP 导出

#### 1) Core 契约变更
- `Sources/Core/Models/PreferencesModels.swift`：`ImageExportFormat` 新增 `.pdf`（`utType: .pdf`, `fileExtension: "pdf"`, `supportsLossyQuality: false`）。
- `Sources/Core/Protocols/CanvasProtocols.swift`：在 `CanvasRendering` 新增矢量 PDF 导出方法（带默认抛 `notImplemented` 扩展）：
  ```swift
  func renderVectorPDF(
      _ document: ScreenshotDocument,
      includeBackdrop: Bool,
      downscaleTo1x: Bool
  ) throws -> Data
  ```

#### 2) 模块实现
- **Display P3 广色域保真（`Sources/Canvas/CanvasGeometry.swift`、`BackdropRenderer.swift`、`Sources/Capture/ScreenCaptureBackend.swift`）**：
  - 将 `CanvasGeometry.makeRGBAContext(width:height:colorSpace:)` 改为接收可选 `CGColorSpace`，默认继承 `document.baseImage.colorSpace`（若为非 RGB 或 nil 则回退 `CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpace(name: CGColorSpace.sRGB)!`）。
  - `ScreenCaptureBackend` 在构造 `SCStreamConfiguration` 时显式设置 `colorSpaceName = CGColorSpace.displayP3`，确保截图阶段即保留广色域。
- **分层渲染缓存（`Sources/Canvas/CanvasRenderCache.swift` 新建 + `CanvasRenderer.swift` 改造）**：
  - 引入线程安全缓存（按 `baseImage` 标识 + `cropRect` + `rotation` + `extendedCanvas` 哈希缓存预处理后的底图；按 `backdrop` 配置哈希缓存背景图层）。
  - 交互拖拽标注时直接复用底图与背景缓存，仅重绘标注层与脏矩形，20,000px 滚动长图拖拽帧率稳定在 60fps。
  - 在 `CanvasSession` 中对 `undoStack` 引入基于字节预算的动态裁剪（例如上限 512MB），避免长图多次光栅化导致内存暴涨。
- **矢量 PDF 导出（`Sources/Canvas/VectorPDFExporter.swift` 新建）**：
  - 使用 `CGContext(consumer:mediaBox:nil)` 创建 `CGPDFContext`：底图/Conceal 光栅层以无损嵌入，而 `line`、`arrow`、`rectangle`、`oval`、`text`、`counter`、`ruler` 直接走 CoreGraphics 矢量路径与 CoreText 字体绘制，导出 PDF 任意放大文字与箭头均保持锐利且文字可选中。
- **有损 WebP 编码（`Sources/Tools/ImageEncodingService.swift`）**：
  - 检测系统 ImageIO 是否支持 `org.webmproject.webp` 有损编码（macOS 14+ ImageIO 支持读取，写入按系统能力探测）；若系统 `CGImageDestination` 支持则传入 `kCGImageDestinationLossyCompressionQuality`；若不支持，在 `lossyQuality < 0.99` 时提供颜色量化预处理或清晰回退至 `WebPLosslessEncoder` 并在 UI 标注无损提示，同时预留 `AVIF` (`public.avif`) 探测入口。

#### 3) 测试验收
- `Tests/JiestTests/Canvas/CanvasColorSpaceAndCacheTests.swift`：验证 Display P3 截图经 `renderDocument` 后保留 P3 `colorSpace`、缓存命中一致性、以及 `renderVectorPDF` 输出有效 `%PDF-` 且包含可解析文本/页面尺寸。

---

### M1-3：`#3` 贴图窗口（Pin）超级增强

#### 1) Core 契约变更
- `Sources/Core/Models/DocumentModels.swift` 新增 `PinnedWindowSnapshot: Sendable, Codable, Identifiable`（`id`, `imageFileName`, `frame`, `scaleFactor`, `zoomScale`, `opacity`, `isClickThrough`, `groupName`, `title`）。
- `Sources/Core/Protocols/UISystemProtocols.swift`：`PinnedWindowManaging` 新增（带默认空实现扩展）：
  - `func setClickThrough(_ enabled: Bool, for id: UUID)`
  - `func setOpacity(_ opacity: CGFloat, for id: UUID)`
  - `func restorePersistedPinnedWindows() async`

#### 2) 模块实现
- **`Sources/UI/Pinned/PinnedWindowManager.swift`**：
  - **鼠标穿透（幽灵模式）**：新增 `isClickThrough: Bool` 状态，开启时设置 `panel.ignoresMouseEvents = true`、窗口边框转为虚线提示并将透明度默认降至 `0.65`；支持通过菜单栏「退出全部穿透」、全局快捷键或按住 `⌘⌥` 临时恢复交互来关闭穿透。
  - **连续透明度调节**：在 `PinnedFloatingPanel.scrollWheel` 中检测 `event.modifierFlags.contains(.option)`，按住 `⌥` 滚动滚轮以 `0.05` 步长连续调节 `alphaValue`（`0.15...1.0`）并复用 `ZoomBadge` 胶囊展示百分比。
  - **贴图内直接 OCR 与取色**：Hover 工具条与右键菜单新增「识别文字（OCR）」与「取色」按钮，直接调用 `coordinator?.performOCR(on: region:)` 并在贴图上叠加可拖拽划选的文本高亮层，选中即复制。
  - **跨重启恢复**：将活跃贴图图片异步写入 `~/Library/Application Support/Jiest/PinnedSession/`，元数据持久化到 `pins.json`；关闭单张贴图时同步清理对应缓存文件；应用启动时按偏好设置自动恢复。

#### 3) 测试验收
- `Tests/JiestTests/UI/PreferencesAndPinnedTests.swift` 扩展：验证穿透开关状态、`⌥`+滚轮透明度钳制、以及持久化快照读写与清理逻辑。

---

### M1-4：`#4` 持久化全文 OCR 历史库 + Sidecar 矢量无损复编辑

#### 1) Core 契约变更
- `Sources/Core/Models/DocumentModels.swift`：
  - `CaptureHistoryEntry` 扩展可选字段：`tags: [String]`、`isFavorite: Bool`、`hasEditableSidecar: Bool`、`sourceBundleID: String?`。
  - 新增 `EditableDocumentSidecar: Sendable, Codable`（版本号、`cropRect`、`rotation`、`extendedCanvas`、`annotations`、`backdrop`、`nextCounterValue`、`metadata`）。
- `Sources/Core/Protocols/UISystemProtocols.swift`：`CaptureLibraryServicing` 新增（带默认扩展）：
  - `func indexOCR(for fileURL: URL, text: String, sourceApp: String?, bundleID: String?) async`
  - `func toggleFavorite(for id: UUID) async`
  - `func saveEditableSidecar(for document: ScreenshotDocument, imageURL: URL) async throws`
  - `func loadEditableDocument(for entry: CaptureHistoryEntry) async throws -> ScreenshotDocument`

#### 2) 模块实现
- **`Sources/System/LibrarySQLiteStore.swift`（新建，链接系统 `libsqlite3`，零第三方依赖）**：
  - 数据库路径：`~/Library/Application Support/Jiest/library_index.sqlite3`（测试环境支持 `:memory:` 或临时目录注入）。
  - 表结构：
    - `captures(id TEXT PRIMARY KEY, file_path TEXT UNIQUE, captured_at REAL, pixel_w INT, pixel_h INT, scale REAL, mode TEXT, source_app TEXT, bundle_id TEXT, is_favorite INT, tags_json TEXT, modified_at REAL, file_size INT)`
    - `captures_fts USING fts5(file_path, filename, source_app, ocr_text, tags, tokenize='unicode61')`（支持中英文分词与前缀检索）。
- **后台静默 OCR 索引队列（`Sources/System/CaptureLibraryService.swift`）**：
  - 每次 `record(capture:savedURL:)` 后，投递一个 `.utility` 优先级后台任务调用 `OCRServicing.recognizeText`，完成后写入 SQLite FTS5，不阻塞截屏主链路。
  - 提供「重建历史索引」入口，按文件 `modified_at` 增量补齐存量截图的 OCR 文本。
- **Sidecar 矢量工程复编辑**：
  - 当偏好设置开启「保留可编辑标注」时，保存渲染图的同时在 `~/Library/Application Support/Jiest/Sidecars/<sha256(path)>.jiest.json`（或同目录隐藏文件，默认放 Application Support 保持用户桌面整洁）保存 `EditableDocumentSidecar` 与原始未打码底图引用。
  - 从 Library Popover 双击历史截图时，优先还原 `ScreenshotDocument` 的全部矢量标注与 Backdrop 配置，实现真正的无损二次编辑。
- **`Sources/UI/MenuBar/LibraryPopoverView.swift`**：
  - 搜索框支持全文 OCR 匹配并高亮命中片段预览；顶部增加筛选胶囊（全部 / 收藏 / 按来源 App / 可二次编辑）。

#### 3) 测试验收
- `Tests/JiestTests/System/LibrarySQLiteStoreTests.swift`：验证 FTS5 中英文全文搜索、增量更新、文件删除同步清理、以及 Sidecar 序列化/反序列化后标注 100% 还原。

---

### M2-1：`#5` AXUIElement 智能 UI 控件级吸附捕获

#### 1) Core 契约变更
- `Sources/Core/Models/CaptureModels.swift` 新增 `DetectedUIElement: Sendable, Equatable`（`frame: CGRect`, `role: String?`, `title: String?`, `ownerPID: pid_t`）。
- `Sources/Core/Models/PreferencesModels.swift`：`AppPreferences` 增加 `enableSmartElementDetection: Bool`（默认 `true`，无 Accessibility 权限时优雅降级为普通框选）。

#### 2) 模块实现
- **`Sources/Capture/AccessibilityElementDetector.swift`（新建）**：
  - 封装 `AXUIElementCreateSystemWide()` + `AXUIElementCopyElementAtPosition(_:_:_:_:)`，读取 `kAXPositionAttribute` 与 `kAXSizeAttribute`，并过滤掉过小（`< 12×12`）或覆盖整屏的容器节点。
  - **性能与防卡顿设计**：在独立后台串行队列执行 AX 查询，做 **16ms 节流（throttle）** 与 **单次 50ms 超时保护**（防止无响应 Electron/Web 应用阻塞光标移动），并对当前鼠标所在窗口做短时缓存。
  - **坐标系转换**：通过 `CaptureCoordinateConverter` 将 AX 全局顶左点坐标精确映射到对应显示器的 `AreaCaptureOverlayView` 局部坐标。
- **`Sources/Capture/AreaCaptureOverlay.swift`**：
  - 区域捕获未按下左键前，若开启智能控件识别，实时渲染蓝色半透明控件高亮框与角标（如 `AXButton · 120×36`）；按住 `Tab` 或滚动滚轮可在**父子控件层级间切换**（如按钮 → 卡片 → 整栏）；单击直接捕获该控件，按住拖拽则无缝切换为自由框选。

#### 3) 测试验收
- `Tests/JiestTests/Capture/AccessibilityElementDetectorTests.swift`：通过协议 Mock `AXElementQuerying` 验证父子层级遍历、尺寸过滤、多显示器坐标转换与超时降级。

---

### M2-2：`#6` 结构化 OCR（Markdown 表格 / 代码块）与一键前景主体抠图

#### 1) Core 契约变更
- `Sources/Core/Models/DocumentModels.swift` 新增：
  - `StructuredOCRMode: String, Sendable, Codable, CaseIterable`（`.plainText`, `.markdownTable`, `.codeBlock`）
  - `StructuredOCRResult: Sendable, Equatable`（`mode`, `formattedText`, `rawResult: OCRResult`）
- `Sources/Core/Protocols/ToolsProtocols.swift`：
  - `OCRServicing` 新增 `recognizeStructuredText(in:regionOfInterest:mode:primaryLanguage:) async throws -> StructuredOCRResult`
  - `ImageProcessingServicing` 新增 `extractForegroundSubject(from image: CGImage) async throws -> CGImage`

#### 2) 模块实现
- **结构化 OCR（`Sources/Tools/StructuredOCRFormatter.swift` 新建）**：
  - **Markdown 表格还原**：复用 `VisionOCRService.groupAndSortVisualLines` 得到行集合后，对所有文本块的 `minX` / `midX` 进行一维间隙聚类（Column Clustering），自动识别列边界，将同行块映射到对应列槽位，输出标准 `| Col1 | Col2 |` + `| --- | --- |` Markdown 表格。
  - **代码块还原**：根据行首 `minX` 相对于最左基准线的偏移量除以平均字符宽度，自动重建 2/4 空格缩进，并关闭中文标点自动纠错干扰，包裹为 Markdown 代码块。
- **一键前景抠图（`Sources/Tools/SubjectLiftEngine.swift` 新建）**：
  - 直接调用 macOS 14 原生 `VNGenerateForegroundInstanceMaskRequest`，通过 `observation.generateMaskedImage(ofInstances: observation.allInstances, from: handler, croppedToInstancesExtent: true)` 输出带透明通道（Alpha）的 `CVPixelBuffer` 并转为 `CGImage`（保留原色域）。
- **UI 入口（`Sources/UI/Editor/EditorToolbarsView.swift`、`QuickPreviewWindowController.swift`）**：
  - OCR 菜单新增「复制为 Markdown 表格」「复制为代码块」选项；编辑器与 QuickPreview 新增「一键抠图（去背景）」按钮，抠图后支持继续标注、复制透明 PNG 或直接贴图（Pin）。

#### 3) 测试验收
- `Tests/JiestTests/Tools/StructuredOCRAndSubjectLiftTests.swift`：构造 3×4 合成表格图与带缩进代码图验证 Markdown 输出格式；构造高对比度前景物体图验证抠图输出含 Alpha 透明像素。

---

### M3-1：`#7` 原生 App Intents（快捷指令）+ `jiest-cli` + 按应用自动化规则引擎

#### 1) Core 契约变更
- `Sources/Core/Models/AutomationRuleModels.swift`（新建）：
  - `AutomationRule: Sendable, Codable, Identifiable, Equatable`：
    - 匹配条件：`bundleIDPattern: String?`（如 `com.apple.Terminal`、`com.microsoft.VSCode`）、`windowTitleRegex: String?`、`captureModes: [CaptureMode]?`
    - 自动动作：`overrideSaveFolderPath: String?`、`overrideFilenameTemplate: String?`、`autoRedact: Bool`、`applyBackdropPresetID: String?`、`overridePostActions: PostCaptureActions?`、`runShellHookPath: String?`
- `Sources/Core/Models/PreferencesModels.swift`：`AppPreferences` 新增 `automationRules: [AutomationRule]`。

#### 2) 模块实现
- **自动化规则引擎（`Sources/System/AutomationRuleEngine.swift` 新建）**：
  - 纯函数匹配器 `evaluate(metadata: CaptureMetadata, rules: [AutomationRule]) -> ResolvedAutomationAction`，在 `AppCoordinator` 的截屏后处理管线中执行：若命中 `autoRedact`，自动异步调用 `detectSensitiveRegions` 并注入打码层；若命中目录/模板覆盖，动态替换 `ExportAndClipboardService` 参数。
  - `PreferencesWindowController` 的 `Advanced`（或新增规则子页）提供可视化规则编辑器（内置「终端/IDE 自动脱敏」「浏览器自动套用美化背景」一键模板）。
- **原生 App Intents（`Sources/System/AppIntents/JiestAppIntents.swift` 新建）**：
  - 使用苹果原生 `AppIntents` 框架暴露 5 个快捷指令动作：`CaptureAreaIntent`、`CaptureWindowIntent`、`CaptureScrollingIntent`、`InstantOCRIntent`（直接返回 `String` 供快捷指令下游使用）、`UploadImageIntent`（返回 URL）。
  - 注册 `AppShortcutsProvider`，支持 Spotlight / Siri / Shortcuts 直接调用。
- **独立命令行工具 `jiest-cli`（`Sources/CLI/main.swift` + `project.yml` 新增 `tool` Target）**：
  - 在主 App 启动本地 Unix Domain Socket IPC 服务（`~/Library/Caches/com.jiest.app/ipc.sock`，仅当前用户 `0600` 权限，避免沙盒/网络端口冲突）。
  - `jiest-cli` 支持同步阻塞返回 JSON：
    - `jiest capture area --ocr --json` → `{"file":"/path/..","text":"...","width":1200,"height":800}`
    - `jiest capture window --redact --upload --format markdown`
    - `jiest library search "报错关键词" --limit 10 --json`
  - `scripts/install.sh` 增加可选符号链接 `/usr/local/bin/jiest` 安装提示。

#### 3) 测试验收
- `Tests/JiestTests/System/AutomationRuleEngineTests.swift`：验证多规则优先级、正则边界、动作合并与 JSON IPC 协议编解码。

---

### M3-2：`#10` 可插拔图床矩阵与富文本链接模板

#### 1) Core 契约变更
- `Sources/Core/Models/PreferencesModels.swift` 新增：
  - `UploadProviderKind: String, Sendable, Codable, CaseIterable`（`.s3Compatible`, `.cloudflareR2`, `.githubRepo`, `.customWebhook`）
  - `UploadCopyTemplate: String, Sendable, Codable, CaseIterable`（`.rawURL`, `.markdown`, `.htmlImg`, `.custom`）
  - `CloudUploadConfig: Sendable, Codable, Equatable`（兼容迁移旧 `S3UploadConfig` 字段，新增 R2 AccountID、GitHub Owner/Repo/Branch/Path、Webhook URL/Headers/JSONPath 提取表达式、复制模板及上传后是否删除本地原图）。
- `Sources/Core/Protocols/UISystemProtocols.swift`：保留 `S3UploadServicing` 兼容，新增通用 `CloudUploadServicing`（由 `CloudUploadRouter` 按 `UploadProviderKind` 路由）。

#### 2) 模块实现
- **`Sources/System/Upload/` 目录新建**：
  - `CloudUploadRouter.swift`：统一调度 + 模板格式化（`![{{filename}}]({{url}})` 等）+ 上传记录持久化。
  - `GitHubUploadProvider.swift`：GitHub Contents API (`PUT /repos/{owner}/{repo}/contents/{path}`) + Keychain PAT 存储 + 可选 jsDelivr / 自定义域名拼接。
  - `CustomWebhookUploadProvider.swift`：支持 `multipart/form-data` 上传与自定义 Header（如 `Authorization: Bearer ...`），通过轻量 JSON key-path（如 `data.url`）解析返回链接。
  - `S3UploadService.swift`：内置 Cloudflare R2 端点快捷填充（`https://<account_id>.r2.cloudflarestorage.com`、`region = "auto"`）。
- **`Sources/UI/Preferences/PreferencesWindowController.swift` & `UploadsWindowController.swift`**：
  - Save & Export Tab 的上传区块升级为多通道选择器 + 复制模板预览 + 一键「测试连接」。

#### 3) 测试验收
- `Tests/JiestTests/System/CloudUploadProvidersTests.swift`：注入 Mock `S3HTTPTransport` / URLProtocol 测试 GitHub API 请求体、Webhook JSONPath 提取、模板渲染与旧版 `S3UploadConfig` 无损迁移。

---

### M4-1：`#8` 轻量动态录屏（GIF / MP4 + 光标高亮 + 按键气泡）

#### 1) Core 契约变更
- `Sources/Core/Models/RecordingModels.swift`（新建）：
  - `RecordingFormat: String, Sendable, Codable`（`.mp4`, `.gif`）
  - `RecordingConfig: Sendable, Codable, Equatable`（`format`, `fps: Int` [15/24/30/60], `captureAudio: Bool`, `highlightClicks: Bool`, `showKeystrokes: Bool`, `maxDurationSeconds: Int`）
  - `RecordingState: Sendable, Equatable`（`.idle`, `.selectingRegion`, `.recording(elapsedSeconds:frameCount:)`, `.encoding(progress:)`, `.completed(URL)`, `.failed(String)`）
- `Sources/Core/Models/CaptureModels.swift` / `PreferencesModels.swift`：`HotkeyAction` 新增 `.recordArea`，`CaptureStackItem` 扩展支持视频/GIF 文件条目。
- `Sources/Core/Protocols/CaptureProtocols.swift` 新增 `ScreenRecordingServicing`。

#### 2) 模块实现
- **`Sources/Capture/ScreenRecordingService.swift`（新建）**：
  - 复用 `AreaCaptureOverlayCoordinator` 选区逻辑 + `ScreenCaptureBackend` 的 `SCContentFilter` / `SCStream`。
  - **MP4 管线**：`AVAssetWriter` + `AVAssetWriterInput`（HEVC/H.264 硬件编码，`AVVideoExpectedSourceFrameRateKey`）+ 可选系统音频 `capturesAudio = true`。
  - **GIF 管线**：抽帧（默认 15fps）+ `CGImageDestination` 流式写入（配合尺寸缩放上限控制文件体积）。
  - **光标点击波纹与按键气泡**：录制期间在选区外框叠加轻量非激活透明覆盖层（或通过 `CIFilter` 实时合成到视频帧），监听 `NSEvent.addGlobalMonitorForEvents`（仅需 Accessibility 权限）渲染点击扩散圈与底部按键胶囊（如 `⌘ S`）。
- **`Sources/UI/Recording/RecordingControlHUD.swift`（新建）**：
  - 浮动控制胶囊：计时器、暂停/继续、停止、取消、麦克风/按键显示开关；停止后直接弹出 QuickPreview 或推入 `CaptureStack` 拖拽到 Slack/浏览器。

#### 3) 测试验收
- `Tests/JiestTests/Capture/ScreenRecordingServiceTests.swift`：使用合成 `CMSampleBuffer` 帧流验证 `AVAssetWriter` MP4 与 GIF 编码输出有效性、时长/帧率控制及取消清理。

---

### M4-2：`#9` 多图拼贴 / 左右 Diff 对比画布 & 教程级标注件

#### 1) Core 契约变更
- `Sources/Core/Models/AnnotationModels.swift`：
  - `ToolType` 新增 `.callout`（带引线说明气泡）、`.keycap`（键盘键帽贴纸）。
  - `AnnotationKind` 新增：
    - `case callout(anchor: CGPoint, boxRect: CGRect, text: String, tailStyle: CalloutTailStyle)`
    - `case keycap(position: CGPoint, keys: [String], theme: KeycapTheme)`（如 `["⌘", "⇧", "4"]`，支持暗色/亮色机械键帽风格）
- `Sources/Core/Models/DocumentModels.swift`：
  - `BackdropConfig` 新增 `frameStyle: BackdropFrameStyle`（`.none`, `.macOSWindow(title:)`, `.browserBar(url:)`, `.subtle3DTilt(pitch:yaw:)`）。
  - 新增 `CollageLayout: String, Sendable, Codable`（`.horizontal`, `.vertical`, `.grid(columns:)`, `.splitDiff(splitRatio: CGFloat)`）。

#### 2) 模块实现
- **教程级标注件（`Sources/Canvas/AnnotationRenderer.swift` & `InteractiveCanvasView.swift`）**：
  - `callout`：绘制圆角卡片 + 贝塞尔平滑引线尾尖，支持独立拖拽锚点与文本框，双点击编辑文字。
  - `keycap`：按物理键帽微立体高光/底部阴影绘制胶囊序列，支持按真实快捷键直接录入键帽内容（复用 `ShortcutCaptureNSView` 逻辑）。
- **Mockup 外框与 3D 轻透视（`Sources/Canvas/BackdropRenderer.swift`）**：
  - 绘制原生风格红黄绿三色交通灯窗口标题栏 / 极简浏览器地址栏；使用 `CIPerspectiveTransform` 实现克制的 3D 倾斜透视与动态投影。
- **多图拼贴与左右 Diff 画布（`Sources/Canvas/CollageCompositor.swift` 新建 + `Sources/UI/CaptureStack/CaptureStackWindowManager.swift`）**：
  - 在 `CaptureStack` 浮窗底部新增「合并为拼图 / 对比图」按钮：一键将暂存堆叠中的 2+ 张截图按横向、纵向、网格或 **Before/After 分割线对比模式** 合成新的 `ScreenshotDocument` 并直接打开编辑器继续标注。

#### 3) 测试验收
- `Tests/JiestTests/Canvas/CollageAndTutorialAnnotationsTests.swift`：验证 Callout/Keycap 命中测试与边界框计算、3D 透视与 Mockup 渲染不越界、以及 2–4 张图拼贴/Diff 合成输出尺寸准确。

---

## 4. 并行开发与文件所有权分工（Swarm 执行指南）

每个里程碑严格按 **Phase A（契约）→ Phase B（四路并行）→ Phase C（集成验证）** 推进：

1. **Phase A — `architect`（独占 `Sources/Core/`、`project.yml`、`Resources/`）**
   - 一次性提交当前里程碑的全部 Model、Protocol（带默认实现）与三语 i18n Key。
   - 门禁：`./scripts/build.sh build` 必须先在仅改动 `Core` 的状态下全绿。
2. **Phase B — 四路零冲突并行**
   - `capture-eng`：独占 `Sources/Capture/` + `Tests/JiestTests/Capture/`（负责 M2 `#5`、M4 `#8`）
   - `canvas-eng`：独占 `Sources/Canvas/` + `Tests/JiestTests/Canvas/`（负责 M1 `#2`、M4 `#9`）
   - `tools-eng`：独占 `Sources/Tools/` + `Tests/JiestTests/Tools/`（负责 M1 `#1`、`#2` 编码、M2 `#6`）
   - `ui-sys-eng`：独占 `Sources/UI/`、`Sources/System/`、`Sources/CLI/` + 对应测试（负责 M1 `#3`/`#4`、M3 `#7`/`#10` 及各功能 UI 入口）
3. **Phase C — `verifier`（只读审计 + 全量回归）**
   - 运行 `./scripts/build.sh test`，检查 Swift 6 并发警告为 0、三语 Key 完整率 100%、以及内存/长图性能回归。

---

## 5. 关键风险与规避策略

| 风险项 | 影响 | 规避措施 |
|---|---|---|
| **AXUIElement 查询阻塞主线程** | 鼠标在无响应 App 上移动卡顿 | 后台串行队列 + 16ms 节流 + 50ms 超时熔断，异常自动降级普通框选 |
| **SQLite FTS5 并发写入锁竞争** | 连续快速截屏时数据库报 `SQLITE_BUSY` | 开启 `WAL` 模式 + `busy_timeout = 3000` + 单一 Swift `actor` 串行化写入 |
| **P3 色域迁移引发旧单测像素断言偏移** | 既有 `CanvasRendererTests` 精确 RGB 值波动 | 单测显式构造带明确 `sRGB` 的测试图，同时新增独立 P3 保真用例 |
| **录屏 GIF 体积爆炸 / 内存峰值** | 长时间录屏导致 OOM | 默认上限 15fps + 最大边长 1440px 自动缩放 + 流式写入磁盘临时文件 |
| **CLI 与主 App 通信权限与多实例冲突** | CLI 调起失败或跨用户泄露 | 使用 `~/Library/Caches/com.jiest.app/ipc.sock`（权限 `0600`），主 App 未启动时自动通过 `open -g -a Jiest` 拉起并等待就绪 |
