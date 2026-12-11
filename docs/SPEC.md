# Jiest — Exhaustive Feature Specification

**Document Owner:** `spec-researcher`  
**Target Platform:** macOS 14.0+ (Apple Silicon & Intel, native Swift 6 + AppKit / SwiftUI hybrid)  
**Baseline:** Native macOS screenshot capture, annotation, OCR, and export utility specification (all features unlocked out of the box, with no licensing/DRM/nag screens), plus clean support for modern formats (`WebP`, `HEIC`, `Base64` copy) and native macOS sharing.

---

## Table of Contents

1. [Architecture & Module Ownership Map](#1-architecture--module-ownership-map)
2. [Capture Modes & Screen Acquisition](#2-capture-modes--screen-acquisition)
3. [Screen Inspection Utilities (Ruler, Color Picker, Contrast)](#3-screen-inspection-utilities-ruler-color-picker-contrast)
4. [Editor Window, Canvas, Navigation & Transforms](#4-editor-window-canvas-navigation--transforms)
5. [Annotation & Manipulation Tools](#5-annotation--manipulation-tools)
6. [Backdrop / Beautifier Tool](#6-backdrop--beautifier-tool)
7. [OCR Text & QR Code Recognition](#7-ocr-text--qr-code-recognition)
8. [Floating Pinned Windows](#8-floating-pinned-windows)
9. [Quick Preview Thumbnail Overlay](#9-quick-preview-thumbnail-overlay)
10. [Menu Bar, Library Popover & Session History](#10-menu-bar-library-popover--session-history)
11. [Export, File Formats, Filename Templates, Retina Scaling & Upload](#11-export-file-formats-filename-templates-retina-scaling--upload)
12. [Global Hotkeys & URL Scheme API](#12-global-hotkeys--url-scheme-api)
13. [Preferences Window & Default Values](#13-preferences-window--default-values)
14. [Complete Keyboard Shortcut & Menu Reference](#14-complete-keyboard-shortcut--menu-reference)
15. [Edge Cases & Permissions Handling](#15-edge-cases--permissions-handling)
16. [Concrete Verification Checklist (For Verifier)](#16-concrete-verification-checklist-for-verifier)

---

## 1. Architecture & Module Ownership Map

| Feature Area | Primary Module(s) |
|---|---|
| Fullscreen, Area, Repeat, Window, Delayed, Scrolling, Append capture; Screen Freeze overlay | `Sources/Capture/` |
| Document model, Canvas view, Zoom/Pan, Selection/Crop, Extended Canvas, Rotation, Rasterize, Backdrop renderer, Undo/Redo, Snapping, Overlay rendering | `Sources/Canvas/` |
| All 12 Annotation/Manipulation tools (Arrow, Line, Rect, Oval, Text, Freehand, Highlighter, Conceal/Blur/Smart Erase, Spotlight, Counter, Magnifier, Ruler), Image Overlay & Compare GIF, Vision OCR & QR, Color Picker & WCAG/APCA Contrast | `Sources/Tools/` |
| Editor Window & Toolbars, Backdrop Inspector, Pin Window, Quick Preview Thumbnail, Menu Bar & Library Popover, Preferences Window, Custom HUD Notifications, Onboarding/Permissions | `Sources/UI/` |
| Global Hotkey Manager, URL Scheme Router (`jiest://`), File/Clipboard/Base64/Drag-out/Print/Share/S3 Export, Filename Template Engine, Session History Store, Launch at Login | `Sources/System/` |
| Shared `Sendable` Models, Preferences Store, Tool/Capture/Export Protocols, AppCoordinator | `Sources/Core/`, `Sources/App/` |

---

## 2. Capture Modes & Screen Acquisition

All screen capture operations require macOS **Screen Recording** permission (`ScreenCaptureKit` / `CGWindowListCreateImage`). Automatic scrolling capture additionally requires **Accessibility** permission (`AXIsProcessTrusted`) to synthesize scroll wheel events.

### 2.1 Fullscreen Capture
- **Behavior:** Immediately captures the entire display where the **mouse cursor is currently located** (multi-monitor aware; v1.10 behavior).
- **Retina:** Captures at native display backing scale factor (e.g., `2.0` on Retina displays, preserving 144 DPI metadata unless downscaled on save).
- **Post-capture:** Executes configured `After screenshot` actions (`Show`, `Copy`, `Save`) or URL `?then=` override.

### 2.2 Area Capture (Advanced & Legacy Modes)
- **Advanced Area Capture (Default, v1.10):**
  - Instantly **freezes** all active displays on trigger so transient UI states (hover menus, tooltips, animations) are preserved during selection.
  - Displays full-bleed precision crosshair cursor, dimmed backdrop outside the dragged selection rectangle, and a floating dimension readout (`W × H px` or `pt`, toggleable with `P`).
  - **Interactive Controls during Area Selection:**
    - **Click + Drag:** Define rectangular selection area.
    - **Hold `Shift`:** Constrain selection to a `1:1` square aspect ratio.
    - **Press `L`:** Toggle circular **Magnifying Lens** around the cursor showing individual pixels and pixel color under the crosshair.
    - **Hold `Z`:** Engage **10× Fullscreen Zoom** centered around the cursor for pixel-exact boundary picking.
    - **Hold `Cmd`:** Engage **Cursor Slowdown** (fine precision movement, e.g., ~0.25× pointer velocity).
    - **`WASD` or Arrow Keys (`↑↓←→`):** Nudge cursor / selection edge by `1 px` per press (with `Shift`: `10 px`).
    - **Press `Space`:** Switch seamlessly into **Any Window** hover selection mode (highlights window under cursor; click captures that window with configured Window Background style).
    - **Press `Esc` or Right-click:** Cancel capture cleanly with no side effects.
  - **Release Mouse:** Completes capture and routes to `After Area Crop, show:` (`Editor` or `Thumbnail`), plus configured `Copy` / `Save` actions. Also records the captured screen `CGRect` as `lastAreaRect` for Repeat Area Capture.
- **Legacy Area Capture (Toggleable in Settings):** Live (unfrozen) screen overlay crosshair selection for users preferring real-time screen updates while selecting.

### 2.3 Repeat Area Capture
- **Behavior:** Immediately re-captures `lastAreaRect` on the same display without showing selection crosshairs.
- **Edge Case:** If no prior area capture exists in the current session/stored preferences, falls back gracefully to launching standard Area Capture (with a brief HUD hint).

### 2.4 Window Capture (Active Window & Any Window)
- **Active Window Capture:** Immediately captures the frontmost non-Jiest application window.
- **Any Window Capture:** Displays interactive window highlight overlay as the cursor hovers across visible windows on any display (including menus, sheets, and floating palettes); clicking captures the highlighted window; `Esc` cancels.
- **Window Screenshot Background Modes** (configured in Preferences → General):
  1. **Wallpaper:** Composites the captured window (with native shadow) over the desktop wallpaper region behind the window.
  2. **Transparent (Default):** Captures window with native macOS drop shadow over transparent alpha channel (`PNG`).
  3. **Solid Color:** Composites window + shadow over a uniform solid color background specified by hex value (default `#C4C6C8`, user-editable).
  4. **Trim Shadow:** Captures tight window bounds (`kCGWindowImageBoundsIgnoreFraming`) with drop shadow stripped, retaining rounded window corners over transparency.

### 2.5 Delayed / Timed Capture
- **Default Delay:** `3` seconds (configurable custom duration via menu presets `3s / 5s / 10s` or URL scheme `jiest://grab/delayed=<seconds>`).
- **UI:** Shows a compact non-intrusive floating countdown pill (`3`, `2`, `1`) in screen corner (excluded from capture); pressing `Esc` cancels the timer.
- **Trigger:** When countdown reaches `0`, triggers Area Capture (or Fullscreen/Window per invoked mode; default freezes screen for Area Capture so dropdown menus/hover states remain frozen!).

### 2.6 Scrolling Capture (Down & Reverse/Up, Auto & Manual)
- **Selection Step:** User drags/selects the scrollable region (or clicks inside a scrollable window). Jiest detects the target region rect on screen.
- **Directions:**
  - **Scrolling Capture (Down):** Scrolls content downward and stitches newly revealed bottom regions.
  - **Scrolling (Up) / Reverse:** Scrolls content upward (e.g., chat logs like Slack/Messages) and prepends newly revealed top regions.
- **Auto Mode (Default):**
  - Displays a live floating HUD overlay next to the capture region showing stitched height (`e.g., 1420 × 4820 px`), progress bar against `maxHeight`, and `Stop (Esc)` button.
  - Synthesizes smooth scroll wheel events (`CGEvent(scrollWheelEvent2Source:...)`) at the center of the capture region at the configured **Scrolling screenshot speed** (`0` = Slowest, `1` = Slow, `2` = Normal [default], `3` = Fast). Respects `Scrolling capture: Reverse scroll direction` preference for inverted scroll setups.
  - Captures sequential frames, aligns consecutive frames using overlap template matching / vertical strip correlation (ignoring fixed sticky headers/footers where possible), and stitches non-overlapping slices seamlessly.
  - Automatically stops when: (a) two consecutive scroll steps produce zero visual change (bottom/top reached), (b) total height reaches **Scrolling screenshot max height** (default `20,000 px`, configurable), or (c) user presses `Esc` or clicks `Stop`.
- **Manual Mode** (toggleable in Preferences or via `jiest://settings/scrolling/manual/enable`):
  - Jiest does not synthesize scroll events; instead it monitors frames continuously while the user manually scrolls via trackpad/mouse wheel.
  - HUD shows live stitched height and `Done (Enter)` / `Cancel (Esc)` controls.
  - Designed for non-standard scrollable apps (Terminal, VS Code, Electron apps, or systems using MOS/Scroll Reverser).

### 2.7 Add Capture / Append (`Add Capture`)
- Accessible from `Draw → Add Capture`, Editor toolbar, or `jiest://grab/append`.
- Temporarily hides the Editor window, runs Area Capture, restores the Editor window, and inserts the newly captured image onto the current canvas as an editable **Image Overlay** layer (positioned neatly adjacent to or centered over the current image so the user can align, compare, or arrange multi-screenshot collages using extended canvas).

### 2.8 Open from Clipboard & Open File
- **Open From Clipboard (`Cmd+Shift+V` in app, or Global Hotkey, or `jiest://load/clipboard`):** Loads `NSImage` / `PNG` / `TIFF` / `JPEG` image data from `NSPasteboard.general` into a new Editor document. If clipboard contains a valid image file URL, loads that image. Shows subtle HUD warning if clipboard contains no image.
- **Open File (`Cmd+Shift+O` or `jiest://load/file`):** Opens `NSOpenPanel` supporting `PNG`, `JPEG`, `GIF`, `WebP`, `HEIC`, `TIFF`, `BMP`. Also supports opening images via macOS "Open With Jiest" (`CFBundleDocumentTypes`) and drag-and-drop onto the editor/menu bar icon.

---

## 3. Screen Inspection Utilities (Ruler, Color Picker, Contrast)

### 3.1 Screen Pixel Ruler (Edge-Detecting Measurement Tool)
- **Triggering inside Editor:**
  - Hold **`1`** (or **`↑` / `↓`** arrow keys) and move mouse over the image: casts vertical rays upward and downward from cursor to the nearest significant color/luminance edge boundaries and draws a live vertical measurement guide with pixel/point span label.
  - Hold **`2`** (or **`←` / `→`** arrow keys) and move mouse: casts horizontal rays leftward and rightward to detect horizontal element distances/margins/widths.
  - Simultaneous vertical + horizontal cross-measurement supported when toggling between axes.
- **Units Toggle (`P` or `PX`/`PT` segmented control):**
  - **`PX`:** Physical pixel dimensions of the underlying bitmap.
  - **`PT`:** Logical macOS points (`px / backingScaleFactor`, e.g., `px / 2` on Retina 2× displays).
- **Imprinting:** Clicking while the live ruler is displayed **stamps (imprints)** the measurement as a persistent editable **Ruler Annotation** on the canvas.
- **Power Feature (`Cmd+Enter`):** When a Ruler annotation is selected, pressing `Cmd+Enter` converts it into a clean **double-sided dimension arrow** (`↔` / `↕`) retaining its exact endpoints.
- **Selection Size Imprint:** With a rectangular selection active, clicking the toolbar `Selection Size` button (`20-selectionsize-lite-sf`) stamps the selection's `W × H` dimension callout directly onto the canvas.

### 3.2 Color Picker & Color Inspector
- **Toolbar Live Swatch (`viewInfoGroup`):** Always displays the color swatch box (`boxColor`) and formatted color string (`labelColor`, e.g. `#FFFFFF`) of the pixel currently under the cursor on the canvas.
- **3 Quick-Copy Color Actions** (in the Color Helper popover):
  1. **Copy Pixel Color (`Tab`):** Hover over any pixel on the canvas and press `Tab` to copy its color code in the active Color Format to clipboard (with HUD confirmation).
  2. **Copy Text Color (`Shift+Tab`):** Samples the **darkest/most-contrasting foreground color** within a `20 × 20 px` neighborhood around the cursor (ideal for picking antialiased glyph color without zooming to 1600%) and copies it to clipboard.
  3. **Copy Average Color (`C` with active selection):** Computes the mean RGB color across all pixels inside the current rectangular selection and copies it to clipboard.
- **Color Format Selector (`ddlColorFormat` inside Color Helper popover):**
  - `HEX` (e.g., `#1E90FF`)
  - `HEX (no #)` (e.g., `1E90FF`)
  - `RGB` (e.g., `rgb(30, 144, 255)`)
  - `HSL` (e.g., `hsl(210, 100%, 56%)`)
  - `OKLCH` (e.g., `oklch(0.66 0.19 253)`) *(v1.8+)*
  - `SwiftUI` (e.g., `Color(red: 0.12, green: 0.56, blue: 1.0)`)

### 3.3 Color Contrast Checker (WCAG 2.1 & APCA)
- **Trigger:** When two colors are sampled or when inspecting text over background (e.g., hovering/selecting foreground & background colors inside the Color Helper popover or clicking color swatch to lock foreground/background pair).
- **Standards Supported:**
  - **WCAG 2.1 Contrast Ratio:** Displays ratio (`e.g., 7.42:1`) with pass/fail indicators for **AA Normal (4.5:1)**, **AA Large (3.0:1)**, and **AAA (7.0:1)**.
  - **APCA (Accessible Perceptual Contrast Algorithm, v1.8+):** Displays perceptual lightness contrast (`Lc`, e.g., `Lc 82`) with readability level guidance.
  - **Toggle:** **`Option`-click** on the contrast readout switches between **WCAG 2.1** and **APCA**.

---

## 4. Editor Window, Canvas, Navigation & Transforms

### 4.1 Editor Window Chrome & Layout
- **Window Behavior:**
  - Resizes smartly to fit the captured screenshot with comfortable chrome margins (respects `Larger window` preference in Advanced settings).
  - Respects `Always on top` preference (`NSWindow.Level.floating` vs `.normal`).
  - Pressing `Esc`:
    - If a tool or annotation is selected, first deselects/exits active tool edit mode.
    - If nothing is selected, hides/closes the Editor window and automatically executes `Action when hiding with Esc` (`Copy Image` and/or `Save Image` if checked in Preferences → Advanced).
- **Top Main Toolbar (`toolbarMain`):**
  - **Left/Center — Drawing Instruments (`toolbarInstruments`):** Quick-select icon buttons with hover tooltips & single-key badges:
    - Arrow (`a`), Line (`l`), Rectangle (`r`), Oval (`o`), Text (`t`), Freehand (`d`), Highlighter (`h`), Blur/Erase (`b`), Spotlight (`s`), Counter (`c`), Magnifier (`m`), Backdrop, Add Capture.
  - **Contextual Selection Actions (`scSelectionButtons`, shown when a canvas selection exists or via toolbar):**
    - `Crop` button (`Enter`)
    - Adjust / Backdrop (`20-adjust-lite`)
    - Resize (`20-resize`)
    - OCR (`20-ocr-sf`)
    - Imprint Selection Size (`20-selectionsize-lite-sf`)
    - Quick Erase/Blur Selection (`20-erase-lite-sf`)
    - Reset Selection (`20-reset-lite`)
  - **Info Group (`viewInfoGroup`):**
    - **Color Box** (`boxColor` + `labelColor` + `"Tab to copy"`) → Click opens Color Helper & Contrast popover (`ctrlHelperColor`).
    - **Zoom Box** (`labelZoom` e.g. `100%`) → Click opens Zoom popover (`ctrlHelperZoom`, zoom in/out/fit/100%).
    - **Size Box** (`labelSize` e.g. `2560×1440px`, `labelSizeDescription` `"Image Size"` / `"Selection Size"`) → Click opens Size/Pixels-vs-Points & Resize popover (`ctrlHelperPixels`).
  - **Right — Export & Window Actions (`scExportButtons` + `btnDragOut`):**
    - Copy Image (`20-copy-lite`)
    - Save Image (`20-save-lite`)
    - Pin to Screen (`20-pin-lite-sf`)
    - Upload / Share (`20-upload-lite`)
    - Drag-out Handle (`btnDragOut` / `20-dragger`): click-and-drag directly out of the window into Finder, Slack, Browser, Notion, Xcode, etc. via `NSFilePromiseProvider`.
- **Contextual Sub-Toolbar (`svToolbar`):** Slides/switches dynamically below or inline with the top toolbar whenever an annotation tool or selected object is active:
  - Back/Deselect button (`20-back-lite-sf`)
  - Color Picker swatch button (`btnColor`, preset palette + full `NSColorPanel` custom colors)
  - Size / Stroke / Font / Intensity slider (`sliderSize`: `0.0` to `7.0`, `8` discrete tick marks, default `2.0`)
  - Tool-specific controls (`scLineType`, `scArrowType`, `btnArrowStyle`, `scConcealType`, `scRulerPixels`, `scFill`, `scShape`, `scShapeCorrection`, Hand-Drawn toggle, `btnTransparency`, `btnGIF`).

### 4.2 Zoom, Pan & Precision Selection Navigation
- **Zoom Controls:**
  - `Cmd++` / `Cmd+=` — Zoom In
  - `Cmd+-` — Zoom Out
  - `Cmd+1` — Zoom to Fit
  - `Cmd+0` — Zoom to 100% (1:1 physical pixels or logical points)
  - `Cmd+2` — Zoom to Selection
  - `Ctrl+Cmd+F` — Enter / Exit Full Screen
  - **Mouse Wheel / Trackpad Pinch:** Smooth zoom centered on cursor position (respects `Zoom with mouse wheel: Reverse scroll direction` preference).
  - **Pixel Grid:** At zoom levels `≥ 400%` (up to `1600%`), renders subtle hairline 1px grid lines for pixel-exact inspection and alignment.
- **Precision Selection Corner Zoom:**
  - **`Q`:** Zooms closely into the **Top-Left corner** of the active selection for pixel-perfect corner dragging.
  - **`W`:** Zooms closely into the **Bottom-Right corner** of the active selection.
- **Selection Keyboard Nudging:**
  - **Arrow keys (`↑↓←→`):** Move selection box by `1 px` (hold `Shift`: `10 px`).
  - **`Cmd + Arrow keys`:** Resize selection box edge by `1 px` (hold `Shift`: `10 px`).
  - **`Cmd+A`:** Select all annotations (or full canvas).

### 4.3 Non-Destructive Crop, Extended Canvas, Resize, Rotate & Rasterize
- **Non-Destructive Crop:**
  - Drag a selection rectangle on the canvas (when no drawing tool is active) and press `Enter` or click `Crop`.
  - Original image pixels outside the crop rect remain preserved in document state until flattened.
  - **`Edit → Reset Crop`:** Restores full original uncropped image bounds immediately.
- **Extended Canvas (v1.10):**
  - Moving or drawing annotations beyond the base screenshot edges automatically expands the logical exportable canvas by up to **`6,000 pt` in each direction** (top, bottom, left, right) over a transparent or backdrop-filled canvas.
- **Resize Image Popover (`ctrlHelperPixels`):**
  - Quick scale presets (`scSizes`): `25%`, `33%`, `50%`, `1×`, `2×`, `4×`.
  - Linked aspect-ratio `Width × Height px` numeric text fields (`txtWidth`, `txtHeight`).
  - `Show Size in Logical Points` switch (`swPixelsPoints`, shortcut `P`).
  - `Resize` button applies high-quality Lanczos/bicubic resampling (with clear undo snapshot / warning).
- **Image Rotation (v1.10):**
  - `Edit → Rotate Clockwise` (`90° CW`) and `Edit → Rotate Counterclockwise` (`90° CCW`).
  - Rotates both the base image AND every annotation's geometry/coordinates so **all annotations remain 100% vector-editable** after rotation.
- **Rasterize (Merge) Image (`Cmd+Shift+R`):**
  - Flattens crop, rotation, backdrop, and all current annotations into a single new base bitmap layer, clearing the annotation vector array (undoable via `Cmd+Z`).

### 4.4 Undo / Redo & Object Snapping
- **Undo (`Cmd+Z`) / Redo (`Cmd+Shift+Z`):** Full multi-step undo stack covering annotation creation, movement, property changes, deletion, crop/uncrop, rotation, backdrop changes, resize, and rasterize.
- **Object Snapping (`Draw → Snap to Objects`, v1.9):** Toggleable smart alignment guides that snap moving/resizing annotations to canvas edges, canvas centerlines, and other annotations' edges/centers.

---

## 5. Annotation & Manipulation Tools

Every annotation object is vector-editable (re-selectable, movable, resizable via control handles, copy/pasteable via `Cmd+C`/`Cmd+V`, deletable via `Delete`/`Backspace`, style-editable via the contextual sub-toolbar, and undoable).

| # | Tool | Shortcut | Sub-Toolbar Controls & Behavior |
|---|---|---|---|
| 1 | **Arrow** | `a` | • **Arrow Type (`scArrowType`):** `[0]` Tapered Filled Shape (`16-arrow-shape`), `[1]` Stroked Line Arrow (`16-arrow-line`), `[2]` Double-Headed Arrow (`16-arrow-double`).<br>• **Curved / Arch Bending (v1.9):** Every arrow displays a midpoint control handle; dragging it bends the arrow smoothly into a quadratic Bézier arch.<br>• **Arrow Style Toggle (`btnArrowStyle`):** Alternates head style / outline shadow.<br>• **Hand-Drawn Style (v1.9):** Organic sketchy stroke rendering; press **`Cmd+R`** to randomize hand-drawn jitter seed.<br>• **Size (`0..7`) & Color:** Configurable; hold `Shift` for 45° angle snapping. |
| 2 | **Line** | `l` | • **Line Style (`scLineType`):** `[0]` Solid (`16-line`), `[1]` Dashed (`16-dash`).<br>• **Size (`0..7`) & Color:** Configurable; hold `Shift` for 0°/45°/90° angle lock. |
| 3 | **Rectangle** | `r` | • **Fill Mode (`scFill`):** `[0]` Transparent (stroke outline only), `[1]` Translucent (semi-transparent fill + stroke), `[2]` Opaque (solid filled rectangle).<br>• **Hand-Drawn Style (v1.9):** Toggleable sketchy border + **`Cmd+R`** randomize.<br>• **Size (`0..7`), Color & Corner Radius:** Configurable; hold `Shift` to constrain to square. |
| 4 | **Oval / Ellipse** | `o` | • **Fill Mode (`scFill`):** Transparent / Translucent / Opaque.<br>• **Hand-Drawn Style (v1.9):** Toggleable + **`Cmd+R`** randomize.<br>• **Size (`0..7`) & Color:** Configurable; hold `Shift` to constrain to perfect circle. |
| 5 | **Text** | `t` | • **Inline Editing:** Click canvas to place live text box; drag handles to resize/reposition; `Esc` or click outside commits.<br>• **Fill / Background (`scFill`):** `[0]` Transparent (text + subtle contrast shadow), `[1]` Translucent pill backdrop, `[2]` Opaque pill/box fill.<br>• **Hand-Drawn Style (v1.9):** Switches to casual hand-drawn font / sketch feel.<br>• **Font Size (`sliderSize` 0..7) & Color:** Configurable; supports standard macOS Cut/Copy/Paste/Paste and Match Style (`Opt+Cmd+Shift+V`). |
| 6 | **Freehand Drawing (Pen)** | `d` | • **Smooth Strokes:** Catmull-Rom / quadratic spline smoothing.<br>• **Single-Click Dot (v1.9.1):** Single click without dragging stamps a crisp circular point.<br>• **Shape Correction (`scShapeCorrection`):** `[0]` Raw Freehand (`16-shape-blob`), `[1]` Auto-Snap to Rectangle (`16-shape-rect`), `[2]` Auto-Snap to Oval (`16-shape-oval`).<br>• **Size (`0..7`) & Color:** Configurable. |
| 7 | **Highlighter (Marker)** | `h` | • **Blending:** Multiply / semi-transparent marker overlay that preserves underlying dark text legibility.<br>• **Straight Constraint:** Hold `Shift` to draw a straight horizontal/vertical highlight bar.<br>• **Width (`0..7`) & Color:** Defaults to bright yellow; customizable. |
| 8 | **Blur / Pixelate / Smart Erase (Conceal)** | `b` | • **4 Conceal Modes (`scConcealType`):**<br>  1. **`Blur`:** Pixelates / Gaussian-blurs all pixels inside the region.<br>  2. **`Blur Text`:** Runs Vision OCR within the drawn rectangle and blurs/pixelates **only** the detected text bounding boxes, leaving UI graphics and backgrounds untouched!<br>  3. **`Erase` (Smart Inpaint):** Removes UI elements/text inside the region by reconstructing the background color/gradient/texture from surrounding border pixels (content-aware inpainting).<br>  4. **`Erase Text`:** Runs Vision OCR within the region and smart-erases **only** the detected text boxes while keeping the surrounding background intact!<br>• **Shape (`scShape`):** Rectangle (`16-shape-rect`) or Oval (`16-shape-oval`).<br>• **Intensity:** Adjustable via `sliderSize` (`0..7`) or pressing number keys **`1`–`9`** while selected. |
| 9 | **Spotlight** | `s` | • **Behavior:** Dims the entire screenshot outside the spotlight shape(s) to focus viewer attention.<br>• **Shape (`scShape`):** Rectangle or Oval.<br>• **Dimness / Opacity:** While selected, pressing number keys **`1`–`9`** sets background dimness from 10% (`1`) to 90% (`9`).<br>• **Border:** Adjustable border stroke thickness (`sliderSize`, `0` = no border) and color. Supports multiple spotlights on one canvas (union cutout). |
| 10 | **Counter (Step Badge)** | `c` | • **Behavior:** Stamps a circular numbered badge (`1`, `2`, `3`...) with an optional rotatable **pointer nub** around its perimeter.<br>• **Auto-Increment:** Automatically increments counter value for each newly placed badge.<br>• **Custom Value:** Select any counter and type digits (or 1–2 letters) on the keyboard to override its label.<br>• **Pointer Nub:** Drag the nub handle to point in any direction (or drag to center to hide nub).<br>• **Size (`0..7`) & Color:** Configurable with automatic contrasting white/black numeral legibility. |
| 11 | **Magnifier / Zoom Callout** | `m` | • *(v1.9)* Places a circular (or rounded-rect) zoomed callout lens over a detail area.<br>• **Source & Callout:** Supports both in-place loupe magnification and offset callout (drag source reticle independently from magnified bubble, connected by a subtle leader line).<br>• **Zoom Factor & Border:** Configurable magnification (`1.5×`–`4×`) via `sliderSize`, border color, and shadow. |
| 12 | **Ruler Annotation** | `1`/`2`/Arrows + Click | • Stamped measurement bar showing exact distance in `PX` or `PT` (`scRulerPixels`).<br>• **`Cmd+Enter`:** Converts selected ruler annotation into a double-sided dimension arrow. |
| 13 | **Image Overlay & Compare GIF** | `Cmd+V` (image) / `Add Capture` | • Pastes any clipboard image or newly appended capture as a movable, resizable overlay annotation layer.<br>• **Semi-Transparency Toggle (`btnTransparency`, `16-transparency`):** Toggles ~50% alpha on the overlay so designers/developers can align two UI builds pixel-for-pixel.<br>• **Animated Compare GIF (`btnGIF`, `16-gif`):** Generates and exports/copies an animated GIF alternating between the base screenshot and the overlay (before/after visual diff toggle). |

---

## 6. Backdrop / Beautifier Tool

Accessible from the Editor toolbar (`20-backdrop` / Adjust button). Non-destructive (stored as `BackdropConfig` on `ScreenshotDocument`; can be re-edited or removed at any time until Rasterize).

### 6.1 Layout & Aspect Ratio Controls
- **Aspect Ratio Presets (`ddlAspect`):**
  - `Reset` (natural padded aspect ratio)
  - `1:1` (Square)
  - `4:3`
  - `3:2`
  - `16:9`
  - `Twitter` (`16:9`, 1200×675 ratio)
  - `Facebook` (`1200×630` ratio)
  - `YouTube` (`16:9`, 1280×720 ratio)
  - `LinkedIn` (`1200×627` ratio)
  - `Pinterest` (`2:3`, 1000×1500 ratio)
- **Auto-Crop (`clickAutocrop:`):** Automatically detects and trims uniform outer borders of the screenshot before applying backdrop framing.

### 6.2 Geometry Sliders (Ranges & Defaults)
| Parameter | Slider Range | Default | Visual Effect |
|---|---|---|---|
| **Padding** (`sliderPadding`) | `0.0` – `20.0` | `12.0` | Outer margin of backdrop around the screenshot (scales proportionally to image size) |
| **Shadow** (`sliderShadow`) | `0.0` – `20.0` | `20.0` | Drop shadow radius, vertical offset, and opacity beneath the screenshot card |
| **Inset** (`sliderInset`) | `0.0` – `20.0` | `12.0` | Inner color-matched bezel/padding around the screenshot (samples dominant edge color of screenshot) |
| **Outer Radius** (`sliderOuterRadius`) | `0.0` – `20.0` | `12.0` | Corner radius of the outer backdrop rectangle |
| **Inner Radius** (`sliderInnerRadius`) | `0.0` – `20.0` | `20.0` | Corner radius of the screenshot card inside the backdrop |

### 6.3 Background Modes (`tabMode`)
1. **Solid:** Curated swatch grid (`wsSolids`) + custom color picker.
2. **Colormix (Gradients):**
   - Curated gradient presets (`wsGradients`).
   - **Gradient Types (`ddlGradientType`):**
     - `Mesh gradient` (multi-point smooth procedural mesh)
     - `Vertical gradient`
     - `Diagonal gradient`
     - `Radial gradient`
   - **Custom Gradient Controls:** `From` color picker (`btnGradFrom`) → `To` color picker (`btnGradTo`), **Reverse** direction button (`clickReverse:`), and **Randomize** procedural palette/mesh button (`btnRandomize`, `ico-20-randomize`).
3. **Image (Wallpaper):**
   - Built-in abstract/macOS wallpaper presets (`wsImages`) + custom local image picker.
   - **Image Blur (`sliderBlur`):** `0.0` – `7.0` (`8` tick marks, default `0.0`) Gaussian blur applied to background image.
- **Footer Actions:** `Ok` (commits backdrop to document) and `Remove` (`clickReset:`, removes backdrop completely).

---

## 7. OCR Text & QR Code Recognition

- **Engine:** 100% local, on-device Apple Vision framework (`VNRecognizeTextRequest` with `.accurate` recognition level + `VNDetectBarcodesRequest` with `.qr`). No data leaves the Mac.
- **Entry Points:**
  1. **Instant Text/QR Recognition Global Hotkey** (or Menu Bar → `Recognize Text/QR` or `jiest://ocr`): Triggers area selection crosshair → immediately runs OCR & QR detection on the selected region → copies recognized text/QR payload to clipboard → shows HUD notification (does NOT interrupt by opening Editor).
  2. **Editor Selection OCR Button (`20-ocr-sf`):** Runs OCR/QR on the active canvas selection (or whole image if no selection) and copies result to clipboard with HUD preview.
  3. **Quick Preview Thumbnail OCR Button (`btnOCR`):** Runs OCR/QR on the previewed screenshot and copies result.
- **QR Code Handling:** If a QR code is detected, decodes its string payload, copies it to clipboard, and if the payload is an `http://` or `https://` URL, displays an actionable HUD notification (`"QR Copied — Click to Open URL"`).
- **Preferences:**
  - **Primary OCR language (`ddlPrimaryOCR`):** Default `English` (`en-US`); dynamically populated with all languages supported by `VNRecognizeTextRequest.supportedRecognitionLanguages(for: .accurate, revision: ...)` (e.g., English, Chinese Simplified/Traditional, Japanese, Korean, French, German, Spanish, Italian, Portuguese, Russian, Ukrainian, etc.).
  - **OCR line breaks (`cbRemoveBreaksOCR`):** When enabled, joins soft line wraps into continuous paragraphs/spaces instead of preserving raw visual line breaks.

---

## 8. Floating Pinned Windows

Triggered via `Cmd+P` in Editor, Pin button (`20-pin-lite-sf`), Preview Thumbnail Pin button, or URL `?then=pin`.

- **Window Style:** Borderless, always-on-top floating window (`NSWindow.Level.floating`, `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]`), crisp subtle drop shadow, draggable from anywhere on the image surface.
- **Hover Toolbar (`viewToolbar` + `viewToolbarCurtain`):** Smoothly fades in on mouse hover with 4 buttons:
  1. **Edit (`btnEdit`):** Opens pinned image back into the main Editor window.
  2. **Copy (`btnCopy`):** Copies image to clipboard + shows confirmation.
  3. **Drag Handle (`btnDragger`):** Drag-and-drop file promise into any target app or Finder.
  4. **Close (`btnClose`):** Dismisses the pinned window.
- **Zoom & Opacity:**
  - **Mouse Wheel / Trackpad Scroll:** Smoothly scales pinned window size (e.g., `20%`–`400%`) while displaying temporary `textZoom` percentage badge (`viewZoom`).
  - **Context Menu (Right-Click, `menuContextual`):**
    - `Edit`
    - `Copy`
    - *(separator)*
    - `50%`
    - `100%`
    - `200%`
    - `Semi-transparent` (checkmark toggle; switches window opacity to ~50% for tracing/visual comparison)
    - *(separator)*
    - `Close`
- **Shortcuts when Focused:** `Cmd+C` (Copy), `Esc` or `Cmd+W` (Close), `Double-click` (Open in Editor).
- **Multi-Pin Support:** Unlimited independent pinned windows may stay open simultaneously.

---

## 9. Quick Preview Thumbnail Overlay

Shown after Area Capture when `Preferences → General → After Area Crop, show: Thumbnail` is selected, or when triggered via URL `?then=thumbnail`.

- **Appearance:** Compact floating HUD panel anchored in bottom-right (or bottom-left) corner of the active display, with subtle shadow, top/side grip bar (`viewGrip`) to reposition, crisp thumbnail preview (`imgPreview`), and an action button strip (`viewBtnContainer`) with hover shortcut tooltip (`ctrlHelperTooltip`).
- **Action Buttons:**
  1. **Copy (`btnCopy`)**
  2. **Save (`btnSave`)**
  3. **Edit (`btnEdit`)** — promotes thumbnail into full Editor window
  4. **OCR (`btnOCR`)** — extracts text/QR directly from thumbnail
  5. **Pin (`btnPin`)** — converts thumbnail into a floating Pinned Window
  6. **Upload / Share (`btnUpload`)**
  7. **Close (`btnClose`)**
- **Direct Drag-Out:** Dragging the thumbnail image directly onto Finder, Slack, Messages, Mail, or browser drops the rendered screenshot file.
- **Dismissal Behavior (`ddlThumbnailClosing`):**
  - `Automatically (click outside)` (Default): Dismisses automatically when user clicks outside the thumbnail panel.
  - `Manually (close button)`: Stays visible until explicitly closed or promoted to Editor/Pin.

---

## 10. Menu Bar, Library Popover & Session History

### 10.1 Menu Bar Status Item
- **Icon:** Crisp template monochrome status bar icon (automatically adapts to macOS light/dark menu bar; briefly flashes check/ok state `jiest-22-ok` upon quick copy/save).
- **Visibility:** Always shown by default; can be hidden via `Preferences → Advanced → Hide menubar icon` (app remains accessible via global hotkeys or launching app again).
- **Menu Items (Standard Menu / Right-Click Menu):**
  - `Fullscreen Capture` *(with assigned hotkey)*
  - `Area Capture` *(with assigned hotkey)*
  - `Repeat Area` *(with assigned hotkey)*
  - `Active Window` *(with assigned hotkey)*
  - `Any Window` *(with assigned hotkey)*
  - `Scrolling Capture` *(with assigned hotkey)*
  - `Scrolling (Up)` *(with assigned hotkey)*
  - `Delayed Capture (3s)` *(submenu: `3 seconds`, `5 seconds`, `10 seconds`)*
  - *(separator)*
  - `Recognize Text/QR` *(with assigned hotkey)*
  - `Open From Clipboard` *(with assigned hotkey)*
  - `Open File…`
  - *(separator)*
  - `Restore Previous Pic` *(v1.10)*
  - `Go to Next Pic` *(v1.10)*
  - `Show Library…`
  - *(separator)*
  - `Preferences…` (`Cmd+,`)
  - `Quit Jiest`

### 10.2 Library Popover (`Library.storyboardc`)
- **Purpose:** Quick browser popover anchored to the menu bar icon for browsing saved screenshots, recent session captures, and active pinned windows.
- **Controls:**
  - **Quick Capture Toolbar (`toolbarActions`):** One-click icons for Area, Fullscreen, Window, Scrolling Down, Scrolling Up, Repeat, Timer, OCR, Clipboard, More.
  - **Search Bar (`tbSearch`):** Live filename/OCR-text filter.
  - **Layout Switcher (`ddlLayout`):** `File List`, `Small Tiles`, `Medium Tiles`, `Large Tiles`.
  - **Expand/Collapse Toggle (`btnPopoverSize`):** Toggles compact vs expanded popover size.
  - **Gallery (`cvGallery`):** Click to open in Editor, drag out to any app, right-click for Copy / Reveal in Finder / Pin / Delete.
  - **Status & Progress Footer:** Displays folder item count, active upload/OCR progress bar (`vProgressBar`), and Settings gear button (`clickSettings:`).

### 10.3 Editable Session History (v1.10)
- Maintains a ring buffer of recent captures (e.g., last 20 captures) storing the full `ScreenshotDocument` state (**base image + non-destructive crop + rotation + backdrop + vector annotations**).
- **`Restore Previous Pic`** and **`Go to Next Pic`** (menu bar + Editor shortcuts) let the user step backward and forward through recent screenshots without losing editable annotations.

---

## 11. Export, File Formats, Filename Templates, Retina Scaling & Upload

### 11.1 Output Actions
- **Copy Image (`Cmd+Shift+C`, or `Cmd+C` when no annotation/text is selected):** Renders full flattened image (applying crop, rotation, backdrop, extended canvas, annotations, and optional 1× Retina downscale if configured) to `NSPasteboard` as both PNG and TIFF for universal macOS app compatibility.
- **Copy as Base64 Data URI:** Copies `data:image/<ext>;base64,<encoded>` (accessible via `File → Copy as Base64` / Export menu) for instant developer embedding in Markdown/HTML/CSS/JSON.
- **Save Image (`Cmd+S`):** Immediately saves into the configured **Screenshots folder** using the active **Filename Template** and **Save Format**; shows confirmation notification.
- **Save Image As (`Cmd+Shift+S`):** Presents `NSSavePanel` with format selector; preserves user-typed explicit extensions (`.jpg`, `.jpeg`, `.png`, `.webp`, `.heic` — v1.10 behavior).
- **Drag-Out File (`btnDragOut`):** Uses `NSFilePromiseProvider` to lazily render and drop a properly named image file onto Finder, browsers, Slack, Figma, Mail, etc.
- **Print (`Cmd+Shift+P`):** Opens native macOS `NSPrintOperation` with auto-fit and orientation options (portrait/landscape — v1.9).
- **Native Share Sheet:** `NSSharingServicePicker` (AirDrop, Mail, Messages, Notes, Preview, etc.).

### 11.2 Save Formats & Smart Auto Selection
- **`Auto (PNG/JPEG)` (Default):** Automatically inspects image characteristics (presence of alpha transparency, color entropy / gradient complexity, image area): saves crisp UI/text/transparent screenshots as **PNG** and dense photographic/large non-transparent captures as **JPEG** for optimal file size.
- **`PNG`:** Lossless PNG with full alpha transparency.
- **`JPEG`:** Lossy JPEG with configurable compression quality (default `0.85`).
- **`WebP`:** Modern compact web format (lossy/lossless via ImageIO / `UTType.webP` where supported on macOS 14+).
- **`HEIC`:** High-efficiency Apple format (`AVFileType.heic` / `UTType.heic`).

### 11.3 Retina Scaling & DPI Metadata
- **`Downscale to 1× when saving` (`cbDownscale`):**
  - **Off (Default):** Saves at full Retina pixel dimensions (`2×`) with `144 DPI` metadata so apps like Preview/Figma/Word display at accurate logical size.
  - **On:** High-quality Lanczos downscales `2×` captures to `1×` logical dimensions (`72 DPI`) when saving/exporting/dragging so captures don't appear oversized in Slack/GitHub/Docs.

### 11.4 Filename Template Builder (v1.10)
- Configured in `Preferences → Save & Export` with interactive token chips and live formatted filename preview.
- **Default Template:** `JIEST-%Y%m%d-%H%M%S`
- **Supported Tokens:**
  - Standard `strftime` date/time tokens: `%Y` (4-digit year), `%y` (2-digit year), `%m` (month 01–12), `%d` (day 01–31), `%H` (24h 00–23), `%I` (12h 01–12), `%M` (minute), `%S` (second), `%p` (AM/PM), `%b`/`%B` (month name), `%a`/`%A` (weekday).
  - Jiest Custom Tokens:
    - `%Q` — Calendar quarter (`Q1`–`Q4`)
    - `%n` — Sanitized active/captured application name (e.g., `Safari`, `Xcode`)
    - `%t` — Unix timestamp / timecode
    - `%w` / `%h` — Exported image width / height in pixels
- **Sanitization & Collision Handling:** Replaces forbidden path characters (`/` `:`) with `-`; appends `-1`, `-2`, etc. if target file already exists.

### 11.5 Cloud / S3-Compatible Upload (`Cmd+E` / `F2`)
- Supports configuring any **S3-compatible object storage** (Amazon S3, Cloudflare R2, MinIO, Backblaze B2, Tencent COS, DigitalOcean Spaces) with:
  - Endpoint URL, Region, Bucket Name, Access Key ID, Secret Access Key (stored securely in macOS Keychain), Key Prefix/Folder, Custom Public Base URL.
- Signs requests with **AWS Signature Version 4 (SigV4)** over HTTPS, uploads the rendered image, copies the resulting public URL directly to clipboard, and records upload history (`jiest://uploads` opens upload log / manager).

---

## 12. Global Hotkeys & URL Scheme API

### 12.1 Customizable Global Hotkeys (11 Actions)
Registered globally via Carbon `RegisterEventHotKey` (or `CGEventTap`), editable via native shortcut recorder fields in `Preferences → Hotkeys`:

| # | Hotkey Action | Default |
|---|---|---|
| 1 | **Fullscreen screenshot** | Unassigned (or user-assigned `Cmd+Shift+3`) |
| 2 | **Area screenshot** | Unassigned (or user-assigned `Cmd+Shift+4`) |
| 3 | **Active window screenshot** | Unassigned |
| 4 | **Any window screenshot** | Unassigned |
| 5 | **Scrolling screenshot (Down)** | Unassigned |
| 6 | **Scrolling screenshot (Up / Reverse)** | Unassigned |
| 7 | **Repeat area screenshot** | Unassigned |
| 8 | **Delayed screenshot** | Unassigned |
| 9 | **Instant Text/QR Recognition** | Unassigned (common: `Ctrl+Opt+Cmd+O`) |
| 10 | **Load from Clipboard** *(v1.10)* | Unassigned |
| 11 | **Show Jiest** | Unassigned |

- Includes **Reassign Default Shortcuts** helper card showing 3-step instructions for disabling macOS built-in `⌘⇧3`/`⌘⇧4` shortcuts + an **`Open System Settings`** button (`x-apple.systempreferences:com.apple.Keyboard-Settings.extension`).

### 12.2 URL Scheme API (`jiest://`)
- Gated behind **`Preferences → Advanced → URL Scheme API: Enable deeplinks`** (disabled by default for security; shows helpful prompt if invoked while disabled).
- **Supported Routes:**
  - `jiest://show` — Brings Editor window to front.
  - `jiest://grab/fullscreen` — Takes fullscreen capture of display under cursor.
  - `jiest://grab/area` — Initiates area capture.
  - `jiest://grab/repeat` — Repeats last area capture.
  - `jiest://grab/window` — Captures active window (also accepts `/window/active` and `/window/any`).
  - `jiest://grab/scrolling` — Initiates downward scrolling capture.
  - `jiest://grab/scrolling/reverse` — Initiates upward scrolling capture.
  - `jiest://grab/delayed` — Delayed capture with default `3s` timer.
  - `jiest://grab/delayed=<seconds>` — Delayed capture with custom delay (clamped `1...60` seconds, e.g., `delayed=10`).
  - `jiest://grab/append` — Runs Add Capture and appends to current editor document.
  - `jiest://ocr` — Initiates Instant OCR / QR recognition.
  - `jiest://load/clipboard` — Loads clipboard image into Editor.
  - `jiest://load/file` — Opens file picker (optionally supports `?path=/abs/path.png` when file exists and is readable).
  - `jiest://uploads` — Opens Upload History window/view.
  - `jiest://settings` — Opens Preferences window.
  - `jiest://settings/scrolling/manual/enable` & `.../disable` — Toggles manual scrolling mode programmatically.
- **Post-Capture Action Chaining (`?then=`):**
  - Every `/grab/...` route accepts `?then=<csv>` overriding default post-capture actions.
  - Valid comma-separated values: `copy`, `save`, `edit`, `pin`, `thumbnail`, `upload`.
  - Example: `jiest://grab/fullscreen?then=save,pin` captures fullscreen, saves to configured folder, and pins on desktop.

---

## 13. Preferences Window & Default Values

4 clean tabs in `Preferences` (`Cmd+,`):

### Tab 1: General
| Setting | Control | Default |
|---|---|---|
| Autostart | Checkbox: `Launch at startup` (`SMAppService.mainApp`) | `false` |
| After screenshot | Checkboxes: `Show`, `Copy`, `Save` | `Show: true`, `Copy: false`, `Save: false` |
| After Area Crop, show | Radio: `Editor` / `Thumbnail` | `Editor` |
| Hide preview thumbnail | Popup: `Automatically (click outside)` / `Manually (close button)` | `Automatically (click outside)` |
| Area capture mode *(v1.10)* | Radio: `Advanced (Freeze screen)` / `Legacy (Live screen)` | `Advanced` |
| Window Screenshot Background | 4 visual tiles: `Wallpaper`, `Transparent`, `Solid Color`, `Trim shadow` + Hex field | `Transparent`, solid hex `#C4C6C8` |
| Scrolling screenshot max height | Numeric field (`px`) | `20000` |
| Scrolling screenshot speed | 4-tick slider (`0.0`–`3.0`) | `2.0` |
| Manual scrolling mode | Checkbox: `Manual scrolling` | `false` |

### Tab 2: Save & Export
| Setting | Control | Default |
|---|---|---|
| Screenshots folder | Path label + `Select Folder` button | `~/Desktop` |
| Save format | Radio/Popup: `Auto (PNG/JPEG)`, `PNG`, `JPEG`, `WebP`, `HEIC` | `Auto (PNG/JPEG)` |
| Lossy quality (JPEG/WebP) | Slider (`50%`–`100%`) | `85%` |
| Resize retina screenshots | Checkbox: `Downscale to 1× when saving` | `false` |
| Filename template *(v1.10)* | Token builder text field + live preview + Reset button | `JIEST-%Y%m%d-%H%M%S` |
| S3 / Cloud Upload | Endpoint, Region, Bucket, Access Key, Secret Key (Keychain), Custom Domain + Test Connection | Disabled / empty |

### Tab 3: Hotkeys
- 11 global hotkey recorder rows (see §12.1) + Clear button per shortcut.
- `Reassign default shortcuts` section with step-by-step instructions and `Open System Settings` button.

### Tab 4: Advanced
| Setting | Control | Default |
|---|---|---|
| Primary OCR language | Popup (`English` + all Vision languages) | `English (en-US)` |
| OCR line breaks | Checkbox: `Remove line breaks` | `false` |
| Menubar icon | Checkbox: `Hide menubar icon` | `false` |
| Splash window | Checkbox: `Don't show splash` | `false` |
| Main window | Checkbox: `Always on top` | `false` |
| Zoom with mouse wheel | Checkbox: `Reverse scroll direction` | `false` |
| Scrolling capture | Checkbox: `Reverse scroll direction` | `false` |
| Default window size | Checkbox: `Larger window` | `false` |
| Action when hiding with Esc | Checkboxes: `Copy Image`, `Save Image` | Both `false` |
| Confirmation style | Popup: `Custom Notification`, `System Notification`, `None` | `Custom Notification` |
| URL Scheme API | Checkbox: `Enable deeplinks` | `false` |
| Default Color Format | Popup: `HEX`, `HEX (no #)`, `RGB`, `HSL`, `OKLCH`, `SwiftUI` | `HEX` |
| Default Contrast Standard | Segmented: `WCAG 2.1` / `APCA` | `WCAG 2.1` |

---

## 14. Complete Keyboard Shortcut & Menu Reference

### 14.1 Main Menu Bar (Active When Editor Focused)
- **Jiest:** `About Jiest`, `Preferences…` (`Cmd+,`), `Hide Jiest` (`Cmd+H`), `Hide Others` (`Opt+Cmd+H`), `Show All`, `Quit Jiest` (`Cmd+Q`)
- **File:**
  - `Copy Image` (`Cmd+Shift+C`, plus `Cmd+C` when canvas has no selected object/text)
  - `Copy as Base64` (`Opt+Cmd+C`)
  - `Save Image` (`Cmd+S`)
  - `Save Image As…` (`Cmd+Shift+S`)
  - `Upload Image` (`Cmd+E`)
  - `Pin to Screen` (`Cmd+P`)
  - `Print…` (`Cmd+Shift+P`)
  - `Share…`
  - *(separator)*
  - `Open File…` (`Cmd+Shift+O`)
  - `Open From Clipboard` (`Cmd+Shift+V`)
  - `Restore Previous Pic` (`Cmd+[`)
  - `Go to Next Pic` (`Cmd+]`)
  - *(separator)*
  - `Close` (`Cmd+W`)
- **Edit:**
  - `Undo` (`Cmd+Z`)
  - `Redo` (`Cmd+Shift+Z`)
  - `Reset Crop`
  - `Rotate Clockwise` (`Cmd+Shift+]`)
  - `Rotate Counterclockwise` (`Cmd+Shift+[`)
  - `Rasterize (Merge) Image` (`Cmd+Shift+R`)
  - *(separator)*
  - `Cut` (`Cmd+X`), `Copy` (`Cmd+C`), `Paste` (`Cmd+V`), `Paste and Match Style` (`Opt+Cmd+Shift+V`), `Delete` (`⌫`), `Select All` (`Cmd+A`)
- **Draw:**
  - `Arrow` (`a`)
  - `Text` (`t`)
  - `Rectangle` (`r`)
  - `Freehand Drawing` (`d`)
  - `Highlighter` (`h`)
  - `Blur / Erase` (`b`)
  - `Spotlight` (`s`)
  - `Counter` (`c`)
  - `Oval` (`o`)
  - `Line` (`l`)
  - `Magnifier` (`m`)
  - `Add Capture`
  - *(separator)*
  - `Snap to Objects` (checkmark toggle)
  - `Randomize Hand-Drawn Style` (`Cmd+R`)
- **Zoom:**
  - `Zoom In` (`Cmd++`)
  - `Zoom Out` (`Cmd+-`)
  - `Zoom to Fit` (`Cmd+1`)
  - `Zoom to 100%` (`Cmd+0`)
  - `Zoom to Selection` (`Cmd+2`)
  - `Selection Top Left` (`q`)
  - `Selection Bottom Right` (`w`)
  - `Enter Full Screen` (`Ctrl+Cmd+F`)

### 14.2 In-Canvas Context Shortcuts
- `Tab`: Copy hovered pixel color
- `Shift+Tab`: Copy darkest text color in 20px neighborhood
- `C` (when rectangular selection active): Copy average color of selection
- `P`: Toggle Pixels (`PX`) vs Logical Points (`PT`)
- `1` / `2` or Arrow keys (hold + hover): Live vertical / horizontal edge-detecting Screen Ruler; Click imprints
- `Cmd+Enter` (on selected Ruler): Convert Ruler into double-sided dimension arrow
- `1`–`9` (on selected Spotlight or Blur): Set dimness/blur intensity level
- `Enter` (with active canvas selection): Crop to selection
- `Arrows` / `Shift+Arrows` (with active selection or selected annotation): Nudge 1px / 10px
- `Cmd+Arrows` / `Cmd+Shift+Arrows` (with active selection): Resize selection 1px / 10px
- `Esc`: Cancel tool / deselect / hide window (running configured Esc Copy/Save actions)

---

## 15. Edge Cases & Permissions Handling

1. **Missing Screen Recording Permission:** Detect gracefully (`CGPreflightScreenCaptureAccess()`), present a clear non-blocking onboarding/permission sheet with a direct button to `System Settings → Privacy & Security → Screen & System Audio Recording` without crashing.
2. **Missing Accessibility Permission (Auto Scrolling):** Detect via `AXIsProcessTrusted()`; prompt user with System Settings button and automatically offer **Manual Scrolling Mode** fallback so scrolling capture still works immediately.
3. **Multi-Monitor & Mixed DPI (Retina + 1× External Display):**
   - Fullscreen capture selects the display containing `NSEvent.mouseLocation`.
   - Area capture spawns coordinated freeze overlays spanning all active screens with accurate per-screen coordinate conversion and scale factors.
4. **Menu Bar Hidden Recovery:** When `Hide menubar icon` is enabled, re-launching Jiest from Spotlight/Finder/Dock or triggering `Show Jiest` hotkey / `jiest://show` opens the Editor/Preferences so the user is never locked out.
5. **Very Tall Scrolling Captures:** Guard memory and CGContext limits (respect `maxHeight` default `20,000 px`, clamp Metal/CoreGraphics texture tile sizes cleanly so canvas rendering remains 60fps without crashing GPU max texture size 16384px).
6. **Empty Clipboard / Unwritable Save Folder:** Show non-blocking HUD warning notification and fall back cleanly (e.g., open `NSSavePanel` if configured save folder is missing or read-only).
7. **Concurrent URL Scheme / Hotkey Triggers:** Re-entrant capture requests cancel or ignore overlapping capture overlays cleanly without leaving stale full-screen windows stuck on screen.
8. **Annotation Coordinates Across Crop / Rotate / Extended Canvas:** All annotations live in a canonical document coordinate space; rotating 90° CW/CCW transforms each annotation's anchor points, control points (curved arrows, counter nubs, magnifier source/target), and crop rect consistently.

---

## 16. Concrete Verification Checklist (For Verifier)

Each item below must be verified via automated unit tests (`xcodebuild test`) and/or functional build/runtime checks before sign-off.

### A. Build, App Bundle & Permissions
- [ ] `Jiest.app` builds cleanly with 0 errors and 0 Swift 6 concurrency warnings under `xcodebuild build`.
- [ ] `Info.plist` registers `LSUIElement = true`, `CFBundleURLSchemes = ["jiest"]`, `CFBundleDocumentTypes` (PNG/JPEG/GIF/WebP/HEIC), and Screen Recording / Accessibility usage descriptions.
- [ ] All unit tests in `JiestTests` pass with 0 failures.

### B. Capture Engine (`Sources/Capture`)
- [ ] Fullscreen capture grabs display under cursor (multi-monitor coordinate test).
- [ ] Area capture supports frozen-screen Advanced mode (`L` magnifying lens, `Z` 10× zoom, `Cmd` cursor slowdown, `WASD`/arrows nudge, `Shift` square lock, `Space` window switch, `Esc` cancel) AND Legacy unfrozen mode.
- [ ] Repeat Area re-captures `lastAreaRect` accurately (and falls back cleanly when none exists).
- [ ] Active Window & Any Window captures support all 4 Window Background modes (`Wallpaper`, `Transparent`, `Solid Color #C4C6C8`, `Trim Shadow`).
- [ ] Delayed capture supports default `3s` and custom duration (`1...60s`) with `Esc` cancel.
- [ ] Scrolling capture supports Down & Reverse/Up, Auto mode (speed 0–3, max height stop, bottom/top detection stop, `Esc` stop) AND Manual mode, with verified frame-overlap stitching unit tests.
- [ ] Add Capture appends a new capture as an editable overlay on the current canvas.

### C. Screen Inspection Utilities
- [ ] Edge-detecting Screen Ruler measures horizontal & vertical pixel spans accurately on synthetic test images; `P` switches `PX`/`PT`; click imprints; `Cmd+Enter` converts imprinted ruler to double-sided arrow.
- [ ] Color Picker extracts exact pixel (`Tab`), darkest text color in 20px radius (`Shift+Tab`), and selection average color (`C`).
- [ ] Color formatter unit tests verify exact output for `HEX`, `HEX (no #)`, `RGB`, `HSL`, `OKLCH`, and `SwiftUI`.
- [ ] Color Contrast unit tests verify WCAG 2.1 ratios (e.g., `#000000` on `#FFFFFF` = `21.0:1`, AA/AAA flags) and APCA `Lc` calculations (`Option`-click toggle).

### D. Canvas, Navigation & Transforms (`Sources/Canvas`)
- [ ] Zoom levels (Fit `Cmd+1`, 100% `Cmd+0`, Selection `Cmd+2`, In/Out, `Q`/`W` corners, wheel reverse toggle) and pixel grid at ≥400% work accurately.
- [ ] Non-destructive Crop (`Enter`) + `Reset Crop` restore full original pixels; selection nudge (`Arrows`/`Shift+Arrows`/`Cmd+Arrows`) accurate to 1px/10px.
- [ ] Extended Canvas expands automatically up to 6,000pt per direction when annotations exceed image bounds.
- [ ] Resize applies `25%`, `33%`, `50%`, `1×`, `2×`, `4×` and custom aspect-locked `W×H`.
- [ ] Rotate CW & CCW (`90°`) transforms both image AND every annotation type while preserving vector editability (verified by unit test!).
- [ ] Rasterize (`Cmd+Shift+R`) merges all annotations + backdrop into base bitmap; Undo (`Cmd+Z`) / Redo (`Cmd+Shift+Z`) reverses and reapplies cleanly.
- [ ] Object Snapping (`Snap to Objects`) aligns dragged shapes to edges/centers.

### E. Annotation & Manipulation Tools (`Sources/Tools`)
- [ ] All 11 single-key shortcuts (`a`, `l`, `r`, `o`, `t`, `d`, `h`, `b`, `s`, `c`, `m`) select the exact corresponding tool.
- [ ] Arrow supports 3 types (`shape`, `line`, `double`), curved Bézier arch bending, style toggle, and hand-drawn mode (`Cmd+R` randomize).
- [ ] Line supports solid & dashed styles + `Shift` angle snap.
- [ ] Rectangle & Oval support Transparent/Translucent/Opaque fills, `Shift` square/circle lock, and hand-drawn mode.
- [ ] Text supports inline editing, transparent/translucent/opaque background pills, font sizing, and hand-drawn style.
- [ ] Freehand supports smooth strokes, single-click dots, and Shape Correction (`blob`/`rect`/`oval`).
- [ ] Highlighter blends cleanly without obscuring dark text and supports `Shift` straight lines.
- [ ] Conceal tool supports all 4 modes: `Blur`, `Blur Text` (OCR-targeted), `Erase` (content-aware inpainting), and `Erase Text` (OCR-targeted inpainting), plus rect/oval shapes and `1`–`9` intensity.
- [ ] Spotlight dims exterior with rect/oval cutout, `1`–`9` dimness keys, border width, and multiple simultaneous cutouts.
- [ ] Counter auto-increments, supports rotatable pointer nub, and allows keyboard typing to override number/text.
- [ ] Magnifier renders accurate magnified callout of target region (in-place or offset with leader line).
- [ ] Image Overlay supports semi-transparency toggle AND exports a valid multi-frame animated Compare GIF.

### F. Backdrop Tool
- [ ] All 5 sliders (`Padding`, `Shadow`, `Inset`, `Outer Radius`, `Inner Radius`) match ranges/defaults and render accurately.
- [ ] All 3 background modes (`Solid`, `Colormix` with Mesh/Vertical/Diagonal/Radial + From/To + Reverse + Randomize, `Image` with Blur 0..7) render cleanly.
- [ ] All aspect ratio presets (`Reset`, `1:1`, `4:3`, `3:2`, `16:9`, `Twitter`, `Facebook`, `YouTube`, `LinkedIn`, `Pinterest`) + `Auto-crop` + `Remove` work non-destructively.

### G. OCR & QR Recognition
- [ ] Vision OCR accurately extracts text from rendered test images; `Remove line breaks` option collapses newlines as expected; language selector populates Vision languages.
- [ ] Vision QR detector decodes synthetic QR code test image and distinguishes URL vs plain text payloads.

### H. Windows, Library, Export, Hotkeys & URL Scheme (`Sources/UI`, `Sources/System`)
- [ ] Floating Pinned Window stays above normal windows, supports hover controls, scroll-wheel zoom, `50%/100%/200%`, `Semi-transparent`, drag-out, and re-open in Editor.
- [ ] Quick Preview Thumbnail shows all 7 actions (`Copy`, `Save`, `Edit`, `OCR`, `Pin`, `Upload`, `Close`), supports drag-out, and honors Auto click-outside vs Manual close preference.
- [ ] Menu bar & Library popover show capture actions, search, 4 layouts (`File List`, `Small/Medium/Large Tiles`), expand/collapse, and editable Session History (`Restore Previous Pic` / `Go to Next Pic`).
- [ ] Export supports Copy Image, Copy Base64, Save, Save As (preserving explicit extension), Drag-out file promise, Print, Share Sheet, and S3 SigV4 upload.
- [ ] Save formats (`Auto PNG/JPEG`, `PNG`, `JPEG`, `WebP`, `HEIC`), Retina `1×` downscale toggle, and Filename Template tokens (`%Y`, `%m`, `%d`, `%H`, `%M`, `%S`, `%Q`, `%n`, `%t`, `%w`, `%h` + collision deduplication) pass unit tests.
- [ ] All 11 global hotkeys persist and fire cleanly; Reassign Default Shortcuts guide + System Settings launcher works.
- [ ] URL Scheme parser & router unit tests cover every `jiest://` route, `delayed=N`, `settings/scrolling/manual/enable|disable`, `?then=copy,save,edit,pin,thumbnail,upload`, and `enableDeeplinks` security gate.
- [ ] All 4 Preferences tabs (`General`, `Save & Export`, `Hotkeys`, `Advanced`) persist values across launches via `UserDefaults` with exact spec defaults.
