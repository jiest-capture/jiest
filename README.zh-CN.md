[English](README.md) | **简体中文**

# Jiest

![Jiest-logo.png](https://avatars.githubusercontent.com/u/368960197)

**Jiest** 是一款基于 **Swift 6**（`SWIFT_STRICT_CONCURRENCY = complete`）与 **AppKit + SwiftUI** 混合架构构建的 macOS 原生截图、录屏、屏幕测量取色、无损矢量标注、背景美化与本地视觉索引工作流工具，面向 **macOS 14.0+**，所有图像处理与视觉识别均 **100% 在本地离线完成**。

---

## 核心亮点

- **全场景原生截图与录屏**：基于 `ScreenCaptureKit` 实现全屏、增强冻结区域、活动/任意窗口（4 种背景风格）、延时倒计时、双向滚动长图（最高 `20,000 px`）、画布追加截图及屏幕录制（含悬浮控制 HUD）。
- **堆栈暂存与跨应用/浏览器批量上传**：开启暂存模式后可连续多张截图不中断，通过左上角悬浮窗一键整窗拖入微信、飞书、钉钉、Slack、Finder 等原生应用，或智能注入 Safari / Chrome / Edge / Arc 等网页单文件与多文件上传框。
- **无损矢量画布与背景美化**：支持非破坏性裁剪、90° 旋转（标注保持矢量可编辑）、6,000 pt 自动外扩画布、Colormix 网格/线性/径向渐变与壁纸背景美化、10 种画幅比例与智能自动裁边。
- **专业标注与智能隐私脱敏**：涵盖贝塞尔弧线/手绘箭头、图形、内联文本、荧光笔、序号标记、放大镜、像素标尺、聚光灯、图像叠加与 Compare GIF 对比动图；支持高斯模糊、高清像素马赛克、智能内容擦除、OCR 文字精准打码及全流程私钥/API Key/个人敏感实体自动脱敏。
- **本地视觉检索与 Spotlight 集成**：基于 SQLite 截图库、设备端 Vision OCR、语义视觉索引与 Core Spotlight，支持按文字、应用来源或视觉语义瞬时检索历史截图。
- **离线 OCR、翻译与色彩无障碍**：内置 Apple Vision 多语言文字/二维码识别、选区即时翻译，提供 7 种色值拷贝格式（含 `OKLCH` 与 `SwiftUI`）及 **WCAG 2.1 / APCA (`Lc`)** 对比度实时校验。
- **系统深度集成**：支持全局热键与 macOS 系统截图热键（`⇧⌘3` / `⇧⌘4` / `⇧⌘5`）一键冲突接管与恢复、无限置顶贴图、S3 兼容存储与自定义 Webhook 上传（Keychain 存密）、App Intents 快捷指令、配置导入/导出、简/繁/英三语无重启切换及 `jiest://` URL Scheme 自动化。

---

## 功能详解

### 1. 屏幕截取、录屏与测量（`Sources/Capture/`）

- **全屏与区域截图**：支持增强冻结模式（`L` 切换放大镜、`Z` 开启 10× 像素级放大、`Cmd` 慢速微调、`WASD`/方向键 `1 px` 或配合 `Shift` `10 px` 微调、`Space` 切换窗口点选）与经典实时模式。
- **窗口与区域合成**：支持活动/任意窗口截图（透明、桌面壁纸、纯色、裁剪阴影 4 种背景）及区域标注合成（`AreaMarkupCompositor`）。
- **双向滚动与延时截图**：支持向下/向上滚动长图（自动 4 档速度 / 手动无权限模式，亚像素拼接最高 `20,000 px`）及 `3s` / `5s` / `10s` 或自定义 `1–60s` 延时倒计时。
- **屏幕录制与屏幕工具**：内置录屏控制 HUD、独立悬浮取色放大镜与支持边缘吸附的像素标尺（`PX` / `PT`）。

### 2. 无损画布、工具与本地 AI 处理（`Sources/Canvas/`、`Sources/Tools/`）

- **矢量画布与命令面板**：非破坏性裁剪与旋转、命令面板快速检索操作（`EditorCommandSurfaces`）、矢量 PDF 导出与 Compare GIF 对比动图生成。
- **智能工具与脱敏**：智能内容擦除（`SmartEraseEngine`）、主体抠图（`SubjectLiftEngine`）、选区翻译（`SelectionTranslator`）与多规则敏感实体识别（`SensitiveEntityScanner`：API Key、JWT、私钥块、邮箱、手机号、身份证、银行卡、IP、人脸等）。
- 在 **设置 → 隐私与打码 → 智能隐私脱敏** 打开 **启用本地 Rust Presidio 引擎**，再按类别选择要遮盖的信息。此开关默认关闭，适用于编辑器、快速预览和自动打码。需要自动执行时，另开 **截图后自动打码**。见[识别范围](Rust/presidio-kernel/README.md)。
- **中文 AI 识别** 默认关闭，姓名、公司及机构、地址可单独启用。推理在本机执行，空闲 60 秒后释放模型。Release 默认不含受限权重。详见[研究版构建与实测](docs/hanlp-benchmark.md)。
- **色彩与无障碍**：编辑器内 `Tab` 复制悬停像素色、`Shift+Tab` 提取周围最深文字色、`C` 复制选区平均色，实时显示 **WCAG 2.1 / APCA (`Lc`)** 对比度。

### 3. 本地库索引、云端上传与系统自动化（`Sources/System/`、`Sources/UI/`）

- **SQLite 截图库与双引擎检索**：结合 `LibrarySQLiteStore`、`SemanticVisualIndexer`、`CoreSpotlightIndexer` 与 `OCRRedactionGateway`（建立索引前自动对敏感信息脱敏，并可排除密码管理器等指定应用）。
- **云端上传路由**：支持 S3 兼容对象存储（AWS S3 / Cloudflare R2 / MinIO / 阿里云 OSS，AWS SigV4 签名，Secret Key 存放在 macOS Keychain）与自定义 Webhook 上传。
- **偏好设置搜索与迁移**：支持设置项关键词直达搜索（`PreferencesSearch`）及配置导出/导入（`PreferencesPortability`）。
- **App Intents 与 `jiest://` 深层链接**：支持系统快捷指令调用与 `jiest://grab/...?then=copy,save,pin,upload` 自动化工作流（需在 *偏好设置 → 高级* 中手动开启）。

---

## 环境要求与构建运行

### 环境依赖

- **操作系统**：macOS 14.0（Sonoma）或更高版本
- **开发工具**：Xcode 16.0+（Swift 6 工具链）
- 编译需要 [Rust](https://rustup.rs/) 1.88+ 和 Cargo。Xcode 自动构建静态库，应用运行时无需安装 Rust。
- **工程生成**：[XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`）
- **代码签名**：默认配置为本地 Ad-hoc 签名（`CODE_SIGN_IDENTITY="-"`），无需 Apple Developer 付费账号即可直接编译运行。

### 编译与测试

```bash
# 构建双架构 Release 或 DMG 时安装两个目标
rustup target add aarch64-apple-darwin x86_64-apple-darwin

# 单独测试本地识别内核
cargo test --locked --manifest-path Rust/presidio-kernel/Cargo.toml

# 生成 Jiest.xcodeproj 并编译 Debug 版本
./scripts/build.sh build

# 后台运行 XCTest，使用独立剪贴板，不注册全局快捷键
# 默认 TestOptimized (-O)，可指定 CONFIGURATION=Debug
./scripts/build.sh test

# 滚动截图基准，查找 JIEST_SCROLL_METRICS。使用独立测试构建和合成帧
./scripts/build.sh benchmark
CONFIGURATION=Release ./scripts/build.sh benchmark

# 一键编译并运行全部单元测试
./scripts/build.sh all

# 编译 Release 优化版本
CONFIGURATION=Release ./scripts/build.sh build

# 清理构建缓存
./scripts/build.sh clean
```

启动 Debug 构建产物：

```bash
open .build/DerivedData/Build/Products/Debug/Jiest.app
```

### 本地安装与 DMG 打包

```bash
# 签名并安装至 /Applications/Jiest.app（自动探测钥匙串证书，无则回退 ad-hoc）
./scripts/install.sh

# 输入一次 x.y.z 版本号，生成 arm64 和 x86_64 两个 Release 包，输出到 .build/dist/
./scripts/package-dmg.sh

# 通过 --version 或环境变量 DMG_VERSION 跳过交互
./scripts/package-dmg.sh --version 1.2.3

# 仅打包单个架构（arm64、x86_64/x64 或 universal）
./scripts/package-dmg.sh --arch x86_64

# 附带 Apple 公证（需预先配置 notarytool 钥匙串凭据）
./scripts/package-dmg.sh --notarize-profile <keychain-profile>
```

版本号仅对本次打包生效，主程序、Helper 和默认 DMG 文件名保持一致。`project.yml` 和通过 `--app` 指定的原应用保持不变。

### macOS 系统权限说明

1. **录屏与系统录音（Screen Recording）**：用于屏幕、窗口、区域、滚动截图、录屏及屏幕取色/标尺。
2. **辅助功能（Accessibility，可选）**：用于自动滚动长截图事件合成与网页视口坐标辅助定位（手动滚动无需此权限）。
3. **自动化（Automation / Apple Events，可选）**：用于将多张暂存栈截图拖入浏览器单文件上传框时执行标签页队列注入。

---

## `jiest://` URL Scheme 示例

- `jiest://show` — 激活编辑器主窗口
- `jiest://settings?tab=general|capture|recording|editor|saveAndExport|hotkeys|privacy|advanced` — 打开指定偏好设置标签页
- `jiest://grab/fullscreen?then=copy,save,pin` — 全屏截图并串联复制、保存、置顶动作
- `jiest://grab/area` · `jiest://grab/window` · `jiest://grab/scrolling` · `jiest://grab/delayed=5`
- `jiest://ocr` — 区域框选并执行离线文字/二维码识别
- `jiest://load/clipboard` · `jiest://load/file?path=/abs/path/to/image.png`

---

## 目录结构

```text
.
├── Config/                  # Info.plist、entitlements 权限配置
├── Resources/               # Assets.xcassets 与 en / zh-Hans / zh-Hant 本地化资源
├── Rust/presidio-kernel/    # 本地敏感信息识别、OCR 区域映射、C 接口与测试
├── Sources/
│   ├── App/                 # 应用入口（main.swift、AppDelegate、AppBootstrap）
│   ├── Core/                # 领域模型、协议契约、偏好存储、L10n 本地化与日志
│   ├── Capture/             # ScreenCaptureKit 采集、录屏、区域/窗口/滚动拼接、标尺取色
│   ├── Canvas/              # 无损矢量文档会话、交互画布、渲染器与矢量 PDF 导出
│   ├── Tools/               # 模糊/马赛克、智能擦除、主体抠图、Vision OCR、翻译、脱敏扫描
│   ├── System/              # 热键管理、SQLite 库、语义/Spotlight 索引、脱敏网关、云上传、URL 路由
│   └── UI/                  # 编辑器、菜单栏、暂存栈、置顶贴图、录屏 HUD 与偏好设置
├── Tests/JiestTests/        # 按模块划分的 XCTest 单元测试套件
├── docs/                    # ARCHITECTURE.md、SPEC.md、I18N_KEYS.md、UPGRADE_PLAN.md
├── scripts/                 # build.sh、install.sh、package-dmg.sh
├── website/                 # 项目静态展示页（HTML / CSS / JS / SVG）
└── project.yml              # XcodeGen 工程声明文件
```

## 相关文档

- [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) — 模块分层架构、协议契约与 Swift 6 并发隔离约定
- [`docs/SPEC.md`](docs/SPEC.md) — 功能规格明细与测试验收矩阵
- [`docs/I18N_KEYS.md`](docs/I18N_KEYS.md) — `L10n` 动态多语言切换架构与词条键值索引
- [`docs/UPGRADE_PLAN.md`](docs/UPGRADE_PLAN.md) — 架构演进与功能升级计划

## 开源协议

本项目基于 [MIT + NO CLAUDE License (MITNC-1.0)](LICENSE) 开源。
