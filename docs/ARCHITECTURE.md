# Jiest — Architecture & Parallel Engineering Guide

**Document Owner:** `architect`  
**Feature Spec:** [`docs/SPEC.md`](SPEC.md) (owned by `spec-researcher`)  
**Target Platform:** macOS 14.0+ (arm64 / x86_64), Apple Swift 6.0 (`SWIFT_STRICT_CONCURRENCY = complete`), AppKit + SwiftUI hybrid, XcodeGen (`project.yml`) with Xcode Synchronized Folders (`PBXFileSystemSynchronizedRootGroup`).

---

## 1. High-Level Architecture

Jiest is a single native macOS application target (`Jiest`) with a companion unit-test target (`JiestTests`), structured as cleanly decoupled feature modules wired through protocol contracts in `Sources/Core/`.

```
                      ┌─────────────────────────────────────────┐
                      │  Sources/App/ (AppDelegate, Bootstrap)  │
                      └────────────────────┬────────────────────┘
                                           │ wires 5 Module Factories
                                           ▼
                      ┌─────────────────────────────────────────┐
                      │    Sources/Core/ (AppCoordinator,       │
                      │    Sendable Models, PreferencesStore,   │
                      │    FilenameTemplateEngine, Protocols)   │
                      └─┬────────┬──────────┬──────────┬────────┘
                        │        │          │          │
        ┌───────────────┘        │          │          └───────────────┐
        ▼                        ▼          ▼                          ▼
┌───────────────┐      ┌──────────────┐ ┌──────────────┐     ┌──────────────────┐
│Sources/Capture│      │Sources/Canvas│ │Sources/Tools │     │Sources/UI +      │
│(capture-eng)  │      │(canvas-eng)  │ │(tools-eng)   │     │Sources/System    │
│               │      │              │ │              │     │(ui-sys-eng)      │
│• ScreenCapture│      │• Renderer    │ │• Vision OCR  │     │• MenuBar/Library │
│• Scrolling    │      │• SessionCtrl │ │• Vision QR   │     │• Editor/Prefs UI │
│• Loupe/Ruler  │      │• CanvasView  │ │• Blur/Erase  │     │• Quick Preview   │
│               │      │• Backdrop    │ │• Color/GIF   │     │• Pinned Windows  │
│               │      │• Undo/Crop   │ │• Codecs      │     │• Hotkeys/URL/S3  │
└───────────────┘      └──────────────┘ └──────────────┘     └──────────────────┘
```

### Key Architectural Invariants
1. **Protocol-First Decoupling:** Feature modules never import or instantiate each other's concrete classes. All cross-module calls go exclusively through protocols in `Sources/Core/Protocols/`.
2. **Zero-Collision Module Wiring:** `Sources/App/AppBootstrap.swift` wires all five modules via fixed static factory signatures (`CaptureModule.makeServices`, `CanvasModule.makeServices`, `ToolsModule.makeServices`, `UIModule.makeServices`, `SystemModule.makeServices`). Feature engineers replace the stub implementations inside their own module directory **without touching `Sources/App/`, `Sources/Core/`, or `project.yml`**.
3. **Synchronized Source Folders:** `project.yml` uses `type: syncedFolder` (`PBXFileSystemSynchronizedRootGroup`) for `Sources`, `Resources`, and `Tests/JiestTests`. Adding, renaming, or removing `.swift` files inside any feature directory requires **no changes to `Jiest.xcodeproj/project.pbxproj`** and causes **zero merge conflicts** across parallel engineers.

---

## 2. File & Folder Ownership Matrix

To guarantee zero file collisions when all 4 feature engineers work concurrently:

