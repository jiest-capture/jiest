# Jiest

**Jiest** 是一款基于 **Swift 6**（`SWIFT_STRICT_CONCURRENCY = complete`）与 **AppKit + SwiftUI** 混合架构构建的 macOS 原生截图、屏幕测量取色、无损矢量标注、背景美化与多图暂存工作流工具，面向 **macOS 14.0+**，所有图像处理与视觉识别均 **100% 在本地离线完成**。

## 核心亮点

- **全场景原生截图**：基于 `ScreenCaptureKit` 实现全屏、增强冻结区域、活动/任意窗口（4 种背景风格）、延时倒计时、自动/手动双向滚动长图（最高 `20,000 px`）及画布追加截图。
- **堆栈暂存与跨应用/浏览器批量上传**：开启暂存模式后可连续多张截图不中断，完成后通过左上角悬浮窗一键整窗拖入微信、飞书、钉钉、Slack、Finder 等原生应用，或智能注入 Safari / Chrome / Edge / Arc 等网页单文件与多文件上传框。
- **无损矢量画布与背景美化**：支持非破坏性裁剪、90° 旋转（标注保持矢量可编辑）、6,000 pt 自动外扩画布、Colormix 网格/线性/径向渐变与壁纸背景美化、10 种画幅比例与智能自动裁边。
- **13 种专业工具 + 5 种隐私遮挡**：涵盖贝塞尔弧线/手绘箭头、图形、内联文本、荧光笔、序号标记、放大镜、像素标尺、图像叠加与 Compare GIF 对比动图；支持高斯模糊、高清像素马赛克、智能内容擦除及 OCR 文字精准打码/擦除。
- **离线 Vision OCR 与色彩无障碍检查**：内置 Apple Vision 多语言文字与二维码识别，提供 7 种色值拷贝格式（含 `OKLCH` 与 `SwiftUI`）及 **WCAG 2.1 / APCA (`Lc`)** 对比度实时校验。
- **系统深度集成**：支持 12 项全局热键与 macOS 系统截图热键（`⇧⌘3` / `⇧⌘4` / `⇧⌘5`）一键冲突接管与恢复、无限置顶贴图、S3 兼容云端上传（Keychain 存密）、简/繁/英三语实时无重启切换及 `jiest://` URL Scheme 自动化接口。

---

## 功能详解

### 1. 屏幕截取与测量（`Sources/Capture/`）

- **全屏截图（Fullscreen）**：自动捕获当前鼠标光标所在显示器的原生 Retina 分辨率画面。
- **区域截图（Area Capture）**：
  - **增强冻结模式（Advanced）**：按下快捷键瞬间冻结屏幕画面，支持 `L` 切换放大镜、`Z` 开启 10× 像素级放大、`Cmd` 慢速微调游标、`WASD` / 方向键 `1 px`（配合 `Shift` 为 `10 px`）移动与缩放选区、`Shift` 锁定 1:1 正方形、`Space` 切换窗口点选、`Esc` 取消。
  - **经典实时模式（Legacy）**：实时动态桌面框选。
- **窗口截图（Active / Any Window）**：支持一键截取当前活动窗口或交互式点选任意窗口，提供 **透明背景**、**桌面壁纸合成**、**自定义纯色背景**（默认 `#C4C6C8`）与 **裁剪窗口阴影** 4 种背景样式。
- **重复上次区域（Repeat Last Area）** 与 **追加截图（Add Capture / Append）**：支持复用上一次区域坐标快速重拍，或将新截取画面直接作为图层叠加到当前编辑器画布中。
- **延时截图（Delayed Capture）**：提供 `3s` / `5s` / `10s` 快捷预设及 `1–60s` 自定义无干扰倒计时胶囊悬浮提示。
- **双向滚动长截图（Scrolling Capture）**：支持向下滚动与反向（向上）滚动，提供 **自动滚动**（0–3 共 4 档速度）与 **手动滚动**（无需辅助功能权限）双模式；内置吸顶/吸底固定栏自动检测剥离与亚像素行特征拼接算法，单张长图最高可达 `20,000 px`。
- **屏幕实用工具**：独立悬浮 **屏幕取色放大镜** 与支持自动边缘检测吸附的 **屏幕像素标尺**（支持 `PX` / `PT` 切换）。

### 2. 堆栈暂存模式与网页批量拖拽桥接（`Sources/UI/CaptureStack/`、`Sources/System/`）

