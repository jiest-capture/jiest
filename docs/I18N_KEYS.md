# Jiest Localization (`L10n`) Guide & Key Reference

Authoritative localization catalogs live in:
- `Resources/en.lproj/Localizable.strings` (785 keys) & `InfoPlist.strings` (7 keys)
- `Resources/zh-Hans.lproj/Localizable.strings` (785 keys) & `InfoPlist.strings` (7 keys)
- `Resources/zh-Hant.lproj/Localizable.strings` (785 keys) & `InfoPlist.strings` (7 keys)

---

## 1. Core API (`Sources/Core/Localization/`)

- **`AppLanguage`** (`"system"`, `"en"`, `"zh-Hans"`, `"zh-Hant"`):
  - Persisted on `AppPreferences.appLanguage` (default: `.system`).
  - `AppLanguage.resolve(preference:preferredLanguages:)`: resolves `.system` against `Locale.preferredLanguages` (Traditional Chinese `zh-Hant`/`zh-TW`/`zh-HK`/`zh-MO` -> `.traditionalChinese`, Simplified Chinese `zh-Hans`/`zh-CN`/`zh-SG`/bare `zh` -> `.simplifiedChinese`, English `en*` -> `.english`, any other/empty -> `.english`).
  - `language.displayName`: `"Follow System"` (localized) or native endonym (`"English"`, `"简体中文"`, `"繁體中文"`).
  - `language.pickerDisplayName()`: for `.system`, returns e.g. `"Follow System (English)"` / `"跟随系统（简体中文）"` / `"跟隨系統（繁體中文）"`.
- **`ResolvedAppLanguage`** (`"en"`, `"zh-Hans"`, `"zh-Hant"`):
  - `.lprojCode`, `.locale`, `.nativeName`.
- **`LocalizationManager.shared`** (`ObservableObject`, `@unchecked Sendable`):
  - `@MainActor func apply(language: AppLanguage, preferredLanguages: [String] = Locale.preferredLanguages)` — switches live without restart, triggers `objectWillChange.send()`, increments `revision`, and posts `Notification.Name.jiestLanguageDidChange`.
  - `.preferredLanguage`, `.resolvedLanguage`, `.locale`, `.revision`.
- **`L10n` Lookup Helpers**:
  - `L10n.tr("key")` — plain localized string for active language.
  - `L10n.tr("key", arg1, arg2)` — formatted string using `resolvedLanguage.locale`.
  - `L10n.tr("key", language: .simplifiedChinese)` — deterministic lookup for tests.

---

## 2. Live Switching Pattern (No Restart Required)

### SwiftUI Views
Observe `LocalizationManager.shared` in root/window SwiftUI views (and pass `.environment(\.locale, l10n.locale)` if using formatted dates/numbers):
```swift
@ObservedObject private var l10n = LocalizationManager.shared
```
Reading `l10n.revision` or `l10n.resolvedLanguage` (or simply having `@ObservedObject private var l10n = LocalizationManager.shared` in the view) guarantees SwiftUI re-renders immediately when `LocalizationManager.shared.apply(language:)` runs.

### AppKit Menus, Windows, Tooltips & Overlays
Subscribe to `Notification.Name.jiestLanguageDidChange` on `NotificationCenter.default`:
- Rebuild `NSMenu` items (`MenuBarController.refreshMenu()`, `EditorMainMenuBuilder.buildMainMenu(...)`, `PinnedWindowController` context menu).
- Update `NSWindow.title` (`PreferencesWindowController`, `EditorWindowController`, `UploadsWindowController`, `PermissionsWindowController`).
- Note: `AppCoordinator` already listens to `preferencesStore.$preferences` (updating `LocalizationManager.shared.apply(language:)` and calling `menuBar.refreshMenu()`) as well as `NSLocale.currentLocaleDidChangeNotification`.

### Preferences Language Picker
Bind a SwiftUI `Picker` in Preferences → General (`preferences.general.language`) to `AppPreferences.appLanguage` iterating `AppLanguage.allCases` with `lang.pickerDisplayName()`, plus optional hint `L10n.tr("preferences.general.language_hint")`. Updating `preferencesStore.update { $0.appLanguage = newLanguage }` (or calling `LocalizationManager.shared.apply(language: newLanguage)` directly) immediately switches all SwiftUI & AppKit surfaces.