| Owner | Exclusive Source Folder(s) | Exclusive Test Folder | Must NOT Edit |
|---|---|---|---|
| `architect` | `Sources/App/`, `Sources/Core/`, `Config/`, `Resources/`, `scripts/`, `project.yml`, `docs/ARCHITECTURE.md` | `Tests/JiestTests/Core/` | `docs/SPEC.md` |
| `spec-researcher` | `docs/SPEC.md` | — | Any Swift or Xcode files |
| `capture-eng` | `Sources/Capture/` | `Tests/JiestTests/Capture/` | `Sources/App/`, `Sources/Core/`, `Sources/Canvas/`, `Sources/Tools/`, `Sources/UI/`, `Sources/System/`, `docs/SPEC.md` |
| `canvas-eng` | `Sources/Canvas/` | `Tests/JiestTests/Canvas/` | `Sources/App/`, `Sources/Core/`, `Sources/Capture/`, `Sources/Tools/`, `Sources/UI/`, `Sources/System/`, `docs/SPEC.md` |
| `tools-eng` | `Sources/Tools/` | `Tests/JiestTests/Tools/` | `Sources/App/`, `Sources/Core/`, `Sources/Capture/`, `Sources/Canvas/`, `Sources/UI/`, `Sources/System/`, `docs/SPEC.md` |
| `ui-sys-eng` | `Sources/UI/`, `Sources/System/` | `Tests/JiestTests/UISystem/` | `Sources/App/`, `Sources/Core/`, `Sources/Capture/`, `Sources/Canvas/`, `Sources/Tools/`, `docs/SPEC.md` |

> **Need a Core protocol or model addition?** If an engineer hits a genuine missing method/field in `Sources/Core/`, post to `@architect` on the board rather than editing `Sources/Core/` directly in parallel.

---

## 3. Module Factory Entry Points (Keep Signatures Stable)

`Sources/App/AppBootstrap.swift` calls these exact five static methods at launch:

```swift
// Sources/Tools/ToolsModule.swift (tools-eng)
@MainActor public enum ToolsModule {
    public static func makeServices(preferencesStore: PreferencesStore) -> ToolsModuleServices
}

// Sources/Capture/CaptureModule.swift (capture-eng)
@MainActor public enum CaptureModule {
    public static func makeServices(preferencesStore: PreferencesStore) -> CaptureModuleServices
}

// Sources/Canvas/CanvasModule.swift (canvas-eng)
@MainActor public enum CanvasModule {
    public static func makeServices(
        preferencesStore: PreferencesStore,
        tools: ToolsModuleServices
    ) -> CanvasModuleServices
}

// Sources/System/SystemModule.swift (ui-sys-eng)
@MainActor public enum SystemModule {
    public static func makeServices(
        preferencesStore: PreferencesStore,
        tools: ToolsModuleServices
    ) -> SystemModuleServices
}

// Sources/UI/UIModule.swift (ui-sys-eng)
@MainActor public enum UIModule {
    public static func makeServices(
        preferencesStore: PreferencesStore,
        canvas: CanvasModuleServices,
        tools: ToolsModuleServices,
        system: SystemModuleServices
    ) -> UIModuleServices
}
```

Each engineer should keep their `*Module.makeServices(...)` signature unchanged and return their concrete production service implementations inside the corresponding `*ModuleServices` struct.

---

## 4. Protocol Contracts & Feature Responsibilities

### 4.1 `Sources/Capture/` (`capture-eng`) — `CaptureProtocols.swift`
- **`ScreenCaptureServicing` (`@MainActor`):**
  - Permissions (`CGPreflightScreenCaptureAccess`, `CGRequestScreenCaptureAccess`, `AXIsProcessTrustedWithOptions`), display/window enumeration (`ScreenCaptureKit` / `CGWindowListCopyWindowInfo`).
  - `captureFullscreen(displayID:options:)` — defaults to display containing `NSEvent.mouseLocation`.
  - `captureArea(rect:options:)` — supports `AreaCaptureMode.advanced` (all-displays freeze overlay with `L` magnifying lens, `Z` 10× zoom, `Cmd` slow cursor, `WASD`/arrow nudge, `Shift` square lock, `Space` window switch, `Esc` cancel) AND `AreaCaptureMode.legacy` (live unfrozen overlay); records `lastCapturedRect`.
  - `repeatLastArea(options:)` — immediately recaptures `lastCapturedRect`, or falls back to interactive area capture.
  - `captureActiveWindow(options:)` & `captureAnyWindow(windowID:options:)` — honors all 4 `WindowBackgroundStyle` modes (`.wallpaper`, `.transparent`, `.solidColor(hex:)`, `.trimShadow`).
  - `captureDelayed(seconds:target:options:onTick:)` — non-intrusive countdown pill excluded from capture, `Esc` cancels.