- **连续无打断采集**：通过全局快捷键或菜单开启 **堆栈暂存模式（Capture Stack）** 后，所有新截取的画面（区域、全屏、窗口、滚动、延时等）自动推入暂存栈，无需每拍一张就停下处理。
- **单张回溯编辑与批量保存**：提交暂存栈后，左上角悬浮窗口可随时双击任意缩略图进入编辑器标注美化（修改实时同步回栈内版本），或一键批量导出至指定目录。
- **整窗拖拽智能投递**：
  - **原生桌面应用直通**：直接将暂存栈拖入微信、飞书、钉钉、QQ、Slack、Telegram、Discord、备忘录或 Finder，自动通过原生多文件 `NSURL` 粘贴板一次性投递全部截图。
  - **Web 浏览器智能上传桥接**：支持 Safari、Chrome、Edge、Arc、Brave、Chromium、Vivaldi、Opera 等主流浏览器，自动识别网页中的 `<input type="file">` 与自定义 `<div ondrop>` 上传组件——多文件控件一次性批量注入；仅支持单文件的上传框自动排队逐张上传（实时监听 `fetch` / `XMLHttpRequest` / `FileReader` 与 DOM 上传进度，前一张完成后自动注入下一张）。

### 3. 无损画布与背景美化（`Sources/Canvas/`）

- **画布几何与变换**：非破坏性 **裁剪 / 重置裁剪**、**顺/逆时针 90° 旋转**（所有矢量标注同步变换且继续可编辑）、标注超出边界时 **自动外扩画布**（单方向最高 `6,000 pt`）、多倍率预设（`25%` / `33%` / `50%` / `1×` / `2×` / `4×`）与自定义像素尺寸缩放、一键栅格化（`Cmd+Shift+R`）、多步撤销/重做、对象智能对齐吸附、高倍率像素网格（≥400% 缩放自动显示）及选区左上/右下角快速变焦（`Q` / `W`）。
- **背景美化（Backdrop Beautifier）**：
  - **3 种背景模式**：纯色（Solid）、Colormix 多彩渐变（Mesh 网格渐变 / 垂直 / 对角 / 径向 + 一键反转与随机种子）、内置精选壁纸或自定义本地图片（支持 `0–7` 级高斯模糊）。
  - **5 项几何控制滑杆**：外边距（`Padding`）、立体阴影（`Shadow`）、内衬边（`Inset`）、外圆角（`Outer Radius`）、截图内圆角（`Inner Radius`）。
  - **10 种画幅比例与智能裁边**：内置 `Auto`、`1:1`、`4:3`、`3:2`、`16:10`、`16:9`、`Twitter`、`Facebook`、`Open Graph`、`App Store` 比例预设，以及非破坏性纯色边缘自动裁剪（Auto-Crop）。

### 4. 标注、隐私遮挡、OCR 与色彩工具（`Sources/Tools/`）

- **13 种交互标注工具**（支持统一不透明度无接缝混合、自定义线宽 `1–32 pt`、自定义字号 `10–96 pt`）：
  - **箭头（Arrow）**：实心锥形 / 线条 / 双头箭头、可拖拽二阶贝塞尔弧线控制点、手绘涂鸦风格（`Cmd+R` 随机刷新抖动纹理）。
  - **直线（Line）**：实线与虚线切换。
  - **矩形（Rectangle）与椭圆（Oval）**：透明边框、半透明填充、实心填充 3 种模式及圆角/手绘支持。
  - **文本（Text）**：画布内联直接输入、左/中/右对齐、透明/半透明/实心胶囊底色。
  - **自由画笔（Freehand）与荧光笔（Highlighter）**：平滑样条曲线、单击绘制圆点、手绘图形自动规整为矩形或椭圆。
  - **序号标记（Counter）**：点击自动递增编号，支持旋转指示尖角与自定义单字符标签。
  - **放大镜（Magnifier）**：支持原位放大或拖拽偏移引出框（`1.5×–4.0×`）。
  - **像素标尺（Ruler）**：实时测量像素/点距离，按 `Cmd+Enter` 可直接转换为双头尺寸标注箭头。
  - **图像叠加（Image Overlay）**：支持叠加外部或追加截图、开启 50% 半透明像素级叠图比对，并可一键导出闪烁对比的 **Compare GIF** 动画。
- **5 种隐私打码与智能擦除（Conceal）**：
  - **高斯模糊（Blur）**、**像素块马赛克（Mosaic，`4–48 px` 粒度可调）**、**OCR 仅模糊文字（Blur Text）**、**内容感知智能擦除（Erase）**、**OCR 仅擦除文字（Erase Text）**；均支持矩形/椭圆区域及数字键 `1`–`9` 快捷调整强度。