---

## 3. Already-Localized Core Types (Do NOT Re-wrap)

These properties in `Sources/Core/` already call `L10n.tr(...)` dynamically:
- `AppLanguage.displayName`, `AppLanguage.pickerDisplayName()`
- `ImageExportFormat.displayName`
- `ConfirmationNotificationStyle.displayName`
- `LibraryLayoutMode.displayName`
- `PreferencesTab.displayName`
- `HotkeyAction.displayName`
- `KeyCombo.displayString` (localizes `Space`)
- `CaptureMode.displayName`
- `AreaCaptureMode.displayName`
- `WindowBackgroundStyle.displayName`
- `AreaPostAction.displayName`
- `ThumbnailClosingMode.displayName`
- `MeasurementUnit.fullDisplayName` (`shortLabel` stays `"PX"` / `"PT"`)
- `ToolType.displayName`
- `BackdropMode.displayName`, `BackdropGradientType.displayName`, `BackdropAspectRatio.displayName`
- `ColorCopyFormat.displayName`, `ContrastStandard.displayName`, `ColorContrastResult.wcagSummary`
- `JiestError.errorDescription`
- `AppCoordinator` HUD notifications & fallback error strings

---

## 4. Key Namespaces by Phase 2 Module

### Shared / Common (`app.*`, `common.*`, `appearance.*`, `contrast.*`, `hud.*`)
- `app.name`, `app.editor_title`, `app.editor_title_with_name` (`%@` = doc title)
- `common.ok`, `common.cancel`, `common.close`, `common.done`, `common.save`, `common.copy`, `common.edit`, `common.delete`, `common.remove`, `common.reset`, `common.none`, `common.seconds_short` (`%d`), `common.seconds_count` (`%d`), `common.pixels_unit_short`, `common.points_unit_short`, `common.space_key`
- `appearance.system`, `appearance.light`, `appearance.dark` (for `BSAppearanceMode` in `Sources/UI/Theme/UITheme.swift`)
- `contrast.apca.preferred_body`, `contrast.apca.body_14pt`, `contrast.apca.readable`, `contrast.apca.large_headlines`, `contrast.apca.spot_placeholder`, `contrast.apca.low`
- `hud.*`: all HUD toast titles, subtitles, and action button labels (lines 218–277 of `Localizable.strings`). Format keys:
  - `hud.resized_preset` (`%@` = preset display name)
  - `hud.copied_color_value` (`%@` = formatted color)
  - `hud.copied_text_color_value` (`%@` = formatted color)
  - `hud.copied_avg_color_value` (`%@` = formatted color)

### `Sources/UI/MenuBar/` (`menubar.*`, `library.*`)
- `menubar.tooltip`, `menubar.completed`, `menubar.capture_fullscreen`, `menubar.capture_area`, `menubar.repeat_area`, `menubar.capture_active_window`, `menubar.capture_any_window`, `menubar.scrolling_capture`, `menubar.reverse_scrolling_capture`, `menubar.delayed_capture`, `menubar.delayed_capture_seconds` (`%d`), `menubar.ocr_text`, `menubar.screen_color_picker`, `menubar.screen_pixel_ruler`, `menubar.load_from_clipboard`, `menubar.open_file`, `menubar.show_editor`, `menubar.restore_previous_pic`, `menubar.go_to_next_pic`, `menubar.recent_library`, `menubar.uploads`, `menubar.preferences`, `menubar.quit`
- `library.*` (lines 305–336):
  - `library.item_count_singular` (`%d`), `library.item_count_plural` (`%d`)
  - `library.tooltip.*` (12 quick capture action tooltips)
  - `library.drag_export_tooltip` (`%@` = filename), `library.drag_drop_tooltip` (`%@` = filename)
  - `library.context.*`, `library.empty_*`, `library.refresh_help`, `library.uploads_help`, `library.preferences_help`

