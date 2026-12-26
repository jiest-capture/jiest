**English** | [简体中文](README.zh-CN.md)

# Jiest

![Jiest-logo.png](https://avatars.githubusercontent.com/u/368960197)

**Jiest** is a native macOS screenshot, screen recording, pixel measurement & color picking, non-destructive vector annotation, background beautification, and local visual indexing workflow utility built with **Swift 6** (`SWIFT_STRICT_CONCURRENCY = complete`) and a hybrid **AppKit + SwiftUI** architecture. Designed for **macOS 14.0+**, all image processing and visual recognition run **100% offline on-device**.

---

## Highlights

- **All-Scenario Native Capture & Recording**: Powered by `ScreenCaptureKit` for fullscreen, enhanced frozen area, active/any window (4 background styles), delayed countdown, bi-directional scrolling capture (up to `20,000 px`), canvas append capture, and screen recording with a floating control HUD.
- **Capture Stack & Cross-App / Browser Batch Upload**: Enable Capture Stack mode to take multiple screenshots continuously without interruption. Drag the floating stack window directly into native apps (WeChat, Feishu/Lark, DingTalk, Slack, Finder, etc.) or smart-inject into single/multi-file web upload fields in Safari, Chrome, Edge, and Arc.
- **Non-Destructive Vector Canvas & Backdrop Beautification**: Non-destructive crop, 90° rotation (keeping annotations vector-editable), 6,000 pt auto-expanding canvas, Colormix mesh/linear/radial gradients & wallpaper backdrops, 10 aspect ratios, and smart auto-trim.
- **Rich Annotation & Smart Privacy Redaction**: Includes Bézier curves/freehand arrows, shapes, inline text, highlighter, step counters, magnifier, pixel ruler, spotlight, image overlay, and Compare GIF generator; supports Gaussian blur, HD pixelation, smart content erase, OCR text redaction, and automated private key / API key / PII redaction.
- **Local Visual Search & Spotlight Integration**: Combines an SQLite capture library, on-device Vision OCR, semantic visual indexing, and Core Spotlight to search captures by text, source app, or visual semantics.
- **Offline OCR, Translation & Color Accessibility**: Built-in Apple Vision multilingual text & QR code recognition, selection translation, 7 color copy formats (including `OKLCH` and `SwiftUI`), and real-time **WCAG 2.1 / APCA (`Lc`)** contrast checking.
- **Deep System Integration**: Global hotkeys with one-click macOS system screenshot hotkey (`⇧⌘3` / `⇧⌘4` / `⇧⌘5`) conflict takeover & restore, unlimited pinned windows, S3-compatible & custom Webhook uploads (secrets stored in Keychain), App Intents, settings import/export, instant Simplified Chinese / Traditional Chinese / English switching without restart, and `jiest://` URL Scheme automation.

---

## Features

### 1. Screen Capture, Recording & Measurement (`Sources/Capture/`)

- **Fullscreen & Area Capture**: Enhanced frozen mode (`L` toggles magnifier, `Z` enables 10× pixel zoom, `Cmd` slow cursor precision, `WASD`/arrow keys for `1 px` or `Shift` + `10 px` nudging, `Space` switches to window picking) and classic live mode.
- **Window & Area Compositing**: Active/any window capture (transparent, desktop wallpaper, solid color, or cropped shadow backgrounds) and area markup compositing (`AreaMarkupCompositor`).
- **Bi-Directional Scrolling & Delayed Capture**: Downward/upward scrolling capture (4 auto-scroll speeds or permission-free manual mode, sub-pixel stitching up to `20,000 px`) and `3s` / `5s` / `10s` or custom `1–60s` countdowns.
- **Screen Recording & Screen Utilities**: Floating recording control HUD, standalone screen color loupe, and edge-snapping pixel ruler (`PX` / `PT`).

### 2. Non-Destructive Canvas, Tools & On-Device AI (`Sources/Canvas/`, `Sources/Tools/`)

- **Vector Canvas & Command Palette**: Non-destructive crop/rotate, command palette (`EditorCommandSurfaces`), vector PDF export, and Compare GIF generation.
- **Smart Tools & Redaction**: Smart content erase (`SmartEraseEngine`), subject lift (`SubjectLiftEngine`), selection translation (`SelectionTranslator`), and multi-rule sensitive entity detection (`SensitiveEntityScanner`: API keys, JWTs, private key blocks, emails, phone numbers, ID cards, credit cards, IPs, faces, etc.).
- In **Settings → Privacy → Smart Privacy Redaction**, turn on **Use local Rust Presidio engine** and select the categories to mask. This optional pass runs in the editor, Quick Preview and automatic redaction. Enable **Automatically redact screenshots** separately for capture-time masking. See the [detection scope](Rust/presidio-kernel/README.md).
- **Chinese AI recognition** is a separate, opt-in setting for names, organizations and detailed addresses. The local model exits after 60 seconds of inactivity. Release packages omit the research-only weights by default. See [benchmarks and research build instructions](docs/hanlp-benchmark.md).
- **Color & Accessibility**: Press `Tab` in the editor to copy the hovered pixel color, `Shift+Tab` to pick the darkest text color within 20 px, and `C` to copy the selection average color, with live **WCAG 2.1 / APCA (`Lc`)** contrast scores.

### 3. Local Library Indexing, Cloud Upload & Automation (`Sources/System/`, `Sources/UI/`)

- **SQLite Library & Dual-Engine Search**: Combines `LibrarySQLiteStore`, `SemanticVisualIndexer`, `CoreSpotlightIndexer`, and `OCRRedactionGateway` (automatically redacts sensitive entities before indexing and can exclude apps like password managers).
- **Cloud Upload Router**: S3-compatible object storage (AWS S3 / Cloudflare R2 / MinIO / Aliyun OSS with AWS SigV4 signing and Keychain secret storage) and custom Webhook uploads.
- **Preferences Search & Portability**: Instant keyword search across settings (`PreferencesSearch`) and configuration export/import (`PreferencesPortability`).
- **App Intents & `jiest://` Deep Links**: Shortcuts integration and `jiest://grab/...?then=copy,save,pin,upload` workflows (opt-in under *Preferences → Advanced*).

---

## Requirements & Build

### Requirements

- **OS**: macOS 14.0 (Sonoma) or later
- **Toolchain**: Xcode 16.0+ (Swift 6)
- Building from source requires [Rust](https://rustup.rs/) 1.88+ and Cargo. Xcode builds the static library automatically. The app runs without a Rust installation.
- **Project Generator**: [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- **Code Signing**: Defaults to local ad-hoc signing (`CODE_SIGN_IDENTITY='-'`), requiring no paid Apple Developer team to build and run.

### Build & Test

```bash
# Install both targets for universal Release or DMG builds
rustup target add aarch64-apple-darwin x86_64-apple-darwin

# Test the on-device detector independently
cargo test --locked --manifest-path Rust/presidio-kernel/Cargo.toml

# Generate Jiest.xcodeproj and build Debug
./scripts/build.sh build

# Run XCTest in the background with a private clipboard and no global shortcuts.
# Defaults to TestOptimized (-O). Use CONFIGURATION=Debug for debugging.
./scripts/build.sh test

# Benchmark scrolling with isolated test builds and synthetic frames. See JIEST_SCROLL_METRICS.
./scripts/build.sh benchmark
CONFIGURATION=Release ./scripts/build.sh benchmark

# Build and run all unit tests
./scripts/build.sh all

# Build Release configuration
CONFIGURATION=Release ./scripts/build.sh build

# Clean build artifacts
./scripts/build.sh clean
```

Launch the Debug build:

```bash
open .build/DerivedData/Build/Products/Debug/Jiest.app
```

### Local Install & DMG Packaging

```bash
# Sign and install to /Applications/Jiest.app (auto-detects Keychain identity or falls back to ad-hoc)
./scripts/install.sh

# Enter x.y.z once for both arm64 and x86_64 Release DMGs in .build/dist/
./scripts/package-dmg.sh

# Skip the prompt with --version or DMG_VERSION
./scripts/package-dmg.sh --version 1.2.3

# Package a single architecture (arm64, x86_64/x64, or universal)
./scripts/package-dmg.sh --arch x86_64

# Package with Apple notarization (requires pre-configured notarytool keychain profile)
./scripts/package-dmg.sh --notarize-profile <keychain-profile>
```

The version applies to the packaged app, helper, and default DMG filenames for this run only. Packaging leaves `project.yml` and any app supplied with `--app` unchanged.

### macOS Permissions

1. **Screen Recording**: Required for screen, window, area, scrolling capture, screen recording, and color/ruler tools.
2. **Accessibility (Optional)**: Used for auto-scroll event synthesis and browser viewport detection (manual scrolling does not require it).
3. **Automation / Apple Events (Optional)**: Used to coordinate tab upload queues when dragging multi-image stacks into single-file browser inputs.

---

## `jiest://` URL Scheme Examples

- `jiest://show` — Focus the editor window
- `jiest://settings?tab=general|capture|recording|editor|saveAndExport|hotkeys|privacy|advanced` — Open a specific preferences tab
- `jiest://grab/fullscreen?then=copy,save,pin` — Capture fullscreen and chain copy, save, and pin
- `jiest://grab/area` · `jiest://grab/window` · `jiest://grab/scrolling` · `jiest://grab/delayed=5`
- `jiest://ocr` — Select an area and run offline OCR / QR recognition
- `jiest://load/clipboard` · `jiest://load/file?path=/abs/path/to/image.png`

---

## Project Structure

```text
.
├── Config/                  # Info.plist and entitlements
├── Resources/               # Assets.xcassets and en / zh-Hans / zh-Hant localizations
├── Rust/presidio-kernel/    # On-device recognition, OCR mapping, C bridge and tests
├── Sources/
│   ├── App/                 # App entry point (main.swift, AppDelegate, AppBootstrap)
│   ├── Core/                # Domain models, protocols, preferences store, L10n, logging
│   ├── Capture/             # ScreenCaptureKit backend, recording, area/window/scrolling, ruler/loupe
│   ├── Canvas/              # Non-destructive vector session, interactive canvas, renderers, vector PDF
│   ├── Tools/               # Blur/pixelate, smart erase, subject lift, Vision OCR, translation, redaction
│   ├── System/              # Hotkeys, SQLite store, semantic/Spotlight indexing, redaction gateway, uploads, URL router
│   └── UI/                  # Editor, menu bar, capture stack, pinned windows, recording HUD, preferences
├── Tests/JiestTests/        # Modular XCTest unit test suites
├── docs/                    # ARCHITECTURE.md, SPEC.md, I18N_KEYS.md, UPGRADE_PLAN.md
├── scripts/                 # build.sh, install.sh, package-dmg.sh
├── website/                 # Project landing page (HTML / CSS / JS / SVG)
└── project.yml              # XcodeGen specification
```

## Documentation

- [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) — Modular architecture, protocol contracts, and Swift 6 concurrency conventions
- [`docs/SPEC.md`](docs/SPEC.md) — Feature specifications and test acceptance matrix
- [`docs/I18N_KEYS.md`](docs/I18N_KEYS.md) — Dynamic `L10n` localization architecture and key reference
- [`docs/UPGRADE_PLAN.md`](docs/UPGRADE_PLAN.md) — Architecture evolution and feature roadmap

## License

This project is licensed under the [MIT + NO CLAUDE License (MITNC-1.0)](LICENSE).
