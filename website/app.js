(() => {
  const I18N = {
    "zh-Hans": {
      "nav.features": "核心能力",
      "nav.stack": "堆栈投递",
      "nav.tools": "标注与 OCR",
      "nav.automation": "自动化",
      "nav.download": "获取构建",
      "hero.pill": "macOS 14.0+ · Swift 6 严苛并发 · 100% 本地离线处理",
      "hero.title.pre": "为 macOS 打造的极速",
      "hero.title.hl": "截图、标注与工作流引擎",
      "hero.subtitle": "基于 ScreenCaptureKit 与 Display P3 广色域无损画布，集滚动长图、堆栈暂存拖拽投递、智能隐私脱敏、离线 Vision OCR 与 S3 云端图床于一体。",
      "hero.cta.primary": "源码构建与安装",
      "hero.cta.secondary": "体验交互画布",
      "hero.meta.1": "ScreenCaptureKit 原生采集",
      "hero.meta.2": "零第三方依赖 · 隐私完全离线",
      "hero.meta.3": "简 / 繁 / 英三语实时切换",
      "editor.tool.redact": "智能脱敏",
      "editor.tool.anno": "矢量标注",
      "editor.tool.ruler": "像素标尺",
      "editor.tool.spotlight": "聚光灯",
      "editor.status.backdrop": "Colormix 背景：",
      "editor.status.hint": "点击顶部工具切换画布效果 · 无损矢量可复编辑",
      "specs.1.val": "20,000 px",
      "specs.1.lbl": "双向滚动长图拼接上限",
      "specs.2.val": "Display P3",
      "specs.2.lbl": "广色域 + Vector PDF 矢量导出",
      "specs.3.val": "13 + 5",
      "specs.3.lbl": "专业标注工具与隐私遮挡模式",
      "specs.4.val": "100%",
      "specs.4.lbl": "本地离线 Vision OCR 与抠图",
      "bento.eyebrow": "CORE ARCHITECTURE",
      "bento.title": "从捕获像素到分发成图，全链路原生重构",
      "bento.subtitle": "面向开发者、设计师与高频信息工作者的 macOS 原生效率工具，兼顾极致响应速度与工程级精度。",
      "card.capture.title": "全场景原生采集 & 20,000 px 滚动长图",
      "card.capture.desc": "ScreenCaptureKit 驱动全屏、增强冻结区域（L 放大镜 / Z 10× 像素放大 / WASD 1px 微调）、4 种背景窗口截图、1–60s 无干扰倒计时，以及自动/手动双向滚动长图（吸顶/吸底自动剥离）。",
      "card.stack.title": "堆栈暂存（Capture Stack）与网页智能桥接",
      "card.stack.desc": "开启暂存模式后连续截图不中断。通过左上角悬浮窗一键整窗拖入微信、飞书、Slack、Finder，或自动识别 Safari / Chrome / Edge / Arc 网页上传框逐张排队注入。",
      "card.stack.target.native": "原生桌面直通",
      "card.stack.target.browser": "单/多文件智能注入",
      "card.canvas.title": "无损矢量画布 & Colormix 背景美化",
      "card.canvas.desc": "非破坏性裁剪与 90° 旋转、6,000 pt 自动外扩画布、Mesh / 线性 / 径向渐变美化，支持 Vector PDF 矢量文字/箭头导出与 Sidecar 矢量工程复编辑。",
      "card.tools.title": "13 种标注工具 & 5 种智能隐私脱敏",
      "card.tools.desc": "二阶贝塞尔箭头、涂鸦线条、序号标记、放大镜、Compare GIF 叠图对比；内置正则 + Vision 子串级边界识别，一键模糊或擦除 API Key、JWT、手机号、邮箱与人脸。",
      "card.ocr.title": "离线 Vision OCR & 色彩无障碍实验室",
      "card.ocr.desc": "设备端多语言 OCR（支持表格/代码结构化排版与二维码识别），Tab / Shift+Tab / C 极速取色，支持 OKLCH、SwiftUI 等 7 种格式及 WCAG 2.1 / APCA (Lc) 实时校验。",
      "color.hint": "点击色块切换取样 · 实时计算与深色背景的对比度",
      "workflow.eyebrow": "SYSTEM INTEGRATION",
      "workflow.title": "快捷键接管、CLI 与自动化生态",
      "workflow.subtitle": "深入 macOS 系统层：支持系统截图热键一键接管恢复、App Intents 快捷指令与 S3 兼容图床。",
      "workflow.shortcuts.title": "全局热键 & 冲突一键接管",
      "workflow.shortcuts.desc": "实时检测与 CleanShot X、Snipaste、Raycast 及系统默认热键的冲突，支持一键接管与无损恢复。",
      "sc.area": "增强冻结区域截图",
      "sc.full": "全屏截图（光标所在屏）",
      "sc.scroll": "双向滚动长截图",
      "sc.stack": "开启 / 提交堆栈暂存",
      "sc.pin": "置顶贴图（支持滚轮缩放）",
      "sc.color": "编辑器取悬停像素 / 文字色",
      "workflow.auto.title": "URL Scheme、App Intents 与 S3 图床",
      "workflow.auto.desc": "通过 jiest:// 接口联动 Shortcuts / Raycast / Alfred，上传密钥安全存储于 macOS Keychain。",
      "btn.copy": "复制",
      "btn.copied": "已复制",
      "cta.title": "从源码构建并运行 Jiest",
      "cta.desc": "需要 macOS 14.0+、Xcode 16.0+（Swift 6）与 XcodeGen。默认启用本地 Ad-hoc 签名，无需付费开发者账号即可编译、测试与打包 DMG。",
      "cta.btn.build": "复制一键构建命令",
      "cta.btn.dmg": "复制 DMG 打包命令",
      "cta.btn.readme": "查看项目文档",
      "footer.copy": "Jiest · macOS 原生截图与视觉工作流工具 · macOS 14.0+ / Swift 6",
      "footer.arch": "架构文档",
      "footer.spec": "功能规格",
      "footer.i18n": "多语言指南",
      "toast.copied": "已复制到剪贴板"
    },
    "zh-Hant": {
      "nav.features": "核心能力",
      "nav.stack": "堆疊投遞",
      "nav.tools": "標註與 OCR",
      "nav.automation": "自動化",
      "nav.download": "取得建置",
      "hero.pill": "macOS 14.0+ · Swift 6 嚴苛併發 · 100% 本地離線處理",
      "hero.title.pre": "為 macOS 打造的極速",
      "hero.title.hl": "截圖、標註與工作流引擎",
      "hero.subtitle": "基於 ScreenCaptureKit 與 Display P3 廣色域無損畫布，集捲動長圖、堆疊暫存拖曳投遞、智慧隱私脫敏、離線 Vision OCR 與 S3 雲端圖床於一體。",
      "hero.cta.primary": "原始碼建置與安裝",
      "hero.cta.secondary": "體驗互動畫布",
      "hero.meta.1": "ScreenCaptureKit 原生擷取",
      "hero.meta.2": "零第三方依賴 · 隱私完全離線",
      "hero.meta.3": "簡 / 繁 / 英三語即時切換",
      "editor.tool.redact": "智慧脫敏",
      "editor.tool.anno": "向量標註",
      "editor.tool.ruler": "像素標尺",
      "editor.tool.spotlight": "聚光燈",
      "editor.status.backdrop": "Colormix 背景：",
      "editor.status.hint": "點擊頂部工具切換畫布效果 · 無損向量可復編輯",
      "specs.1.val": "20,000 px",
      "specs.1.lbl": "雙向捲動長圖拼接上限",
      "specs.2.val": "Display P3",
      "specs.2.lbl": "廣色域 + Vector PDF 向量匯出",
      "specs.3.val": "13 + 5",
      "specs.3.lbl": "專業標註工具與隱私遮擋模式",
      "specs.4.val": "100%",
      "specs.4.lbl": "本地離線 Vision OCR 與去背",
      "bento.eyebrow": "CORE ARCHITECTURE",
      "bento.title": "從擷取像素到分發成圖，全鏈路原生重構",
      "bento.subtitle": "面向開發者、設計師與高頻資訊工作者的 macOS 原生效率工具，兼顧極致回應速度與工程級精度。",
      "card.capture.title": "全場景原生擷取 & 20,000 px 捲動長圖",
      "card.capture.desc": "ScreenCaptureKit 驅動全螢幕、增強凍結區域（L 放大鏡 / Z 10× 像素放大 / WASD 1px 微調）、4 種背景視窗截圖、1–60s 無干擾倒數，以及自動/手動雙向捲動長圖。",
      "card.stack.title": "堆疊暫存（Capture Stack）與網頁智慧橋接",
      "card.stack.desc": "開啟暫存模式後連續截圖不中斷。透過左上角懸浮窗一鍵整窗拖入微信、飛書、Slack、Finder，或自動辨識 Safari / Chrome / Edge / Arc 網頁上傳框逐張排隊注入。",
      "card.stack.target.native": "原生桌面直通",
      "card.stack.target.browser": "單/多檔案智慧注入",
      "card.canvas.title": "無損向量畫布 & Colormix 背景美化",
      "card.canvas.desc": "非破壞性裁切與 90° 旋轉、6,000 pt 自動外擴畫布、Mesh / 線性 / 徑向漸層美化，支援 Vector PDF 向量文字/箭頭匯出與 Sidecar 向量工程復編輯。",
      "card.tools.title": "13 種標註工具 & 5 種智慧隱私脫敏",
      "card.tools.desc": "二階貝茲箭頭、手繪塗鴉線條、序號標記、放大鏡、Compare GIF 疊圖對比；內建正則 + Vision 子字串級邊界辨識，一鍵模糊或擦除 API Key、JWT、手機號與人臉。",
      "card.ocr.title": "離線 Vision OCR & 色彩無障礙實驗室",
      "card.ocr.desc": "裝置端多語言 OCR（支援表格/程式碼結構化排版與 QR Code 辨識），Tab / Shift+Tab / C 極速取色，支援 OKLCH、SwiftUI 等 7 種格式與 WCAG 2.1 / APCA (Lc) 即時校驗。",
      "color.hint": "點擊色塊切換取樣 · 即時計算與深色背景的對比度",
      "workflow.eyebrow": "SYSTEM INTEGRATION",
      "workflow.title": "快捷鍵接管、CLI 與自動化生態",
      "workflow.subtitle": "深入 macOS 系統層：支援系統截圖熱鍵一鍵接管恢復、App Intents 捷徑與 S3 相容圖床。",
      "workflow.shortcuts.title": "全域熱鍵 & 衝突一鍵接管",
      "workflow.shortcuts.desc": "即時偵測與 CleanShot X、Snipaste、Raycast 及系統預設熱鍵的衝突，支援一鍵接管與無損恢復。",
      "sc.area": "增強凍結區域截圖",
      "sc.full": "全螢幕截圖（游標所在螢幕）",
      "sc.scroll": "雙向捲動長截圖",
      "sc.stack": "開啟 / 提交堆疊暫存",
      "sc.pin": "置頂貼圖（支援滾輪縮放）",
      "sc.color": "編輯器取懸停像素 / 文字色",
      "workflow.auto.title": "URL Scheme、App Intents 與 S3 圖床",
      "workflow.auto.desc": "透過 jiest:// 介面聯動 Shortcuts / Raycast / Alfred，上傳金鑰安全儲存於 macOS Keychain。",
      "btn.copy": "複製",
      "btn.copied": "已複製",
      "cta.title": "從原始碼建置並執行 Jiest",
      "cta.desc": "需要 macOS 14.0+、Xcode 16.0+（Swift 6）與 XcodeGen。預設啟用本地 Ad-hoc 簽名，無需付費開發者帳號即可編譯、測試與打包 DMG。",
      "cta.btn.build": "複製一鍵建置指令",
      "cta.btn.dmg": "複製 DMG 打包指令",
      "cta.btn.readme": "檢視專案文件",
      "footer.copy": "Jiest · macOS 原生截圖與視覺工作流工具 · macOS 14.0+ / Swift 6",
      "footer.arch": "架構文件",
      "footer.spec": "功能規格",
      "footer.i18n": "多語言指南",
      "toast.copied": "已複製到剪貼簿"
    },
    "en": {
      "nav.features": "Features",
      "nav.stack": "Capture Stack",
      "nav.tools": "Tools & OCR",
      "nav.automation": "Automation",
      "nav.download": "Build & Install",
      "hero.pill": "macOS 14.0+ · Swift 6 Strict Concurrency · 100% Offline",
      "hero.title.pre": "Native macOS ",
      "hero.title.hl": "Capture, Annotation & Workflow Engine",
      "hero.subtitle": "Built on ScreenCaptureKit and a non-destructive Display P3 vector canvas. Combines 20,000 px scrolling capture, batch Capture Stack browser delivery, auto-redaction, offline Vision OCR, and S3 uploads.",
      "hero.cta.primary": "Build from Source",
      "hero.cta.secondary": "Try Interactive Canvas",
      "hero.meta.1": "Native ScreenCaptureKit",
      "hero.meta.2": "Zero 3rd-party deps · Local privacy",
      "hero.meta.3": "Live EN / 简 / 繁 switching",
      "editor.tool.redact": "Auto-Redact",
      "editor.tool.anno": "Vector Arrow",
      "editor.tool.ruler": "Pixel Ruler",
      "editor.tool.spotlight": "Spotlight",
      "editor.status.backdrop": "Colormix Backdrop:",
      "editor.status.hint": "Toggle tools above · Non-destructive editable vector layers",
      "specs.1.val": "20,000 px",
      "specs.1.lbl": "Bidirectional scrolling capture height",
      "specs.2.val": "Display P3",
      "specs.2.lbl": "Wide color + crisp Vector PDF export",
      "specs.3.val": "13 + 5",
      "specs.3.lbl": "Annotation tools & privacy conceal modes",
      "specs.4.val": "100%",
      "specs.4.lbl": "On-device Vision OCR & subject lift",
      "bento.eyebrow": "CORE ARCHITECTURE",
      "bento.title": "From raw pixels to polished delivery, rebuilt natively",
      "bento.subtitle": "Engineered for developers, designers, and power users who demand zero-latency capture and deterministic precision.",
      "card.capture.title": "All-Scenario Capture & 20,000 px Scrolling",
      "card.capture.desc": "ScreenCaptureKit fullscreen, frozen area capture (L loupe, Z 10× zoom, WASD 1px nudge), 4 window backdrop modes, 1–60s countdown, and bidirectional scrolling stitcher with sticky-header stripping.",
      "card.stack.title": "Capture Stack & Smart Browser Upload Bridge",
      "card.stack.desc": "Queue consecutive captures without interruption. Drag the floating stack straight into WeChat, Feishu, Slack, or Finder—or auto-inject single/multi-file uploads into Safari, Chrome, Edge, and Arc.",
      "card.stack.target.native": "Native NSURL drop",
      "card.stack.target.browser": "Queued DOM injection",
      "card.canvas.title": "Non-Destructive Vector Canvas & Colormix",
      "card.canvas.desc": "Lossless crop & 90° rotation, 6,000 pt auto-expanding canvas, mesh/linear/radial gradients, crisp Vector PDF export, and Sidecar project re-editing.",
      "card.tools.title": "13 Annotation Tools & 5 Privacy Conceal Modes",
      "card.tools.desc": "Quadratic Bézier arrows, freehand ink, counters, magnifier, and Compare GIF export. Regex + Vision substring detection auto-redacts API keys, JWTs, emails, phones, and faces.",
      "card.ocr.title": "Offline Vision OCR & Color Contrast Lab",
      "card.ocr.desc": "On-device multilingual OCR with table/code formatting and QR detection. Sample pixels via Tab / Shift+Tab / C in 7 formats (incl. OKLCH & SwiftUI) with live WCAG 2.1 / APCA (Lc) checks.",
      "color.hint": "Click a swatch to sample · Live contrast vs dark surface",
      "workflow.eyebrow": "SYSTEM INTEGRATION",
      "workflow.title": "Hotkey Takeover, CLI & Automation",
      "workflow.subtitle": "Deep macOS integration with one-click system shortcut takeover, App Intents, and S3-compatible image hosting.",
      "workflow.shortcuts.title": "Global Hotkeys & Conflict Resolution",
      "workflow.shortcuts.desc": "Detects conflicts with CleanShot X, Snipaste, Raycast, and macOS defaults—take over or restore ⇧⌘3 / ⇧⌘4 / ⇧⌘5 in one click.",
      "sc.area": "Frozen Area Capture",
      "sc.full": "Fullscreen (Active Cursor Display)",
      "sc.scroll": "Bidirectional Scrolling Capture",
      "sc.stack": "Toggle / Commit Capture Stack",
      "sc.pin": "Pin Floating Screenshot",
      "sc.color": "Sample Hover Pixel / Text Color",
      "workflow.auto.title": "URL Scheme, App Intents & S3 Hosting",
      "workflow.auto.desc": "Automate via jiest:// in Shortcuts, Raycast, or Alfred. S3 Secret Keys stay encrypted in macOS Keychain.",
      "btn.copy": "Copy",
      "btn.copied": "Copied",
      "cta.title": "Build and Run Jiest from Source",
      "cta.desc": "Requires macOS 14.0+, Xcode 16.0+ (Swift 6), and XcodeGen. Pre-configured with ad-hoc signing so you can build, test, and package a DMG without a paid Apple Developer certificate.",
      "cta.btn.build": "Copy Build Command",
      "cta.btn.dmg": "Copy DMG Package Command",
      "cta.btn.readme": "View Project Docs",
      "footer.copy": "Jiest · Native macOS Screenshot & Visual Workflow · macOS 14.0+ / Swift 6",
      "footer.arch": "Architecture",
      "footer.spec": "Specification",
      "footer.i18n": "I18N Guide",
      "toast.copied": "Copied to clipboard"
    }
  };

  let currentLang = "zh-Hans";
  let currentTheme = "dark";
  let toastTimer = null;

  function applyI18n(lang) {
    currentLang = I18N[lang] ? lang : "zh-Hans";
    document.documentElement.lang = currentLang;
    const dict = I18N[currentLang];
    document.querySelectorAll("[data-i18n]").forEach((el) => {
      const key = el.getAttribute("data-i18n");
      if (dict[key]) el.textContent = dict[key];
    });
    document.querySelectorAll(".lang-btn").forEach((btn) => {
      btn.classList.toggle("active", btn.getAttribute("data-lang") === currentLang);
    });
  }

  function applyTheme(theme) {
    currentTheme = theme === "light" ? "light" : "dark";
    document.documentElement.setAttribute("data-theme", currentTheme);
    const sunIcon = document.getElementById("theme-icon-sun");
    const moonIcon = document.getElementById("theme-icon-moon");
    if (sunIcon && moonIcon) {
      sunIcon.style.display = currentTheme === "dark" ? "block" : "none";
      moonIcon.style.display = currentTheme === "light" ? "block" : "none";
    }
  }

  function showToast(msg) {
    const toast = document.getElementById("toast");
    if (!toast) return;
    toast.textContent = msg;
    toast.classList.add("show");
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => toast.classList.remove("show"), 2000);
  }

  function copyText(text, btn) {
    navigator.clipboard?.writeText(text).then(() => {
      showToast(I18N[currentLang]["toast.copied"]);
      if (btn) {
        const orig = btn.textContent;
        btn.textContent = I18N[currentLang]["btn.copied"];
        setTimeout(() => {
          btn.textContent = I18N[currentLang]["btn.copy"] || orig;
        }, 1500);
      }
    }).catch(() => showToast(text));
  }

  function hexToRgb(hex) {
    const num = parseInt(hex.replace("#", ""), 16);
    return [(num >> 16) & 255, (num >> 8) & 255, num & 255];
  }

  function relativeLuminance([r, g, b]) {
    const f = (c) => {
      const s = c / 255;
      return s <= 0.03928 ? s / 12.92 : Math.pow((s + 0.055) / 1.055, 2.4);
    };
    return 0.2126 * f(r) + 0.7152 * f(g) + 0.0722 * f(b);
  }

  function rgbToOklch([r, g, b]) {
    const lin = (c) => {
      const s = c / 255;
      return s <= 0.04045 ? s / 12.92 : Math.pow((s + 0.055) / 1.055, 2.4);
    };
    const rl = lin(r), gl = lin(g), bl = lin(b);
    const l = Math.cbrt(0.4122214708 * rl + 0.5363325363 * gl + 0.0514459929 * bl);
    const m = Math.cbrt(0.2119034982 * rl + 0.6806995451 * gl + 0.1073969566 * bl);
    const s = Math.cbrt(0.0883024619 * rl + 0.2817188376 * gl + 0.6299787005 * bl);
    const L = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s;
    const a = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s;
    const bk = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s;
    const C = Math.sqrt(a * a + bk * bk);
    let H = (Math.atan2(bk, a) * 180) / Math.PI;
    if (H < 0) H += 360;
    return `oklch(${(L * 100).toFixed(1)}% ${C.toFixed(3)} ${H.toFixed(0)})`;
  }

  function updateColorSample(hex) {
    const rgb = hexToRgb(hex);
    const bgLum = relativeLuminance([13, 17, 23]);
    const fgLum = relativeLuminance(rgb);
    const ratio = (Math.max(fgLum, bgLum) + 0.05) / (Math.min(fgLum, bgLum) + 0.05);
    const lc = Math.round((fgLum - bgLum) * 106);
    document.getElementById("out-hex").textContent = hex.toUpperCase();
    document.getElementById("out-oklch").textContent = rgbToOklch(rgb);
    document.getElementById("out-swiftui").textContent = `Color(red: ${(rgb[0] / 255).toFixed(2)}, green: ${(rgb[1] / 255).toFixed(2)}, blue: ${(rgb[2] / 255).toFixed(2)})`;
    document.getElementById("out-wcag").textContent = `${ratio.toFixed(2)}:1 ${ratio >= 4.5 ? "AA" : ratio >= 3 ? "AA Large" : "Low"} · Lc ${Math.abs(lc)}`;
    document.querySelectorAll(".color-pick-btn").forEach((b) => {
      b.classList.toggle("active", b.dataset.hex.toLowerCase() === hex.toLowerCase());
    });
  }

  document.addEventListener("DOMContentLoaded", () => {
    applyI18n("zh-Hans");
    applyTheme("dark");
    updateColorSample("#267DFA");

    document.querySelectorAll(".lang-btn").forEach((btn) => {
      btn.addEventListener("click", () => applyI18n(btn.getAttribute("data-lang")));
    });

    const themeBtn = document.getElementById("theme-toggle");
    if (themeBtn) {
      themeBtn.addEventListener("click", () => applyTheme(currentTheme === "dark" ? "light" : "dark"));
    }

    const stage = document.getElementById("editor-stage");
    document.querySelectorAll(".tool-chip[data-tool]").forEach((chip) => {
      chip.addEventListener("click", () => {
        const tool = chip.getAttribute("data-tool");
        chip.classList.toggle("active");
        stage.classList.toggle(`${tool}-on`, chip.classList.contains("active"));
      });
    });

    document.querySelectorAll(".swatch-dot[data-backdrop]").forEach((dot) => {
      dot.addEventListener("click", () => {
        const val = dot.getAttribute("data-backdrop");
        stage.setAttribute("data-backdrop", val);
        document.querySelectorAll(".swatch-dot").forEach((d) => d.classList.remove("active"));
        dot.classList.add("active");
      });
    });

    document.querySelectorAll(".color-pick-btn").forEach((btn) => {
      btn.addEventListener("click", () => updateColorSample(btn.dataset.hex));
    });

    document.querySelectorAll("[data-copy]").forEach((btn) => {
      btn.addEventListener("click", () => copyText(btn.getAttribute("data-copy"), btn));
    });
  });
})();