- **聚光灯（Spotlight）**：支持矩形/椭圆多选区联合高亮挖空（选区交叠不会重复压暗），数字键 `1`–`9` 调节背景压暗程度（10%–90%）。
- **离线 OCR 与二维码识别**：基于设备端 Apple Vision 框架识别多语言文本与二维码，支持自动合并换行符与二维码 URL 通知快捷打开。
- **色彩取样与对比度检查器**：在编辑器内按 `Tab` 复制悬停像素颜色、`Shift+Tab` 提取周围 20 px 内最深文字颜色、`C` 复制当前选区平均色；支持 `HEX`、`HEX (无 #)`、`RGB`、`RGBA`、`HSL`、`OKLCH`、`SwiftUI` 格式，并支持 **WCAG 2.1** 与 **APCA (`Lc`)** 对比度标准切换。

### 5. 窗口工作流、导出格式与系统集成（`Sources/UI/`、`Sources/System/`）

- **菜单栏与截图库（Library Popover）**：左键呼出完整带实时快捷键提示的操作菜单，右键呼出截图历史库（支持关键词搜索、文件列表 / 小 / 中 / 大网格视图切换及直接拖拽导出）。
- **快速预览（Quick Preview）与无限置顶贴图（Pinned Windows）**：截图后可弹出快捷缩略预览卡片，或将任意截图钉在屏幕最顶层（支持滚轮无级缩放、`50% / 100% / 200%` 快捷倍率、半透明对照模式及拖出为文件）。
- **导出、分享与 S3 云端图床**：
  - 支持 `Auto (PNG/JPEG)` 智能格式选择、`PNG`、`JPEG`、`WebP`（内置 RFC 9649 无损编码器）、`HEIC` 导出及 Retina `1×` 自动降采样选项。
  - 支持复制图片（PNG + TIFF 双格式）、复制 `data:image/...;base64,...` Data URI、保存/另存为、`NSFilePromiseProvider` 拖拽导出、打印、macOS 系统分享面板。
  - 内置 **S3 兼容对象存储上传**（AWS S3 / Cloudflare R2 / MinIO / 阿里云 OSS 等），采用 **AWS Signature V4** 签名，Secret Key 仅保存在 macOS **Keychain** 钥匙串中，上传成功后自动复制公开链接并记录上传历史。
- **自定义文件名模板**：兼容标准 `strftime` 时间占位符，并扩展 `%Q`（季度 `Q1`–`Q4`）、`%n`（来源应用名，无来源时为 `Screen`）、`%t`（Unix 秒级时间戳）、`%w`（宽度，px）、`%h`（高度，px）令牌。
- **全局快捷键冲突检测与一键接管**：实时检测内部快捷键、第三方应用（如 CleanShot X、Snipaste、Raycast 等）及 macOS 系统截图快捷键冲突；支持一键关闭系统默认 `⇧⌘3` / `⇧⌘4` / `⇧⌘5` 并绑定给 Jiest，且随时可一键恢复系统原设置。
- **多语言与主题外观**：内置 **简体中文**、**繁體中文**、**English** 三套完整本地化资源，切换后所有打开窗口与菜单栏即时刷新生效；支持跟随系统 / 浅色 / 深色外观主题与开机自启（`SMAppService`）。

---

## 环境要求与构建运行

### 环境依赖