- **`ScrollingCaptureServicing` (`@MainActor`):**
  - `startScrollingCapture(direction:in:options:onStateChange:)` — downward and upward/reverse scrolling, Auto mode (`CGEvent` scroll wheel synthesis at `options.scrollingSpeedLevel` 0..3, overlap template-matching frame stitching, stops at unchanged frames / `scrollingMaxHeight` default 20,000 px / `Esc`) AND Manual mode (`options.manualScrollingMode`).
- **`ScreenUtilityServicing` (`@MainActor`):**
  - Interactive on-screen `startColorPicker(format:)` loupe and `startPixelRuler(unit:)`, plus direct `sampleColor(at:)`.

### 4.2 `Sources/Canvas/` (`canvas-eng`) — `CanvasProtocols.swift`
- **`CanvasRendering` (`Sendable`):**
  - `renderDocument(_:includeBackdrop:downscaleTo1x:)` — full compositing pipeline: non-destructive `cropRect`, `DocumentRotation` (0°/90°/180°/270°), `ExtendedCanvasInsets` (up to 6,000 pt/dir), vector + conceal/spotlight/magnifier/overlay annotations (calling `ToolsModuleServices.imageProcessing`), and `BackdropConfig` (Solid / Colormix Mesh-Vertical-Diagonal-Radial / Image w/ Blur 0..7, all 5 sliders, 10 aspect ratios, Auto-Crop).
  - `renderAnnotations`, `renderBackdrop`, `renderThumbnail`, `computeExtendedCanvasInsets`.
- **`CanvasSessionControlling` (`@MainActor`):**
  - Owns live `ScreenshotDocument`, multi-step `DocumentSnapshot` Undo/Redo stack, active `ToolType`, `AnnotationStyle`, selection rect & nudging (`1 px` / `10 px`), non-destructive `applyCrop` / `resetCrop`, editable `rotateClockwise` / `rotateCounterclockwise` (transforming both image and all annotation geometry!), `rasterize()`, `randomizeHandDrawnSeed()`, `1`–`9` dimness/intensity updates, Counter label override, Ruler→Double-Arrow (`Cmd+Enter`), Image Overlay transparency toggle & Compare GIF export, and Zoom (`Fit`, `100%`, `Selection`, `Q` top-left, `W` bottom-right).
- **`CanvasSessionProviding` (`@MainActor`):**
  - `makeSession(...)` and `makeCanvasView(for:)` returning an interactive `NSView` (AppKit custom drawing view or `NSHostingView`) implementing all 13 tools, live edge-detecting ruler (`1`/`2`/Arrows + Click imprint), Tab/`Shift+Tab`/`C` color shortcuts, `P` PX/PT toggle, Object Snapping guides, pixel grid at `≥400%` zoom, and drag/resize handles.

### 4.3 `Sources/Tools/` (`tools-eng`) — `ToolsProtocols.swift`
- **`OCRServicing` (`Sendable`):**
  - Vision `VNRecognizeTextRequest` (`.accurate`, configurable `primaryLanguage`, `removeLineBreaks` paragraph joining) + `VNDetectBarcodesRequest` (`.qr`), plus `supportedLanguages()`.
