import SwiftUI

/// One preferences control that the global search field can suggest and scroll to.
struct PreferencesSearchItem: Identifiable, Hashable, Sendable {
    let id: String
    let tab: PreferencesTab
    /// Scroll anchor of the card that always contains this control.
    let sectionID: String
    let sectionTitle: String
    let title: String
    let keywords: [String]

    var suggestionSubtitle: String {
        "\(sectionTitle) · \(tab.displayName)"
    }
}

@MainActor
enum PreferencesSearchCatalog {
    static func items() -> [PreferencesSearchItem] {
        var results: [PreferencesSearchItem] = []
        results.append(contentsOf: generalItems())
        results.append(contentsOf: captureItems())
        results.append(contentsOf: recordingItems())
        results.append(contentsOf: editorItems())
        results.append(contentsOf: saveItems())
        results.append(contentsOf: cloudItems())
        results.append(contentsOf: hotkeyItems())
        results.append(contentsOf: privacyItems())
        results.append(contentsOf: advancedItems())
        return results
    }

    static func matches(in items: [PreferencesSearchItem], query: String) -> [PreferencesSearchItem] {
        let tokens = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return [] }

        return items.compactMap { item -> (PreferencesSearchItem, Int)? in
            guard let score = score(item, tokens: tokens) else { return nil }
            return (item, score)
        }
        .sorted { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
            let order = lhs.0.title.localizedStandardCompare(rhs.0.title)
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.0.id < rhs.0.id
        }
        .map(\.0)
    }

    static func deeplinkAnchorID(for url: String) -> String {
        let slug = url.map { character -> Character in
            if character.isLetter || character.isNumber { return character }
            return "-"
        }
        return "advanced.deeplink.\(String(slug))"
    }

    private static func score(_ item: PreferencesSearchItem, tokens: [String]) -> Int? {
        var total = 0
        for token in tokens {
            guard let best = score(item, token: token) else { return nil }
            total += best
        }
        return total
    }

    private static func score(_ item: PreferencesSearchItem, token: String) -> Int? {
        let title = item.title.lowercased()
        if title == token { return 120 }
        if title.hasPrefix(token) { return 100 }
        if title.contains(token) { return 80 }
        if item.keywords.contains(where: { $0.lowercased().contains(token) }) { return 60 }
        if item.sectionTitle.lowercased().contains(token) { return 40 }
        if item.tab.displayName.lowercased().contains(token) { return 24 }
        return nil
    }

    private static func item(
        _ id: String,
        tab: PreferencesTab,
        sectionID: String,
        section: String,
        title: String,
        keywords: [String]
    ) -> PreferencesSearchItem {
        PreferencesSearchItem(
            id: id,
            tab: tab,
            sectionID: sectionID,
            sectionTitle: section,
            title: title,
            keywords: keywords
        )
    }

    private static func generalItems() -> [PreferencesSearchItem] {
        let section = L10n.tr("preferences.general.section.startup_capture")
        return [
            item(
                "general.language",
                tab: .general,
                sectionID: "general.startup",
                section: section,
                title: L10n.tr("preferences.general.language"),
                keywords: ["language", "locale", "语言", "語言", "english", "中文"]
            ),
            item(
                "general.launch_at_login",
                tab: .general,
                sectionID: "general.startup",
                section: section,
                title: L10n.tr("preferences.general.launch_at_login"),
                keywords: ["login", "startup", "launch", "开机", "開機", "自启", "自啟", "登录", "登入"]
            ),
            item(
                "general.persist_pinned",
                tab: .general,
                sectionID: "general.startup",
                section: section,
                title: L10n.tr("preferences.general.persist_pinned_windows"),
                keywords: ["pin", "pinned", "restore", "贴图", "貼圖", "重启", "重啟"]
            )
        ]
    }

    private static func captureItems() -> [PreferencesSearchItem] {
        let section = L10n.tr("preferences.capture.section.capture_behavior")
        let after = L10n.tr("preferences.general.section.after_capture")
        return [
            item(
                "capture.area_mode",
                tab: .capture,
                sectionID: "general.startup",
                section: section,
                title: L10n.tr("preferences.general.area_capture_mode"),
                keywords: ["area", "capture", "mode", "区域", "區域", "截图", "截圖"]
            ),
            item(
                "capture.include_cursor",
                tab: .capture,
                sectionID: "general.startup",
                section: section,
                title: L10n.tr("preferences.general.include_cursor"),
                keywords: ["cursor", "pointer", "mouse", "鼠标", "游標", "指针"]
            ),
            item(
                "capture.smart_element",
                tab: .capture,
                sectionID: "general.startup",
                section: section,
                title: L10n.tr("preferences.general.smart_element_detection"),
                keywords: ["element", "window", "ui", "smart", "窗口", "視窗", "元素", "识别", "識別"]
            ),
            item(
                "capture.confirm_before_finish",
                tab: .capture,
                sectionID: "general.startup",
                section: section,
                title: L10n.tr("preferences.general.confirm_before_finish"),
                keywords: ["enter", "return", "confirm", "回车", "確認", "微调", "微調"]
            ),
            item(
                "capture.delay",
                tab: .capture,
                sectionID: "general.startup",
                section: section,
                title: L10n.tr("preferences.general.default_delay_timer"),
                keywords: ["delay", "timer", "countdown", "延时", "延時", "倒计时", "倒數"]
            ),
            item(
                "capture.auto_copy",
                tab: .capture,
                sectionID: "general.after_capture",
                section: after,
                title: L10n.tr("preferences.general.auto_copy_after_capture"),
                keywords: ["copy", "clipboard", "复制", "複製", "剪贴板", "剪貼簿"]
            ),
            item(
                "capture.after_show",
                tab: .capture,
                sectionID: "general.after_capture",
                section: after,
                title: L10n.tr("preferences.general.after_show"),
                keywords: ["show", "preview", "editor", "显示", "顯示", "预览"]
            ),
            item(
                "capture.after_save",
                tab: .capture,
                sectionID: "general.after_capture",
                section: after,
                title: L10n.tr("preferences.general.after_save"),
                keywords: ["save", "after", "保存", "儲存"]
            ),
            item(
                "capture.area_post_action",
                tab: .capture,
                sectionID: "general.after_capture",
                section: after,
                title: L10n.tr("preferences.general.after_area_crop_show"),
                keywords: ["thumbnail", "editor", "crop", "区域", "區域", "缩略图", "縮圖"]
            ),
            item(
                "capture.thumbnail_closing",
                tab: .capture,
                sectionID: "general.after_capture",
                section: after,
                title: L10n.tr("preferences.general.hide_preview_thumbnail"),
                keywords: ["thumbnail", "preview", "hud", "缩略图", "縮圖", "预览", "預覽"]
            ),
            item(
                "capture.esc_copy",
                tab: .capture,
                sectionID: "general.after_capture",
                section: after,
                title: L10n.tr("preferences.general.copy_image"),
                keywords: ["esc", "escape", "copy", "复制图片", "複製圖片"]
            ),
            item(
                "capture.esc_save",
                tab: .capture,
                sectionID: "general.after_capture",
                section: after,
                title: L10n.tr("preferences.general.save_image"),
                keywords: ["esc", "escape", "save", "保存图片", "儲存圖片"]
            ),
            item(
                "capture.confirmation",
                tab: .capture,
                sectionID: "general.after_capture",
                section: after,
                title: L10n.tr("preferences.general.confirmation_notification"),
                keywords: ["notification", "hud", "toast", "确认", "確認", "提示", "通知"]
            )
        ]
    }

    private static func recordingItems() -> [PreferencesSearchItem] {
        let section = L10n.tr("preferences.capture.section.recording")
        return [
            item(
                "recording.fps",
                tab: .recording,
                sectionID: "general.startup",
                section: section,
                title: L10n.tr("preferences.recording.default_fps"),
                keywords: ["fps", "frame", "recording", "录屏", "錄影", "帧率", "幀率"]
            ),
            item(
                "recording.system_audio",
                tab: .recording,
                sectionID: "general.startup",
                section: section,
                title: L10n.tr("preferences.recording.capture_system_audio"),
                keywords: ["audio", "microphone", "mp4", "system audio", "音频", "音訊", "麦克风", "麥克風"]
            ),
            item(
                "recording.max_duration",
                tab: .recording,
                sectionID: "general.startup",
                section: section,
                title: L10n.tr("preferences.recording.max_duration"),
                keywords: ["duration", "limit", "recording", "时长", "時長", "录屏", "錄影"]
            )
        ]
    }

    private static func editorItems() -> [PreferencesSearchItem] {
        let section = L10n.tr("preferences.general.section.editor_appearance")
        let ocr = L10n.tr("preferences.general.section.ocr")
        return [
            item(
                "editor.appearance",
                tab: .editor,
                sectionID: "general.appearance",
                section: section,
                title: L10n.tr("preferences.general.appearance"),
                keywords: ["theme", "dark", "light", "appearance", "外观", "外觀", "深色", "浅色"]
            ),
            item(
                "editor.measurement_unit",
                tab: .editor,
                sectionID: "general.appearance",
                section: section,
                title: L10n.tr("preferences.general.measurement_unit"),
                keywords: ["pixel", "point", "unit", "测量", "測量", "像素", "点"]
            ),
            item(
                "editor.color_format",
                tab: .editor,
                sectionID: "general.appearance",
                section: section,
                title: L10n.tr("preferences.general.color_copy_format"),
                keywords: ["hex", "rgb", "hsl", "color", "颜色", "顏色"]
            ),
            item(
                "editor.contrast",
                tab: .editor,
                sectionID: "general.appearance",
                section: section,
                title: L10n.tr("preferences.general.contrast_standard"),
                keywords: ["wcag", "contrast", "对比度", "對比度"]
            ),
            item(
                "editor.snap",
                tab: .editor,
                sectionID: "general.appearance",
                section: section,
                title: L10n.tr("preferences.general.snap_to_objects"),
                keywords: ["snap", "align", "吸附", "对齐", "對齊"]
            ),
            item(
                "editor.always_on_top",
                tab: .editor,
                sectionID: "general.appearance",
                section: section,
                title: L10n.tr("preferences.general.always_on_top"),
                keywords: ["top", "float", "置顶", "置頂"]
            ),
            item(
                "editor.larger_window",
                tab: .editor,
                sectionID: "general.appearance",
                section: section,
                title: L10n.tr("preferences.general.larger_default_window"),
                keywords: ["window", "size", "窗口", "視窗", "默认"]
            ),
            item(
                "general.hide_menu_bar",
                tab: .general,
                sectionID: "general.appearance",
                section: section,
                title: L10n.tr("preferences.general.hide_menu_bar_icon"),
                keywords: ["menu bar", "status", "菜单栏", "選單列", "图标", "圖示"]
            ),
            item(
                "editor.reverse_zoom",
                tab: .editor,
                sectionID: "general.appearance",
                section: section,
                title: L10n.tr("preferences.general.reverse_wheel_zoom"),
                keywords: ["zoom", "wheel", "scroll", "缩放", "縮放", "滚轮", "滾輪"]
            ),
            item(
                "general.ocr_language",
                tab: .general,
                sectionID: "general.ocr",
                section: ocr,
                title: L10n.tr("preferences.general.primary_ocr_language"),
                keywords: ["ocr", "vision", "language", "文字识别", "文字辨識"]
            ),
            item(
                "general.ocr_line_breaks",
                tab: .general,
                sectionID: "general.ocr",
                section: ocr,
                title: L10n.tr("preferences.general.ocr_remove_line_breaks"),
                keywords: ["ocr", "line break", "newline", "换行", "換行"]
            )
        ]
    }

    private static func saveItems() -> [PreferencesSearchItem] {
        let destination = L10n.tr("preferences.save.section.destination")
        let format = L10n.tr("preferences.save.section.format")
        let index = L10n.tr("preferences.index.section.title")
        return [
            item(
                "save.folder",
                tab: .saveAndExport,
                sectionID: "save.destination",
                section: destination,
                title: L10n.tr("preferences.save.screenshots_folder"),
                keywords: ["folder", "path", "directory", "目录", "目錄", "文件夹", "資料夾"]
            ),
            item(
                "save.filename_template",
                tab: .saveAndExport,
                sectionID: "save.destination",
                section: destination,
                title: L10n.tr("preferences.save.filename_template"),
                keywords: ["filename", "template", "%y", "%w", "%h", "命名", "模板", "文件名", "檔名"]
            ),
            item(
                "save.format",
                tab: .saveAndExport,
                sectionID: "save.format",
                section: format,
                title: L10n.tr("preferences.save.image_format"),
                keywords: ["png", "jpeg", "jpg", "webp", "heic", "pdf", "gif", "格式"]
            ),
            item(
                "save.quality",
                tab: .saveAndExport,
                sectionID: "save.format",
                section: format,
                title: L10n.tr("preferences.save.lossy_quality"),
                keywords: ["quality", "jpeg", "webp", "compression", "质量", "品質", "压缩", "壓縮"]
            ),
            item(
                "save.downscale",
                tab: .saveAndExport,
                sectionID: "save.format",
                section: format,
                title: L10n.tr("preferences.save.downscale_retina"),
                keywords: ["retina", "1x", "dpi", "downscale", "缩放", "縮放"]
            ),
            item(
                "save.sidecar",
                tab: .saveAndExport,
                sectionID: "save.format",
                section: format,
                title: L10n.tr("preferences.index.save_sidecar"),
                keywords: ["sidecar", "jiest", "vector", "editable", "可编辑", "可編輯"]
            ),
            item(
                "save.index.background",
                tab: .saveAndExport,
                sectionID: "save.index",
                section: index,
                title: L10n.tr("preferences.index.enable_background"),
                keywords: ["index", "ocr", "background", "索引", "后台", "後台"]
            ),
            item(
                "save.index.semantic",
                tab: .saveAndExport,
                sectionID: "save.index",
                section: index,
                title: L10n.tr("preferences.index.enable_semantic_visual"),
                keywords: ["semantic", "visual", "embedding", "语义", "語意", "相似"]
            ),
            item(
                "save.index.spotlight",
                tab: .saveAndExport,
                sectionID: "save.index",
                section: index,
                title: L10n.tr("preferences.index.enable_spotlight"),
                keywords: ["spotlight", "macos", "索引"]
            ),
            item(
                "save.index.privacy",
                tab: .saveAndExport,
                sectionID: "save.index",
                section: index,
                title: L10n.tr("preferences.index.privacy_policy"),
                keywords: ["privacy", "redact", "敏感", "隐私", "隱私"]
            ),
            item(
                "save.index.excluded_bundles",
                tab: .saveAndExport,
                sectionID: "save.index",
                section: index,
                title: L10n.tr("preferences.index.excluded_bundles"),
                keywords: ["bundle", "exclude", "1password", "排除", "应用"]
            ),
            item(
                "save.index.rebuild_incremental",
                tab: .saveAndExport,
                sectionID: "save.index",
                section: index,
                title: L10n.tr("preferences.index.rebuild_incremental"),
                keywords: ["rebuild", "incremental", "增量", "重建"]
            ),
            item(
                "save.index.rebuild_full",
                tab: .saveAndExport,
                sectionID: "save.index",
                section: index,
                title: L10n.tr("preferences.index.rebuild_full"),
                keywords: ["rebuild", "full", "全量", "重建"]
            ),
            item(
                "save.index.clear",
                tab: .saveAndExport,
                sectionID: "save.index",
                section: index,
                title: L10n.tr("preferences.index.clear"),
                keywords: ["clear", "delete", "index", "清空", "索引"]
            )
        ]
    }

    private static func cloudItems() -> [PreferencesSearchItem] {
        let section = L10n.tr("preferences.cloud.section.title")
        return [
            item("cloud.provider", tab: .saveAndExport, sectionID: "cloud.upload", section: section, title: L10n.tr("preferences.cloud.provider"), keywords: ["s3", "r2", "github", "webhook", "provider", "图床", "圖床", "云", "雲"]),
            item("cloud.copy_template", tab: .saveAndExport, sectionID: "cloud.upload", section: section, title: L10n.tr("preferences.cloud.copy_template"), keywords: ["markdown", "html", "bbcode", "url", "复制", "複製", "模板"]),
            item("cloud.custom_template", tab: .saveAndExport, sectionID: "cloud.upload", section: section, title: L10n.tr("preferences.cloud.custom_template"), keywords: ["custom", "template", "markdown", "自定义", "自訂"]),
            item("cloud.s3.enable", tab: .saveAndExport, sectionID: "cloud.upload", section: section, title: L10n.tr("preferences.save.s3_enable"), keywords: ["s3", "r2", "minio", "enable", "启用", "啟用"]),
            item("cloud.s3.endpoint", tab: .saveAndExport, sectionID: "cloud.upload", section: section, title: L10n.tr("preferences.save.s3_endpoint"), keywords: ["s3", "endpoint", "url", "端点", "端點"]),
            item("cloud.s3.region", tab: .saveAndExport, sectionID: "cloud.upload", section: section, title: L10n.tr("preferences.save.s3_region"), keywords: ["s3", "region", "区域"]),
            item("cloud.s3.bucket", tab: .saveAndExport, sectionID: "cloud.upload", section: section, title: L10n.tr("preferences.save.s3_bucket"), keywords: ["s3", "bucket", "存储桶", "儲存貯體"]),
            item("cloud.s3.access_key", tab: .saveAndExport, sectionID: "cloud.upload", section: section, title: L10n.tr("preferences.save.s3_access_key"), keywords: ["s3", "access key", "akia"]),
            item("cloud.s3.secret", tab: .saveAndExport, sectionID: "cloud.upload", section: section, title: L10n.tr("preferences.save.s3_secret_key"), keywords: ["s3", "secret", "keychain", "密钥", "金鑰"]),
            item("cloud.s3.prefix", tab: .saveAndExport, sectionID: "cloud.upload", section: section, title: L10n.tr("preferences.save.s3_key_prefix"), keywords: ["s3", "prefix", "前缀", "前綴"]),
            item("cloud.s3.public_url", tab: .saveAndExport, sectionID: "cloud.upload", section: section, title: L10n.tr("preferences.save.s3_public_base_url"), keywords: ["s3", "cdn", "public", "域名"]),
            item("cloud.s3.test", tab: .saveAndExport, sectionID: "cloud.upload", section: section, title: L10n.tr("preferences.save.s3_test_connection"), keywords: ["s3", "test", "connection", "测试", "測試", "连接"]),
            item("cloud.github.owner", tab: .saveAndExport, sectionID: "cloud.upload", section: section, title: "GitHub Owner", keywords: ["github", "owner", "org"]),
            item("cloud.github.repository", tab: .saveAndExport, sectionID: "cloud.upload", section: section, title: "Repository", keywords: ["github", "repository", "repo", "仓库", "倉庫"]),
            item("cloud.github.branch", tab: .saveAndExport, sectionID: "cloud.upload", section: section, title: "Branch", keywords: ["github", "branch", "分支"]),
            item("cloud.github.prefix", tab: .saveAndExport, sectionID: "cloud.upload", section: section, title: L10n.tr("preferences.cloud.github_path_prefix"), keywords: ["github", "prefix", "path", "目录", "目錄"]),
            item("cloud.github.cdn", tab: .saveAndExport, sectionID: "cloud.upload", section: section, title: L10n.tr("preferences.cloud.github_custom_cdn"), keywords: ["github", "cdn", "jsdelivr"]),
            item("cloud.github.token", tab: .saveAndExport, sectionID: "cloud.upload", section: section, title: "Personal Access Token", keywords: ["github", "token", "pat", "ghp"]),
            item("cloud.webhook.endpoint", tab: .saveAndExport, sectionID: "cloud.upload", section: section, title: "Endpoint URL", keywords: ["webhook", "endpoint", "url"]),
            item("cloud.webhook.method", tab: .saveAndExport, sectionID: "cloud.upload", section: section, title: "HTTP Method", keywords: ["webhook", "post", "put", "method"]),
            item("cloud.webhook.field", tab: .saveAndExport, sectionID: "cloud.upload", section: section, title: L10n.tr("preferences.cloud.webhook_file_field"), keywords: ["webhook", "field", "file", "字段", "欄位"]),
            item("cloud.webhook.authorization", tab: .saveAndExport, sectionID: "cloud.upload", section: section, title: "Authorization Header", keywords: ["webhook", "authorization", "bearer", "token"]),
            item("cloud.webhook.json_path", tab: .saveAndExport, sectionID: "cloud.upload", section: section, title: L10n.tr("preferences.cloud.webhook_response_json_path"), keywords: ["webhook", "json", "path", "响应", "回應"])
        ]
    }

    private static func hotkeyItems() -> [PreferencesSearchItem] {
        let global = L10n.tr("preferences.hotkeys.section.global")
        var results: [PreferencesSearchItem] = [
            item(
                "hotkeys.takeover",
                tab: .hotkeys,
                sectionID: "hotkeys.takeover",
                section: L10n.tr("preferences.hotkeys.takeover.title"),
                title: L10n.tr("preferences.hotkeys.takeover.title"),
                keywords: ["macos", "cmd+shift+3", "cmd+shift+4", "cmd+shift+5", "接管", "系统截图", "系統截圖"]
            ),
            item(
                "hotkeys.reregister",
                tab: .hotkeys,
                sectionID: "hotkeys.global",
                section: global,
                title: L10n.tr("preferences.hotkeys.recheck_all"),
                keywords: ["recheck", "register", "重新检测", "重新偵測"]
            ),
            item(
                "hotkeys.restore_defaults",
                tab: .hotkeys,
                sectionID: "hotkeys.global",
                section: global,
                title: L10n.tr("preferences.hotkeys.restore_defaults"),
                keywords: ["default", "restore", "reset", "默认", "預設", "快捷键", "快速鍵"]
            ),
            item(
                "hotkeys.clear_all",
                tab: .hotkeys,
                sectionID: "hotkeys.global",
                section: global,
                title: L10n.tr("preferences.hotkeys.clear_all"),
                keywords: ["clear", "unbind", "清空", "快捷键", "快速鍵"]
            )
        ]
        for action in HotkeyAction.allCases {
            var keywords = ["hotkey", "shortcut", "快捷键", "快速鍵", "热键", "熱鍵", action.rawValue]
            if action == .captureArea {
                keywords.append(contentsOf: ["窗口", "选定窗口", "視窗", "window"])
            }
            results.append(
                item(
                    "hotkey.\(action.rawValue)",
                    tab: .hotkeys,
                    sectionID: "hotkeys.global",
                    section: global,
                    title: action.displayName,
                    keywords: keywords
                )
            )
        }
        return results
    }

    private static func privacyItems() -> [PreferencesSearchItem] {
        let redaction = L10n.tr("preferences.redaction.section.title")
        let rules = L10n.tr("preferences.privacy.rules.section.title")
        let keywords = L10n.tr("preferences.privacy.keywords.section.title")
        let ruleTerms = ["regex", "regexp", "regular expression", "正则", "正則", "正規表示式"]
        let keywordTerms = ["keyword", "sensitive words", "敏感词", "敏感詞", "词库", "詞庫", "關鍵字"]
        let chineseAI = SensitiveEntityGroup.chineseAI.displayName
        let chineseTerms = ["Chinese AI", "中文 AI", "中文AI", "中文识别", "中文辨識", "中文識別"]
        var results = [
            item(
                "privacy.redaction.auto_on_capture", tab: .privacy, sectionID: "privacy.redaction",
                section: redaction, title: L10n.tr("preferences.redaction.auto_on_capture"),
                keywords: ["redact", "auto", "打码", "自动打码", "自动脱敏", "隱私", "隐私", "自動遮蔽"]
            ),
            item(
                "privacy.redaction.use_rust_presidio", tab: .privacy, sectionID: "privacy.redaction",
                section: redaction, title: L10n.tr("preferences.redaction.use_rust_presidio"),
                keywords: ["rust", "presidio", "engine", "kernel", "pii", "脱敏", "脫敏", "识别", "識別", "引擎", "打码", "打碼", "遮蔽", "全角", "全形", "零宽", "零寬"]
            ),
            item(
                "privacy.redaction.chinese_ai", tab: .privacy, sectionID: "privacy.redaction",
                section: redaction, title: chineseAI,
                keywords: chineseTerms + ["hanlp", "electra", "ner", "on-device", "本地", "本機"]
            ),
            item(
                "privacy.redaction.mode", tab: .privacy, sectionID: "privacy.redaction",
                section: redaction, title: L10n.tr("preferences.redaction.conceal_mode"),
                keywords: ["mosaic", "blur", "erase", "马赛克", "馬賽克", "模糊", "擦除", "脱敏", "遮蔽"]
            )
        ]
        for kind in SensitiveEntityKind.allCases {
            var kindKeywords = ["redact", "privacy", "脱敏", "脫敏", "遮蔽", kind.rawValue, kind.group.displayName]
            switch kind {
            case .chinesePerson:
                kindKeywords += chineseTerms + ["name", "person", "姓名", "人名", "联系人", "聯絡人"]
            case .chineseOrganization:
                kindKeywords += chineseTerms + ["company", "organization", "公司", "机构", "機構", "企业", "企業"]
            case .chineseAddress:
                kindKeywords += chineseTerms + ["address", "地址", "住址", "收货", "收貨"]
            case .apiKey:
                kindKeywords.append(contentsOf: ["sk-", "openai", "anthropic", "token", "secret", "密钥", "金鑰"])
            case .cardSecurityCode:
                kindKeywords.append(contentsOf: [
                    "cvv", "cv2", "cvv2", "cvc", "cvc2", "security code", "card",
                    "安全码", "安全碼", "卡背面", "校验码", "校驗碼", "银行卡", "信用卡"
                ])
            case .privateKey:
                kindKeywords.append(contentsOf: [
                    "私钥", "私鑰", "密钥", "金鑰", "证书", "憑證", "CSR",
                    "SSH", "SM2", "RSA", "EC", "ECDSA", "Ed25519", "PuTTY", "PEM", "PKCS", "X.509",
                    "certificate", "cert", "key", "private key", "encrypted", "protected"
                ])
            case .qrAndBarcode:
                kindKeywords.append(contentsOf: ["qr", "qrcode", "barcode", "二维码", "二維碼", "条形码", "條碼", "付款码", "收款码"])
            case .authCodesAndLicenses:
                kindKeywords.append(contentsOf: ["otp", "2fa", "totp", "sms", "license", "serial", "验证码", "驗證碼", "授权码", "授權碼", "激活码"])
            case .signedAndShareLinks:
                kindKeywords.append(contentsOf: ["url", "link", "presigned", "s3", "oss", "sas", "invite", "签名链接", "分享链接", "邀請連結"])
            case .httpSessionHeaders:
                kindKeywords.append(contentsOf: ["cookie", "session", "authorization", "csrf", "curl", "http", "header", "会话头", "工作階段"])
            case .cloudAndDevSecrets:
                kindKeywords.append(contentsOf: ["aws", "aliyun", "tencent", "webhook", "npm", "pypi", "docker", "env", "云密钥", "開發金鑰"])
            case .localPathsAndIntranet:
                kindKeywords.append(contentsOf: ["path", "username", "intranet", "lan", "corp", "local", "本地路径", "内网", "內網", "域名"])
            case .cryptoSecretsAndWallets:
                kindKeywords.append(contentsOf: ["crypto", "wallet", "btc", "eth", "usdt", "tron", "solana", "bip39", "seed", "助记词", "钱包", "加密貨幣"])
            case .bankAndCardDetails:
                kindKeywords.append(contentsOf: ["iban", "swift", "bic", "routing", "cvv", "cvc", "bank", "银行账号", "安全码", "銀行"])
            case .moneyFigures:
                kindKeywords.append(contentsOf: ["money", "currency", "salary", "balance", "price", "金额", "余额", "工资", "薪资", "金額"])
            case .globalPhoneAndAddress:
                kindKeywords.append(contentsOf: ["international", "phone", "address", "zip", "postcode", "国际电话", "海外地址", "國際電話"])
            case .passportAndGlobalIDs:
                kindKeywords.append(contentsOf: ["passport", "mrz", "visa", "nino", "hkid", "sin", "护照", "護照", "通行证", "国际证件"])
            case .travelAndOrders:
                kindKeywords.append(contentsOf: ["pnr", "flight", "ticket", "tracking", "order", "快递", "运单", "订单", "航班", "行程"])
            case .locationAndVehicles:
                kindKeywords.append(contentsOf: ["gps", "coordinates", "plate", "vin", "车牌", "車牌", "车架号", "经纬度", "位置"])
            case .socialAndAccountIDs:
                kindKeywords.append(contentsOf: ["wechat", "qq", "telegram", "discord", "handle", "微信号", "社交", "账号", "帳號"])
            case .medicalAndHRRecords:
                kindKeywords.append(contentsOf: ["medical", "patient", "diagnosis", "employee", "hr", "病历", "体检", "工号", "醫療", "紀錄"])
            case .officialSeals:
                kindKeywords.append(contentsOf: ["seal", "stamp", "chop", "red", "公章", "印章", "合同章", "财务章"])
            case .chatNicknames:
                kindKeywords.append(contentsOf: [
                    "chat", "wechat", "weixin", "im", "message", "nickname", "nick", "display name", "sender", "username", "group", "group title", "group name", "chat title",
                    "聊天", "微信", "群聊", "消息", "昵称", "群昵称", "用户名", "发送者", "备注", "群名", "群标题", "会话标题",
                    "暱稱", "群暱稱", "使用者名稱", "發送者", "備註", "群標題", "會話標題",
                    "quote", "quoted", "reply", "cited sender", "引用", "引用发送者", "引用發送者", "被引用"
                ])
            case .chatAvatars:
                kindKeywords.append(contentsOf: [
                    "chat", "wechat", "weixin", "im", "avatar", "profile", "profile picture", "pfp", "headshot", "photo", "user icon",
                    "聊天", "微信", "群聊", "头像", "用户头像", "个人头像", "群头像", "照片",
                    "頭像", "使用者頭像", "個人頭像", "群頭像"
                ])
            case .chatMentions:
                kindKeywords.append(contentsOf: [
                    "chat", "wechat", "weixin", "im", "mention", "@", "at", "tag", "quote", "quoted", "reply", "cited sender", "reference",
                    "聊天", "微信", "群聊", "@", "提及", "艾特", "引用", "回复", "引用发送者", "被引用",
                    "回覆", "引用發送者"
                ])
            default:
                break
            }
            results.append(
                item(
                    "privacy.redaction.\(kind.rawValue)", tab: .privacy, sectionID: "privacy.redaction",
                    section: kind.group == .chineseAI ? chineseAI : redaction, title: kind.displayName,
                    keywords: kindKeywords
                )
            )
        }
        results.append(contentsOf: [
            item(
                "privacy.rules.add", tab: .privacy, sectionID: "privacy.rules",
                section: rules, title: L10n.tr("preferences.privacy.rules.add"), keywords: ruleTerms
            ),
            item(
                "privacy.rules.list", tab: .privacy, sectionID: "privacy.rules",
                section: rules, title: rules, keywords: ruleTerms
            ),
            item(
                "privacy.keywords.editor", tab: .privacy, sectionID: "privacy.keywords",
                section: keywords, title: keywords, keywords: keywordTerms
            ),
            item(
                "privacy.keywords.apply", tab: .privacy, sectionID: "privacy.keywords",
                section: keywords, title: L10n.tr("preferences.privacy.keywords.apply"), keywords: keywordTerms
            )
        ])
        return results
    }

    private static func advancedItems() -> [PreferencesSearchItem] {
        let scrolling = L10n.tr("preferences.advanced.section.scrolling")
        let windowBG = L10n.tr("preferences.advanced.section.window_bg")
        let urlAPI = L10n.tr("preferences.advanced.section.url_api")
        let automation = L10n.tr("preferences.automation.section.title")
        let history = L10n.tr("preferences.advanced.section.history_reset")
        var results: [PreferencesSearchItem] = [
            item("advanced.scroll.speed", tab: .advanced, sectionID: "advanced.scrolling", section: scrolling, title: L10n.tr("preferences.advanced.scrolling_speed"), keywords: ["scroll", "speed", "滚动", "滾動", "速度", "长截图", "長截圖"]),
            item("advanced.scroll.max_height", tab: .advanced, sectionID: "advanced.scrolling", section: scrolling, title: L10n.tr("preferences.advanced.max_height"), keywords: ["height", "scroll", "高度", "拼接"]),
            item("advanced.scroll.manual", tab: .advanced, sectionID: "advanced.scrolling", section: scrolling, title: L10n.tr("preferences.advanced.manual_scrolling"), keywords: ["manual", "trackpad", "手动", "手動", "触控板"]),
            item("advanced.scroll.reverse", tab: .advanced, sectionID: "advanced.scrolling", section: scrolling, title: L10n.tr("preferences.advanced.reverse_scrolling_direction"), keywords: ["reverse", "direction", "反转", "反轉", "方向"]),
            item("advanced.window_bg.hex", tab: .advanced, sectionID: "advanced.window_bg", section: windowBG, title: L10n.tr("preferences.advanced.solid_hex"), keywords: ["hex", "color", "solid", "纯色", "純色", "背景"]),
            item("advanced.deeplink.enable", tab: .advanced, sectionID: "advanced.url_api", section: urlAPI, title: L10n.tr("preferences.advanced.enable_deeplinks"), keywords: ["url", "deeplink", "jiest://", "raycast", "alfred", "链接", "連結"]),
            item("advanced.automation", tab: .advanced, sectionID: "advanced.automation", section: automation, title: automation, keywords: ["automation", "rule", "workflow", "自动化", "自動化", "规则", "規則"]),
            item("advanced.history_limit", tab: .advanced, sectionID: "advanced.history", section: history, title: L10n.tr("preferences.advanced.history_limit"), keywords: ["history", "session", "历史", "歷史", "上限"]),
            item("advanced.splash", tab: .advanced, sectionID: "advanced.history", section: history, title: L10n.tr("preferences.advanced.dont_show_splash"), keywords: ["splash", "welcome", "欢迎", "歡迎", "启动"]),
            item("advanced.reset", tab: .advanced, sectionID: "advanced.history", section: history, title: L10n.tr("preferences.advanced.reset_all"), keywords: ["reset", "default", "factory", "重置", "恢复默认", "恢復預設"])
        ]
        for kind in PreferencesViewModel.WindowBackgroundKind.allCases {
            results.append(
                item(
                    "advanced.window_bg.\(kind.rawValue)",
                    tab: .advanced,
                    sectionID: "advanced.window_bg",
                    section: windowBG,
                    title: kind.displayName,
                    keywords: ["window", "background", "窗口背景", "視窗背景", kind.rawValue]
                )
            )
        }
        for example in PreferencesViewModel.deeplinkExamples {
            results.append(
                item(
                    deeplinkAnchorID(for: example.url),
                    tab: .advanced,
                    sectionID: "advanced.url_api",
                    section: urlAPI,
                    title: example.title,
                    keywords: ["deeplink", "url", "jiest://", example.url]
                )
            )
        }
        return results
    }
}