### `Sources/UI/Editor/` (`main_menu.*`, `editor.*`, `backdrop.*`, `tool.mosaic`)
- `main_menu.app.*`, `main_menu.file.*`, `main_menu.edit.*`, `main_menu.draw.*`, `main_menu.zoom.*` (lines 339–388)
- `tool.mosaic` (`"Mosaic"` / `"马赛克"` / `"馬賽克"`)
- `editor.toolbar.*` (lines 391–412), including `editor.toolbar.size_help` (`%@` = `editor.size_description.selection` or `editor.size_description.image`)
- `editor.selection.*` (lines 413–420)
- `editor.sub.*` (lines 421–473), including `editor.sub.border_width_help` (`%@` = `editor.sub.width` or `editor.sub.border`)
- `editor.color.*` (lines 474–488)
- `editor.zoom.*` (lines 489–494)
- `editor.resize.*` (lines 495–504)
- `backdrop.*` (lines 120–167): inspector labels, controls, and 11 gradient preset names (`backdrop.preset.*`)

### `Sources/UI/Pinned/` & `Sources/UI/QuickPreview/` (`pinned.*`, `quick_preview.*`)
- `pinned.menu.title`, `pinned.menu.semi_transparent`, `pinned.tooltip.semi_transparent`, `pinned.tooltip.drag_out`, `pinned.tooltip.edit`, `pinned.tooltip.copy`, `pinned.tooltip.close`
- `quick_preview.drag_tooltip`, `quick_preview.action.{copy,save,edit,ocr,pin,upload,close}`

### `Sources/UI/Preferences/` (`preferences.*`)
- `preferences.window_title`, `preferences.tab.*`
- Tab 1 General: `preferences.general.*` (lines 538–569), including `preferences.general.auto_copy_after_capture`, `preferences.general.language`, and `preferences.general.language_hint`
- Tab 2 Save & Export: `preferences.save.*` (lines 566–602), including `preferences.save.s3_keychain_failed` (`%@`)
- Tab 3 Hotkeys: `preferences.hotkeys.*` (lines 608–681). Format keys & argument order:
  - `preferences.hotkeys.suggested_binding` (`%@` = action name)
  - `preferences.hotkeys.conflicts_with` (`%@` = concise label)
  - `preferences.hotkeys.concise.{internal,macos,external_named}` (`%@` = name)
  - `preferences.hotkeys.banner.internal_replaced` (`%@` combo, `%@` old action, `%@` new action)
  - `preferences.hotkeys.banner.system_unbound_default` (`%@` combo, `%@` action)
  - `preferences.hotkeys.banner.system_unbound_with_msg` (`%@` message, `%@` action)
  - `preferences.hotkeys.banner.bound_action` (`%@` combo, `%@` action)
  - `preferences.hotkeys.banner.restored_named` (`%@` shortcut name)
  - `preferences.hotkeys.banner.restored_id` (`%d` symbolic ID)
  - `preferences.hotkeys.banner.recheck_still_conflicting_detail` (`%@` summary)
  - `preferences.hotkeys.banner.recheck_still_conflicting` (`%@` combo, `%@` summary)
  - `preferences.hotkeys.banner.recheck_still_occupied_detail` (`%@` message)
  - `preferences.hotkeys.banner.recheck_still_occupied` (`%@` combo, `%@` message)
  - `preferences.hotkeys.banner.recheck_success` (`%@` combo, `%@` action)
  - `preferences.hotkeys.picker.title` (`%@` action name)
  - `preferences.hotkeys.guide.target_action` (`%@` action name)
  - `preferences.hotkeys.guide.badge.macos` (`%@` category)
  - `preferences.hotkeys.guide.headline.internal` (`%@` combo, `%@` action)
  - `preferences.hotkeys.guide.headline.macos` (`%@` combo, `%@` shortcut name)
  - `preferences.hotkeys.guide.headline.external_named` (`%@` combo, `%@` app name, `%d` OSStatus)
  - `preferences.hotkeys.guide.headline.external_unknown` (`%@` combo, `%d` OSStatus)
- Tab 4 Advanced: `preferences.advanced.*` (lines 684–712), including `preferences.advanced.captures_count` (`%d`)

### `Sources/UI/Windows/` (`permissions.*`, `uploads.*`)
- `permissions.*` (lines 715–728)
- `uploads.*` (lines 731–740)