- **`ImageProcessingServicing` (`Sendable`):**
  - `applyBlur` (rect/oval, intensity 1–9), `applySmartErase` (content-aware border/patch inpainting), `applyTextConceal` (OCR-targeted `blurText` & `eraseText`).
  - `crop`, `resize` (Lanczos/highQuality & nearestNeighbor), `downscaleTo1x`, `rotate90(clockwise:)`.
  - `detectAutoCropRect` (Backdrop Auto-Crop), `detectElementBounds` (Screen Pixel Ruler edge detection).
  - `samplePixelColor` (`Tab`), `sampleDarkestTextColor` (`Shift+Tab`, 20px neighborhood), `sampleAverageColor` (`C` on selection).
  - `createCompareGIF` (multi-frame animated GIF via `CGImageDestination` with `kCGImagePropertyGIFDictionary`).
  - `shouldPreferPNG` heuristic for `Auto (PNG/JPEG)`.
- **`ImageEncodingServicing` (`Sendable`):**
  - Encodes `Auto (PNG/JPEG)`, `PNG`, `JPEG`, `WebP`, `HEIC` with proper DPI (`144 DPI` Retina vs `72 DPI` downscaled 1×) metadata and quality, Base64 Data URI encoding, and decoding from `Data`/`URL`.

### 4.4 `Sources/UI/` & `Sources/System/` (`ui-sys-eng`) — `UISystemProtocols.swift`
- **`Sources/UI/` (`UIModule`):**
  - `MenuBarManaging`: `NSStatusItem` with template icon, confirmation checkmark flash, full capture/history/preferences menu, and **Library Popover** (quick capture toolbar, live search, 4 layouts, expand/collapse, gallery drag-out).
  - `EditorWindowManaging`: Main Editor window chrome (top instrument toolbar `a/l/r/o/t/d/h/b/s/c/m`, contextual sub-toolbar `svToolbar`, Color Helper + WCAG 2.1/APCA Contrast popover, Zoom popover, Resize/PX-PT popover, Backdrop inspector, Drag-out handle, `Always on top`, `Larger window`, `Esc` copy/save actions), **Quick Preview Thumbnail** (7 action buttons, drag-out, auto vs manual dismissal), **Preferences Window** (exact 4 tabs: `General`, `Save & Export`, `Hotkeys`, `Advanced`), **Uploads Window**, **Custom HUD Notifications**, and **Permission Onboarding Sheet**.
  - `PinnedWindowManaging`: Unlimited borderless always-on-top floating windows (`NSWindow.Level.floating`, all spaces, hover toolbar, scroll zoom, `50%/100%/200%`, `Semi-transparent`, drag-out, double-click to edit).
- **`Sources/System/` (`SystemModule`):**
  - `GlobalHotkeyManaging`: Carbon `RegisterEventHotKey` for all 11 `HotkeyAction`s + `openSystemKeyboardSettings()`.
  - `ExportAndClipboardServicing`: Copy PNG+TIFF to `NSPasteboard`, Copy Base64, Save using `FilenameTemplateEngine`, Save As preserving explicit extensions, `NSFilePromiseProvider` drag-out, `NSPrintOperation`, `NSSharingServicePicker`.
  - `S3UploadServicing`: AWS Signature Version 4 HTTPS upload, Keychain secret storage (`SecItem*`), upload log persistence.
  - `SessionHistoryServicing`: Editable ring buffer (`Restore Previous Pic` / `Go to Next Pic`) keeping vector annotations intact.
  - `CaptureLibraryServicing`: Scans configured save folder + manages history/search.
  - `URLCommandRouting`: Full `jiest://` parser & dispatcher with `?then=` chaining and `enableDeeplinks` security gate.
  - `LaunchAtLoginManaging`: `SMAppService.mainApp`.

---

## 5. Coordinate System & Shared Model Conventions