- **操作系统**：macOS 14.0（Sonoma）或更高版本
- **开发工具**：Xcode 16.0+（Swift 6 工具链）
- **工程生成**：[XcodeGen](https://github.com/yonaskolb/XcodeGen)（可通过 `brew install xcodegen` 安装）
- **代码签名**：默认配置为本地 Ad-hoc 签名（`CODE_SIGN_IDENTITY="-"`），无需配置 Apple Developer 付费团队证书即可直接编译运行。

### 编译、测试与启动

推荐使用项目内置构建脚本 `scripts/build.sh`：

```bash
# 生成 Jiest.xcodeproj 并编译 Debug 版本
./scripts/build.sh build

# 运行完整 XCTest 单元测试套件
./scripts/build.sh test

# 一键编译并运行全部单元测试
./scripts/build.sh all

# 编译 Release 优化版本
CONFIGURATION=Release ./scripts/build.sh build

# 清理 .build/DerivedData 构建缓存
./scripts/build.sh clean
```

也可以直接使用 `xcodegen` 与 `xcodebuild` 命令：

```bash
xcodegen generate
xcodebuild -project Jiest.xcodeproj -scheme Jiest -configuration Debug build
xcodebuild -project Jiest.xcodeproj -scheme Jiest -configuration Debug test
```

启动编译完成的应用程序：

```bash
open .build/DerivedData/Build/Products/Debug/Jiest.app
```

### macOS 系统权限说明

首次使用相关功能时，Jiest 会提供权限状态引导窗口，所有处理均在本地完成：

1. **录屏与系统录音（Screen Recording）**：*系统设置 → 隐私与安全性 → 录屏与系统录音*，用于屏幕、窗口、区域、滚动截图及屏幕取色/标尺功能。
2. **辅助功能（Accessibility，可选）**：*系统设置 → 隐私与安全性 → 辅助功能*，用于自动滚动长截图事件合成与网页视口坐标辅助定位（手动滚动模式无需此权限）。
3. **自动化（Automation / Apple Events，可选）**：仅在将多张暂存栈截图拖入浏览器单文件上传框时用于执行标签页 DOM 队列协调（若浏览器未开启“允许来自 Apple 事件的 JavaScript”，会自动降级为原生系统文件拖放）。

---

## 快捷键速查

### 区域截图交互快捷键（增强冻结模式）

| 按键 | 功能 |
|---|---|
| `鼠标拖拽` / `单击` | 框选截图区域 |
| `Space` | 在“框选区域”与“点选窗口”之间切换 |
| `Shift`（拖拽时按住） | 锁定 `1:1` 正方形选区比例 |
| `Cmd`（移动时按住） | 精细慢速游标模式，便于像素级对齐 |
| `方向键` / `W` `A` `S` `D` | 以 `1 px` 步长微调选区位置（按住 `Shift` 为 `10 px`） |
| `L` | 显示 / 隐藏光标放大镜（Loupe） |
| `Z` | 切换 `10×` 像素级放大视图 |
| `Esc` | 取消本次截图 |

### 编辑器快捷键

| 分类 | 快捷键 | 功能说明 |
|---|---|---|
| **标注工具** | `A` / `L` / `R` / `O` / `T` | 箭头 / 直线 / 矩形 / 椭圆 / 文本 |
| **绘制与遮挡** | `D` / `H` / `B` / `S` / `C` / `M` | 自由画笔 / 荧光笔 / 打码与智能擦除 / 聚光灯 / 序号标记 / 放大镜 |
| **测量标尺** | 按住 `1`、`2` 或方向键 · `P` · `Cmd+Enter` | 实时屏幕像素标尺（单击印制到画布） · 切换 `PX`/`PT` · 将标尺转为双头箭头 |
| **色彩取样** | `Tab` · `Shift+Tab` · `C`（有选区时） | 复制悬停像素色值 · 复制 20 px 内最深文字色 · 复制选区平均色 |
| **画布与裁剪** | `Enter` · `方向键` / `Shift+方向键` · `Cmd+方向键` | 裁剪至选区 · 移动对象 `1 px` / `10 px` · 调整选区大小 `1 px` / `10 px` |
| **视图缩放** | `Cmd+1` · `Cmd+0` · `Cmd+2` · `Cmd++`/`-` · `Q` / `W` | 适应窗口 · `100%` 实际大小 · 缩放到选区 · 放大/缩小 · 聚焦选区左上角/右下角 |
| **图像变换** | `Cmd+Shift+]` / `[` · `Cmd+Shift+R` · `Cmd+R` | 顺时针 / 逆时针旋转 90° · 栅格化图层 · 随机刷新手绘线条种子 |
| **强度快捷调节** | 数字键 `1`–`9`（选中打码或聚光灯时） | 快速设置模糊/打码强度或聚光灯背景暗度（10%–90%） |
| **导出与会话** | `Cmd+C` · `Opt+Cmd+C` · `Cmd+S` · `Cmd+Shift+S` · `Cmd+P` · `Cmd+E` · `Cmd+[` / `]` | 复制图像 · 复制 Base64 · 保存 · 另存为 · 置顶贴图 · S3 上传 · 上一张 / 下一张历史会话 |

---

## `jiest://` URL Scheme 自动化接口

出于安全考虑，深层链接默认关闭。使用前请先前往 **偏好设置 → 高级 → URL Scheme API** 开启 **启用 `jiest://` 深层链接**，即可在 Raycast、Alfred、Apple 快捷指令（Shortcuts）或 Shell 脚本中调用：

### 支持的命令路由

- **窗口与界面**
  - `jiest://show` — 激活并前置 Jiest 编辑器主窗口
  - `jiest://settings` — 打开偏好设置（可选参数 `?tab=general|saveAndExport|hotkeys|advanced`）
  - `jiest://uploads` — 打开 S3 云端上传历史记录窗口
- **截图动作（`/grab/...`）**
  - `jiest://grab/fullscreen` — 全屏截图
  - `jiest://grab/area` — 区域截图
  - `jiest://grab/repeat` — 重复上次区域截图
  - `jiest://grab/window`（或 `/window/active`、`/window/any`） — 截取当前活动窗口或任意窗口
  - `jiest://grab/scrolling`（或 `/scrolling/down`、`/scrolling/reverse`、`/scrolling/up`） — 向下或向上滚动长截图
  - `jiest://grab/delayed` 或 `jiest://grab/delayed=5` — 按默认秒数或指定秒数（`1–60`）延时截图
  - `jiest://grab/append` — 截取区域并追加叠加到当前编辑器文档
- **截图后动作链（`?then=...`）**
  - 所有 `/grab/...` 路由均支持通过 `?then=` 串联一个或多个后续动作：`copy`、`save`、`edit`、`pin`、`thumbnail`、`upload`
  - 示例：`open "jiest://grab/fullscreen?then=copy,save,pin"`
- **识别、导入与配置切换**
  - `jiest://ocr` — 启动区域框选并立即执行文字 / 二维码识别
  - `jiest://load/clipboard` — 从系统剪贴板加载图像到编辑器
  - `jiest://load/file?path=/abs/path/to/image.png` — 打开指定本地图像文件（省略 `path` 时弹出文件选择面板）
  - `jiest://settings/scrolling/manual/enable` 与 `jiest://settings/scrolling/manual/disable` — 开启或关闭手动滚动长截图模式

---

## 目录结构

```text
.
├── Config/
│   ├── Info.plist                 # 应用元数据、权限用途说明与 jiest:// URL Scheme 注册
│   └── Jiest.entitlements         # 应用权限配置（Apple Events 自动化支持等）
├── Resources/
│   ├── Assets.xcassets/           # 应用图标与全局强调色资产
│   ├── en.lproj/                  # English 本地化词条与 InfoPlist.strings
│   ├── zh-Hans.lproj/             # 简体中文本地化词条与 InfoPlist.strings
│   └── zh-Hant.lproj/             # 繁體中文本地化词条与 InfoPlist.strings
├── Sources/
│   ├── App/                       # 应用入口（main.swift、AppDelegate、依赖组装 AppBootstrap）
│   ├── Core/                      # 跨模块领域模型、协议契约、偏好存储、本地化引擎 L10n 与日志
│   ├── Capture/                   # ScreenCaptureKit 采集后端、区域/窗口/延时/滚动拼接与屏幕标尺取色
│   ├── Canvas/                    # 无损矢量文档会话、交互画布视图、标注渲染器与背景美化渲染器
│   ├── Tools/                     # CoreImage 模糊/马赛克、智能擦除引擎、Vision OCR、WebP 无损编码
│   ├── System/                    # Carbon 全局热键与冲突接管、剪贴板/文件导出、S3 上传、浏览器拖拽桥接、URL 路由
│   └── UI/                        # 编辑器窗口、菜单栏与截图库、置顶贴图、堆栈暂存悬浮窗、4 标签页偏好设置
├── Tests/
│   └── JiestTests/                # 按 Core / Capture / Canvas / Tools / System / UI 划分的完整单元测试套件
├── docs/
│   ├── ARCHITECTURE.md            # 模块分层架构、协议边界与并发设计说明
│   ├── I18N_KEYS.md               # 多语言本地化机制与键值规范参考
│   └── SPEC.md                    # 完整功能规格与验收清单
├── scripts/
│   └── build.sh                   # XcodeGen 生成与 xcodebuild 构建/测试自动化脚本
└── project.yml                    # XcodeGen 工程声明文件
```

## 相关文档

- [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) — 模块化架构设计、协议契约、Swift 6 并发隔离约定与构建指南
- [`docs/SPEC.md`](docs/SPEC.md) — 功能规格明细与测试验收矩阵
- [`docs/I18N_KEYS.md`](docs/I18N_KEYS.md) — `L10n` 动态多语言切换架构与词条键值索引