### `Sources/Capture/` (`capture_hud.*`)
- `capture_hud.slow_tag`
- `capture_hud.area.window_hint`
- `capture_hud.area.advanced_hint` (`%@` = unit short label)
- `capture_hud.area.legacy_hint` (`%@` = unit short label)
- `capture_hud.window_picker.hint`
- `capture_hud.color_picker.hint` (`%@` = color format displayName)
- `capture_hud.ruler.hint` (`%@` = unit short label)
- `capture_hud.delayed.capturing_in` (`%d` = remaining seconds)
- `capture_hud.delayed.esc_cancel`
- `capture_hud.scrolling.{down,up}`, `capture_hud.scrolling.title_manual` (`%@` = direction label), `capture_hud.scrolling.title_auto` (`%@` = direction label)
- `capture_hud.scrolling.metrics_initial` (`%d` = maxHeight)
- `capture_hud.scrolling.metrics_live` (`%d` width, `%d` height, `%d` frameCount)
- `capture_hud.scrolling.done_button`, `capture_hud.scrolling.stop_button`
- Capture errors: `error.scrolling_stitch_failed`, `error.capture_color_sample_failed` (`%d`, `%d`), `error.capture_crop_failed`, `error.capture_multidisplay_composite_failed`, `error.capture_window_background_composite_failed`

### `Sources/Canvas/` (`canvas.*`)
- `canvas.badge.mosaic_granularity` (`%d` = granularity px)
- `canvas.toast.copied_annotation`, `canvas.toast.cut_annotation`, `canvas.toast.rasterized`
- `canvas.toast.copied_color` (`%@`), `canvas.toast.text_color` (`%@`), `canvas.toast.avg_color` (`%@`)
- `canvas.toast.spotlight_dimness` (`%d` = percent 10...90)
- `canvas.toast.conceal_intensity` (`%d` = intensity 1...9)
- `canvas.toast.units` (`%@` = unit short label)

### `Sources/System/` (`hotkey_conflict.*`, `error.s3.*`, `error.file_*`, `error.pasteboard_*`, `save_panel.*`, `print.*`, `hud.*`)
- `save_panel.title`, `save_panel.format_label`, `print.job_title`
- `error.s3.*` (lines 201–212), `error.file_not_found` (`%@`), `error.screenshot_file_missing` (`%@`), `error.pasteboard_write_failed`
- `hotkey_conflict.*` (lines 774–833):
  - `hotkey_conflict.category.{screenshots,spotlight,input_sources,mission_control,keyboard_shortcuts}`
  - `hotkey_conflict.path.base`, `hotkey_conflict.path.category` (`%@` = localized category)
  - `hotkey_conflict.macos.{28,29,30,31,184,64,65,60,61,32,33,36,37,79,80,81,82}`, `hotkey_conflict.macos.generic_name` (`%d` = ID)
  - `hotkey_conflict.unbind.{write_failed,activate_failed,success,internal_reason,external_named_reason,external_unknown_reason,unavailable}`
  - `hotkey_conflict.external.*`, `hotkey_conflict.internal.*`, `hotkey_conflict.macos.{summary,detail,step1..4,generic_summary,generic_detail,generic_step1..3}`
  - `hotkey_conflict.registration.{handler_failed,modifier_required,refused}`

---

## Capture safety and recovery

- `error.scrolling_timeout`, `scrolling.timeout_partial`
- `editor.close.{tabs, current_info, current, all, review, retry_info, edit, shortcut, copy_on_escape}`
- `redact.{output_blocked, output_changed, output_failed, dismiss_remaining}`
- `library.group.{all, today, week, app}`
- `library.batch.{collage, diff}`
- `library.removal.{remove, trash, confirm_remove, confirm_trash, remove_hint, trash_hint, actions, removed, trashed, restored, failed, external, changed, conflict, storage, unavailable}`
- `recording.exit.{title, detail, save, keep, discard}`
- `recording.error.{reselect, disconnected, recovery}`
- `recording.interrupted.{target, stream, gif_limit}`
- `recording.reselect`

## 5. Testing Best Practices

- Unit tests asserting localized UI/Core strings should either:
  1. Compare against `L10n.tr(...)` / `enum.displayName` dynamically, OR
  2. Call `LocalizationManager.shared.apply(language: .english)` in `setUp()` and restore the previous preference in `tearDown()` so tests pass identically on English, Simplified Chinese, and Traditional Chinese macOS hosts.