- **Document Canonical Coordinates:** All `AnnotationKind` geometry (`CGPoint`, `CGRect`) and `ScreenshotDocument.cropRect` are stored in **base image physical pixel coordinates with a top-left origin** `(0, 0)` at top-left, `(width, height)` at bottom-right.
- **Logical Points vs Pixels:** Convert via `document.scaleFactor` (`points = pixels / scaleFactor`). Always inspect `MeasurementUnit` (`.pixels` vs `.points`, toggled via `P`) when displaying user-facing dimensions.
- **Non-Destructive Pipeline:** `cropRect`, `rotation`, `extendedCanvas`, `backdrop`, and `annotations` remain non-destructive until the user explicitly invokes `Rasterize (Cmd+Shift+R)` or exports a flattened bitmap.
- **Colors & Contrast:** Use `BSColor`, `ColorCopyFormat` (`HEX`, `HEX (no #)`, `RGB`, `RGBA`, `HSL`, `OKLCH`, `SwiftUI`), and `ColorContrastCalculator` (WCAG 2.1 & APCA) from `Sources/Core/Models/GeometryTypes.swift`.
- **Filenames:** Use `FilenameTemplateEngine` (`JIEST-%Y%m%d-%H%M%S`, `strftime` + `%Q`, `%n`, `%t`, `%w`, `%h`, automatic `-1`/`-2` deduplication).

---

## 6. Swift 6 Concurrency & Testing Conventions

- The project compiles with `SWIFT_VERSION = 6.0` and `SWIFT_STRICT_CONCURRENCY = complete`. **Zero concurrency warnings** is a merge/verification gate.
- **Actor Isolation Rules:**
  - All AppKit/SwiftUI controllers, windows, menus, and `CanvasSessionControlling` / `ScreenCaptureServicing` / `AppCoordinator` live on `@MainActor`.
  - All pure compute / I/O / Vision / CoreImage / Codec services (`CanvasRendering`, `OCRServicing`, `ImageProcessingServicing`, `ImageEncodingServicing`, `S3UploadServicing`, `CaptureLibraryServicing`) are `Sendable` (stateless `struct` or `actor`).
  - All data models crossing async boundaries (`CaptureResult`, `ScreenshotDocument`, `Annotation`, `BackdropConfig`, `AppPreferences`, `OCRResult`, `BSColor`, `URLCommand`) are `Sendable` value types.
- **Test Host Safety:** `JiestTests` runs hosted inside `Jiest.app`. `AppDelegate.isRunningUnitTests` checks `ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil` and runs `coordinator.start(isUnitTestHost: true)` so tests never install status items, register global hotkeys, or pop TCC permission prompts.
- **`@MainActor XCTestCase` Setup/Teardown:** In Swift 6, synchronous `setUp()` / `tearDown()` are `nonisolated`. Always write `override func setUp() async throws` and `override func tearDown() async throws` on `@MainActor` test classes to avoid actor-isolation warnings.
- **Isolated `UserDefaults`:** Always construct `PreferencesStore(userDefaults: UserDefaults(suiteName: "com.jiest.tests.\(UUID().uuidString)")!)` in unit tests and clean up with `removePersistentDomain(forName:)` in `tearDown()`.

---

## 7. Build, Test & Run Commands

All commands work out of the box with ad-hoc signing (`CODE_SIGN_IDENTITY = "-"`, no Apple Developer Team required).

```bash
# Regenerate Jiest.xcodeproj (only needed if project.yml changes)
xcodegen generate

# Build Debug app
xcodebuild -project Jiest.xcodeproj -scheme Jiest -configuration Debug build

# Run full XCTest suite
xcodebuild -project Jiest.xcodeproj -scheme Jiest -configuration Debug test

# Convenience wrapper (runs xcodegen generate + xcodebuild)
./scripts/build.sh build
./scripts/build.sh test
./scripts/build.sh all
./scripts/build.sh clean
```

### Launching the Built App Locally
```bash
open "$(xcodebuild -project Jiest.xcodeproj -scheme Jiest -configuration Debug -showBuildSettings | awk '/BUILT_PRODUCTS_DIR =/{print $3}')/Jiest.app"
```