private struct PreferenceSearchAnchorModifier: ViewModifier {
    let id: String
    let isFocused: Bool

    func body(content: Content) -> some View {
        content
            .id(id)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isFocused ? Color.accentColor.opacity(0.16) : Color.clear)
                    .padding(.horizontal, -6)
                    .padding(.vertical, -4)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(isFocused ? Color.accentColor.opacity(0.85) : Color.clear, lineWidth: isFocused ? 1.5 : 0)
                    .padding(.horizontal, -6)
                    .padding(.vertical, -4)
            )
            .accessibilityIdentifier("preferences.item.\(id)")
    }
}

extension View {
    func preferenceSearchAnchor(_ id: String, isFocused: Bool) -> some View {
        modifier(PreferenceSearchAnchorModifier(id: id, isFocused: isFocused))
    }
}

struct PreferencesSearchBar<Content: View>: View {
    @ObservedObject var viewModel: PreferencesViewModel
    @ObservedObject private var localization = LocalizationManager.shared
    @FocusState private var isFieldFocused: Bool
    @State private var highlightedIndex: Int = 0
    private let content: Content

    init(viewModel: PreferencesViewModel, @ViewBuilder content: () -> Content) {
        self.viewModel = viewModel
        self.content = content()
    }

    private var trimmedQuery: String {
        viewModel.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var matches: [PreferencesSearchItem] {
        viewModel.matchingSearchItems(for: viewModel.searchQuery)
    }

    private var showsSuggestions: Bool {
        !trimmedQuery.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            field
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 8)
            content
        }
        .overlay(alignment: .topLeading) {
            if showsSuggestions {
                ZStack(alignment: .topLeading) {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            dismissSearch()
                        }
                    suggestionPanel
                        .padding(.top, 46)
                        .padding(.leading, 14)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .background {
            Button("") {
                isFieldFocused = true
            }
            .keyboardShortcut("f", modifiers: .command)
            .hidden()
        }
        .zIndex(20)
        .onChange(of: viewModel.searchQuery) { _, _ in
            highlightedIndex = 0
        }
        .id(localization.revision)
    }

    private var field: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField(L10n.tr("preferences.search.placeholder"), text: $viewModel.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($isFieldFocused)
                    .accessibilityIdentifier("preferences.search.field")
                    .onSubmit { activateHighlighted() }
                    .onKeyPress(.downArrow) {
                        moveHighlight(1)
                    }
                    .onKeyPress(.upArrow) {
                        moveHighlight(-1)
                    }
                    .onKeyPress(.escape) {
                        dismissSearch()
                        return .handled
                    }
                if !viewModel.searchQuery.isEmpty {
                    Button {
                        dismissSearch()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(L10n.tr("preferences.search.clear_help"))
                    .accessibilityIdentifier("preferences.search.clear")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isFieldFocused ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
    }

    private var suggestionPanel: some View {
        let clampedIndex = matches.isEmpty ? 0 : min(highlightedIndex, matches.count - 1)
        return VStack(alignment: .leading, spacing: 0) {
            if matches.isEmpty {
                Text(L10n.tr("preferences.search.empty"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack {
                    Text(L10n.tr("preferences.search.results_count", matches.count))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(L10n.tr("preferences.search.hint"))
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                Divider().opacity(0.5)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(Array(matches.enumerated()), id: \.element.id) { index, item in
                                Button {
                                    viewModel.focusSearchItem(item)
                                } label: {
                                    suggestionRow(item, isHighlighted: index == clampedIndex)
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("preferences.search.hit.\(item.id)")
                                .id(item.id)
                                .onHover { hovering in
                                    if hovering {
                                        highlightedIndex = index
                                    }
                                }
                            }
                        }
                        .padding(4)
                    }
                    .frame(maxHeight: 320)
                    .onChange(of: clampedIndex) { _, newValue in
                        guard matches.indices.contains(newValue) else { return }
                        proxy.scrollTo(matches[newValue].id, anchor: .center)
                    }
                }
            }
        }
        .frame(width: 420, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.regularMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.16), radius: 14, y: 6)
    }

    private func suggestionRow(_ item: PreferencesSearchItem, isHighlighted: Bool) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: item.tab.systemImageName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isHighlighted ? Color.accentColor : Color.secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(item.suggestionSubtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isHighlighted ? Color.accentColor.opacity(0.14) : Color.clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func moveHighlight(_ delta: Int) -> KeyPress.Result {
        guard !matches.isEmpty else { return .ignored }
        let last = matches.count - 1
        highlightedIndex = min(max(highlightedIndex + delta, 0), last)
        return .handled
    }

    private func activateHighlighted() {
        guard !matches.isEmpty else { return }
        let index = min(max(highlightedIndex, 0), matches.count - 1)
        viewModel.focusSearchItem(matches[index])
    }

    private func dismissSearch() {
        viewModel.searchQuery = ""
        isFieldFocused = false
    }
}
