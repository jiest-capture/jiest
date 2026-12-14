import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import JavaScriptCore
import XCTest
@testable import Jiest

// MARK: - In-Process JavaScriptCore W3C DOM Browser Harness (Zero Out-Of-Process XPC Flakiness)

@MainActor
private final class InProcessDOMJavaScriptExecutor: BrowserJavaScriptExecuting {
    let context: JSContext
    var executedScripts: [String] = []
    private var timers: [Int: Task<Void, Never>] = [:]
    private var nextTimerID: Int = 1

    init() {
        let ctx = JSContext()!
        self.context = ctx
        installTimerAndAtObBuiltins()
        installW3CDOMPolyfill()
    }

    deinit {
        for task in timers.values {
            task.cancel()
        }
    }

    private func installTimerAndAtObBuiltins() {
        let setTimeoutBlock: @convention(block) (JSValue, Double) -> Int = { [weak self] callback, delayMs in
            guard let self else { return 0 }
            let id = self.nextTimerID
            self.nextTimerID += 1
            let clampedMs = max(1, Int(delayMs.rounded()))
            let task = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(clampedMs))
                guard let self, !Task.isCancelled, self.timers[id] != nil else { return }
                self.timers.removeValue(forKey: id)
                _ = callback.call(withArguments: [])
            }
            self.timers[id] = task
            return id
        }
        context.setObject(setTimeoutBlock, forKeyedSubscript: "setTimeout" as NSString)

        let clearTimeoutBlock: @convention(block) (Int) -> Void = { [weak self] id in
            guard let self else { return }
            self.timers.removeValue(forKey: id)?.cancel()
        }
        context.setObject(clearTimeoutBlock, forKeyedSubscript: "clearTimeout" as NSString)

        let atobBlock: @convention(block) (String) -> String = { b64 in
            guard let data = Data(base64Encoded: b64) else { return "" }
            var chars = ""
            chars.reserveCapacity(data.count)
            for byte in data {
                chars.unicodeScalars.append(UnicodeScalar(UInt32(byte))!)
            }
            return chars
        }
        context.setObject(atobBlock, forKeyedSubscript: "atob" as NSString)
    }

    private func installW3CDOMPolyfill() {
        let domPolyfill = #"""
        const window = globalThis;
        window.window = window;
        window.screenX = 0;
        window.screenY = 0;
        window.outerWidth = 800;
        window.outerHeight = 600;
        window.innerWidth = 800;
        window.innerHeight = 600;

        const CSS = { escape: (s) => String(s).replace(/[^a-zA-Z0-9_-]/g, '\\$&') };
        globalThis.CSS = CSS;

        class Event {
          constructor(type, init = {}) {
            this.type = type;
            this.bubbles = Boolean(init.bubbles);
            this.cancelable = Boolean(init.cancelable);
            this.composed = Boolean(init.composed);
            this.defaultPrevented = false;
            this.target = null;
            this.currentTarget = null;
            this._stopped = false;
            this._immediateStopped = false;
          }
          preventDefault() { if (this.cancelable !== false) this.defaultPrevented = true; }
          stopPropagation() { this._stopped = true; }
          stopImmediatePropagation() { this._stopped = true; this._immediateStopped = true; }
        }

        class DragEvent extends Event {
          constructor(type, init = {}) {
            super(type, init);
            this.clientX = init.clientX ?? 0;
            this.clientY = init.clientY ?? 0;
            this.dataTransfer = init.dataTransfer ?? null;
          }
          composedPath() { return this.target ? [this.target] : []; }
        }

        class EventTargetNode {
          constructor() {
            this._capture = {};
            this._bubble = {};
          }
          addEventListener(type, fn, opts) {
            const capture = typeof opts === 'boolean' ? opts : Boolean(opts && opts.capture);
            const once = typeof opts === 'object' && Boolean(opts && opts.once);
            const bucket = capture ? (this._capture[type] ||= []) : (this._bubble[type] ||= []);
            bucket.push({ fn, once });
          }
          removeEventListener(type, fn, opts) {
            const capture = typeof opts === 'boolean' ? opts : Boolean(opts && opts.capture);
            const bucket = capture ? this._capture[type] : this._bubble[type];
            if (!bucket) return;
            const idx = bucket.findIndex(e => e.fn === fn);
            if (idx >= 0) bucket.splice(idx, 1);
          }
          _invokeBucket(type, capture, evt) {
            const bucket = (capture ? this._capture[type] : this._bubble[type]) || [];
            for (const entry of [...bucket]) {
              if (evt._immediateStopped) break;
              if (entry.once) this.removeEventListener(type, entry.fn, capture);
              entry.fn.call(this, evt);
            }
          }
          dispatchEvent(evt) {
            if (!evt.target) evt.target = this;
            const chain = [];
            let cur = this.parentElement || null;
            while (cur) { chain.unshift(cur); cur = cur.parentElement || null; }
            if (this !== window && this !== document) {
              chain.unshift(document);
              chain.unshift(window);
            }
            for (const anc of chain) {
              if (evt._stopped) break;
              evt.currentTarget = anc;
              anc._invokeBucket(evt.type, true, evt);
            }
            if (!evt._stopped) {
              evt.currentTarget = this;
              this._invokeBucket(evt.type, true, evt);
              if (!evt._stopped) this._invokeBucket(evt.type, false, evt);
            }
            if (evt.bubbles && !evt._stopped) {
              for (let i = chain.length - 1; i >= 0; i--) {
                if (evt._stopped) break;
                evt.currentTarget = chain[i];
                chain[i]._invokeBucket(evt.type, false, evt);
              }
            }
            return !evt.defaultPrevented;
          }
        }

        const winTarget = new EventTargetNode();
        window.addEventListener = winTarget.addEventListener.bind(winTarget);
        window.removeEventListener = winTarget.removeEventListener.bind(winTarget);
        window._invokeBucket = winTarget._invokeBucket.bind(winTarget);
        window.dispatchEvent = winTarget.dispatchEvent.bind(winTarget);

        class Blob {
          constructor(parts = [], opts = {}) {
            let total = 0;
            for (const p of parts) total += (p.byteLength ?? p.length ?? 0);
            this.size = total;
            this.type = opts.type || '';
          }
          slice() { return new Blob([], { type: this.type }); }
          async arrayBuffer() { return new ArrayBuffer(this.size); }
          stream() { return {}; }
          async text() { return ''; }
        }

        class File extends Blob {
          constructor(parts, name, opts = {}) {
            super(parts, opts);
            this.name = name;
            this.lastModified = opts.lastModified || Date.now();
          }
        }

        class DataTransfer {
          constructor() {
            const files = [];
            this.files = files;
            this.dropEffect = 'none';
            this.effectAllowed = 'all';
            this.items = {
              add: (f) => { files.push(f); }
            };
          }
        }

        class FormData {
          constructor() { this._map = new Map(); }
          append(k, v) { this._map.set(k, v); }
          set(k, v) { this._map.set(k, v); }
          get(k) { return this._map.get(k); }
        }

        class FileReader extends EventTargetNode {
          readAsDataURL(blob) {
            this.result = 'data:' + (blob?.type || 'application/octet-stream') + ';base64,AA==';
            setTimeout(() => { this.dispatchEvent(new Event('loadend')); }, 5);
          }
          readAsArrayBuffer(blob) {
            this.result = new ArrayBuffer(blob?.size || 0);
            setTimeout(() => { this.dispatchEvent(new Event('loadend')); }, 5);
          }
          readAsText() {
            this.result = '';
            setTimeout(() => { this.dispatchEvent(new Event('loadend')); }, 5);
          }
        }

        class XMLHttpRequest extends EventTargetNode {
          open(method, url) { this._method = method; this._url = url; }
          send(body) {
            this._body = body;
            setTimeout(() => {
              this.status = 200;
              this.dispatchEvent(new Event('load'));
              this.dispatchEvent(new Event('loadend'));
            }, 10);
          }
        }

        const URL = { createObjectURL: () => 'blob:https://upload.example.test/' + Math.random() };

        class HTMLElement extends EventTargetNode {
          constructor(tagName) {
            super();
            this.nodeType = 1;
            this.tagName = tagName.toUpperCase();
            this.id = '';
            this.className = '';
            this.disabled = false;
            this.isConnected = true;
            this.parentElement = null;
            this.children = [];
            this._attrs = {};
            this._rect = { left: 0, top: 0, width: 200, height: 100 };
          }
          setAttribute(k, v) {
            this._attrs[k] = String(v);
            if (k === 'id') this.id = String(v);
            if (k === 'multiple') this.multiple = (v !== 'false' && v !== false);
            if (k === 'type') this.type = String(v);
          }
          getAttribute(k) { return Object.prototype.hasOwnProperty.call(this._attrs, k) ? this._attrs[k] : null; }
          hasAttribute(k) { return Object.prototype.hasOwnProperty.call(this._attrs, k); }
          appendChild(child) {
            child.parentElement = this;
            child.isConnected = this.isConnected;
            this.children.push(child);
            return child;
          }
          getBoundingClientRect() { return this._rect; }
          matches(sel) {
            if (!sel) return false;
            return sel.split(',').some(s => {
              const t = s.trim();
              if (t.startsWith('#')) return this.id === t.slice(1);
              if (t.startsWith('.')) return (this.className || '').split(/\s+/).includes(t.slice(1));
              if (t === 'input[type="file"]') return this.tagName === 'INPUT' && this.type === 'file';
              return this.tagName.toLowerCase() === t.toLowerCase();
            });
          }
          querySelectorAll(sel) {
            const out = [];
            const visit = (node) => {
              for (const ch of node.children) {
                if (ch.matches(sel)) out.push(ch);
                visit(ch);
              }
            };
            visit(this);
            return out;
          }
          querySelector(sel) { return this.querySelectorAll(sel)[0] || null; }
        }

        class HTMLInputElement extends HTMLElement {
          constructor() {
            super('INPUT');
            this.type = 'file';
            this.multiple = false;
            this._value = '';
            this._files = [];
          }
          get value() { return this._value; }
          set value(v) { this._value = v; if (v === '') this._files = []; }
          get files() { return this._files; }
          set files(fl) { this._files = fl; }
        }

        class DocumentNode extends EventTargetNode {
          constructor() {
            super();
            this.body = new HTMLElement('BODY');
          }
          createElement(tag) {
            return String(tag).toUpperCase() === 'INPUT' ? new HTMLInputElement() : new HTMLElement(tag);
          }
          getElementById(id) { return this.querySelector('#' + id); }
          querySelectorAll(sel) {
            const clean = sel.replace(/\\(.)/g, '$1');
            if (clean.includes('>')) {
              const lastPart = clean.split('>').pop().trim().split(':')[0];
              return this.body.querySelectorAll(lastPart);
            }
            return this.body.querySelectorAll(clean);
          }
          querySelector(sel) { return this.querySelectorAll(sel)[0] || null; }
          elementFromPoint(x, y) {
            let best = null;
            const visit = (node) => {
              for (const ch of node.children) {
                const r = ch._rect;
                if (x >= r.left && x <= r.left + r.width && y >= r.top && y <= r.top + r.height) {
                  best = ch;
                }
                visit(ch);
              }
            };
            visit(this.body);
            return best;
          }
        }

        const document = new DocumentNode();
        window.fetch = async () => ({ ok: true, status: 200 });

        Object.assign(globalThis, {
          Event, DragEvent, EventTarget: EventTargetNode,
          Blob, File, DataTransfer, FormData, FileReader, XMLHttpRequest, URL,
          HTMLElement, HTMLInputElement, document
        });
        """#
        _ = context.evaluateScript(domPolyfill)
    }

    func resetDOMAndEvaluate(_ setupScript: String) {
        _ = context.evaluateScript("document.body.children = []; delete window.__bsStackCoordinator;")
        _ = context.evaluateScript(setupScript)
        if let exc = context.exception {
            XCTFail("DOM setup JS exception: \(exc)")
            context.exception = nil
        }
    }

    func evalString(_ expr: String) -> String {
        let val = context.evaluateScript(expr)
        if let exc = context.exception {
            XCTFail("JS eval exception: \(exc)")
            context.exception = nil
        }
        return val?.toString() ?? ""
    }

    func executeJavaScript(
        _ script: String,
        inBrowserBundleID bundleID: String
    ) async -> Result<String, BrowserAppleScriptError> {
        _ = bundleID
        executedScripts.append(script)
        let out = context.evaluateScript(script)
        if let exc = context.exception {
            let msg = exc.toString() ?? "JS error"
            context.exception = nil
            return .failure(.executionFailed(msg))
        }
        return .success(out?.toString() ?? "")
    }
}

@MainActor
private final class MutableDropTargetState {
    var bundleID: String?
    var quartzPoint: CGPoint

    init(bundleID: String?, quartzPoint: CGPoint = CGPoint(x: 80, y: 60)) {
        self.bundleID = bundleID
        self.quartzPoint = quartzPoint
    }
}

// MARK: - Capture Stack Staging Mode & Web / IM App Drag-Upload Tests

@MainActor
final class CaptureStackAndWebUploadTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var preferencesStore: PreferencesStore!
    private var coordinator: AppCoordinator!
    private var tempOutputFolders: [URL] = []

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "com.jiest.tests.capturestack.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        preferencesStore = PreferencesStore(userDefaults: defaults)
        coordinator = AppBootstrap.makeCoordinator(preferencesStore: preferencesStore)
        coordinator.start(isUnitTestHost: true)
    }

    override func tearDown() async throws {
        coordinator.closeCaptureStack()
        coordinator.systemServices.hotkeys.unregisterAll()
        if let editorMgr = coordinator.uiServices.editorWindows as? EditorWindowManager {
            editorMgr.activeEditorController?.close()
            editorMgr.preferencesController?.close()
        }
        for folder in tempOutputFolders {
            try? FileManager.default.removeItem(at: folder)
        }
        tempOutputFolders.removeAll()
        defaults.removePersistentDomain(forName: suiteName)
        coordinator = nil
        preferencesStore = nil
        defaults = nil
        suiteName = nil
        try await super.tearDown()
    }

    private func makeSolidImage(width: Int = 160, height: Int = 120, color: BSColor = .white) -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(color.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    private func makeCaptureResult(
        mode: CaptureMode,
        width: Int = 180,
        height: Int = 120,
        color: BSColor = .white,
        appName: String = "Safari"
    ) -> CaptureResult {
        let img = makeSolidImage(width: width, height: height, color: color)
        let meta = CaptureMetadata(
            capturedAt: Date(),
            mode: mode,
            sourceAppName: appName,
            sourceWindowTitle: "\(appName) Window",
            backingScaleFactor: 2.0
        )
        return CaptureResult(image: img, scaleFactor: 2.0, metadata: meta)
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("JiestStackTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempOutputFolders.append(dir)
        return dir
    }

    // MARK: - 1. Hotkey & Manual Transaction Lifecycle + Multi-Mode Capture Routing

    func testTransactionLifecycleViaHotkeyAndMultiModeCapturesPreserveStackUntilManualClose() throws {
        let stack = try XCTUnwrap(coordinator.uiServices.captureStack as? CaptureStackWindowManager)
        XCTAssertEqual(stack.state, .idle)
        XCTAssertTrue(stack.items.isEmpty)
        XCTAssertFalse(stack.isFloatingWindowVisible)

        // Configure shortcut for `.toggleCaptureStack` in Preferences
        let stackHotkey = KeyCombo(keyCode: UInt32(kVK_ANSI_S), modifiers: [.command, .option, .shift])
        preferencesStore.update { $0.hotkeys[.toggleCaptureStack] = stackHotkey }
        XCTAssertEqual(preferencesStore.preferences.hotkeys[.toggleCaptureStack], stackHotkey)

        // 1. Trigger hotkey once -> opens transaction (.recording) and presents floating window at top-left
        coordinator.triggerHotkey(.toggleCaptureStack)
        XCTAssertEqual(stack.state, .recording)
        XCTAssertTrue(stack.isFloatingWindowVisible)
        let anchorOrigin = try XCTUnwrap(stack.initialAnchorOrigin)

        // Verify MenuBar reflects active recording state
        let menuBar = try XCTUnwrap(coordinator.uiServices.menuBar as? MenuBarManager)
        menuBar.install(coordinator: coordinator)
        menuBar.refreshMenu()
        let activeMenuTitles = menuBar.currentMenu.items.map(\.title)
        XCTAssertTrue(
            activeMenuTitles.contains(L10n.tr("menubar.capture_stack_finish", 0)),
            "Expected finish stack menu item while recording; got \(activeMenuTitles)"
        )

        // 2. Capture multiple screenshots across Area, Fullscreen, Active Window, and Any Window modes.
        //    None of these capture modes may interrupt or end the active stack transaction!
        let shotArea = makeCaptureResult(mode: .area, color: BSColor(r8: 240, g8: 245, b8: 255))
        let shotFull = makeCaptureResult(mode: .fullscreen, color: BSColor(r8: 220, g8: 250, b8: 230))
        let shotWin = makeCaptureResult(mode: .activeWindow, color: BSColor(r8: 255, g8: 235, b8: 220))
        let shotAnyWin = makeCaptureResult(mode: .anyWindow, color: BSColor(r8: 245, g8: 230, b8: 255))

        coordinator.handleCaptureCompletion(shotArea, mode: .area)
        XCTAssertEqual(stack.state, .recording)
        XCTAssertEqual(stack.items.count, 1)

        coordinator.handleCaptureCompletion(shotFull, mode: .fullscreen)
        XCTAssertEqual(stack.state, .recording)
        XCTAssertEqual(stack.items.count, 2)

        coordinator.handleCaptureCompletion(shotWin, mode: .activeWindow)
        XCTAssertEqual(stack.state, .recording)
        XCTAssertEqual(stack.items.count, 3)

        coordinator.handleCaptureCompletion(shotAnyWin, mode: .anyWindow)
        XCTAssertEqual(stack.state, .recording)
        XCTAssertEqual(stack.items.count, 4)
        XCTAssertEqual(stack.items.map(\.id), [shotArea.id, shotFull.id, shotWin.id, shotAnyWin.id])

        // 3. Trigger hotkey a second time -> ends/commits transaction (.committed), keeping floating window open at top-left!
        coordinator.triggerHotkey(.toggleCaptureStack)
        XCTAssertEqual(stack.state, .committed)
        XCTAssertTrue(stack.isFloatingWindowVisible)
        XCTAssertEqual(stack.items.count, 4)
        XCTAssertEqual(stack.initialAnchorOrigin, anchorOrigin)

        // Captures taken AFTER ending transaction do NOT enter the committed stack
        let postCommitShot = makeCaptureResult(mode: .area)
        coordinator.handleCaptureCompletion(postCommitShot, mode: .area)
        XCTAssertEqual(stack.items.count, 4)

        // Re-opening transaction while floating window still has data appends without destroying existing items!
        coordinator.startCaptureStackTransaction()
        XCTAssertEqual(stack.state, .recording)
        XCTAssertEqual(stack.items.count, 4)
        let appendedShot = makeCaptureResult(mode: .fullscreen)
        coordinator.handleCaptureCompletion(appendedShot, mode: .fullscreen)
        XCTAssertEqual(stack.items.count, 5)
        coordinator.finishCaptureStackTransaction()
        XCTAssertEqual(stack.state, .committed)
        XCTAssertEqual(stack.items.count, 5)

        // 4. Materialized files remain alive until manual close
        let materialized = try stack.materializeDragFiles()
        XCTAssertEqual(materialized.count, 5)
        for file in materialized {
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.fileURL.path))
        }

        // 5. ONLY manual close destroys stack items and deletes temporary files on disk
        coordinator.closeCaptureStack()
        XCTAssertEqual(stack.state, .idle)
        XCTAssertFalse(stack.isFloatingWindowVisible)
        XCTAssertTrue(stack.items.isEmpty)
        for file in materialized {
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: file.fileURL.path),
                "Materialized temp file must be deleted on manual close: \(file.fileURL.path)"
            )
        }
    }

    // MARK: - 2. Anytime Editing (Arrows & Text Comments) Live-Syncs Back to Stack & Exported Files

    func testEditingStagedScreenshotsWithArrowsAndCommentsLiveSyncsDuringRecordingAndCommittedStates() throws {
        let stack = try XCTUnwrap(coordinator.uiServices.captureStack as? CaptureStackWindowManager)
        preferencesStore.update { $0.saveFormat = .png }

        coordinator.startCaptureStackTransaction()
        let whiteShot1 = makeCaptureResult(mode: .area, width: 200, height: 150, color: .white)
        let whiteShot2 = makeCaptureResult(mode: .fullscreen, width: 200, height: 150, color: .white)
        coordinator.handleCaptureCompletion(whiteShot1, mode: .area)
        coordinator.handleCaptureCompletion(whiteShot2, mode: .fullscreen)
        XCTAssertEqual(stack.items.count, 2)

        // Edit Shot #1 WHILE transaction is still `.recording` (add a bold red arrow + text annotation)
        stack.openItemInEditor(id: whiteShot1.id)
        let session1 = try XCTUnwrap(coordinator.uiServices.editorWindows.activeSession)
        XCTAssertEqual(session1.document.id, whiteShot1.id)

        var redArrowStyle = AnnotationStyle()
        redArrowStyle.strokeColor = .annotationRed
        redArrowStyle.customBorderWidth = 10
        redArrowStyle.hasShadow = false

        session1.addAnnotation(
            Annotation(
                kind: .arrow(start: CGPoint(x: 20, y: 75), end: CGPoint(x: 180, y: 75), controlPoint: nil),
                style: redArrowStyle
            )
        )
        session1.addAnnotation(
            Annotation(
                kind: .text(origin: CGPoint(x: 30, y: 20), boxSize: nil, content: "Fix bug here"),
                style: redArrowStyle
            )
        )

        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(stack.state, .recording, "Editing a staged screenshot must NOT interrupt the active transaction")
        XCTAssertEqual(stack.items[0].annotationCount, 2)
        XCTAssertGreaterThan(stack.items[0].revision, 1)

        // Commit transaction, then edit Shot #2 AFTER transaction ended (`.committed`)
        coordinator.finishCaptureStackTransaction()
        XCTAssertEqual(stack.state, .committed)

        stack.openItemInEditor(id: whiteShot2.id)
        let session2 = try XCTUnwrap(coordinator.uiServices.editorWindows.activeSession)
        session2.addAnnotation(
            Annotation(
                kind: .arrow(start: CGPoint(x: 15, y: 75), end: CGPoint(x: 185, y: 75), controlPoint: nil),
                style: redArrowStyle
            )
        )
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(stack.items[1].annotationCount, 1)

        // Verify materialized drag files & batch-saved files contain the rendered red arrow pixels!
        let dragFiles = try stack.materializeDragFiles()
        XCTAssertEqual(dragFiles.count, 2)

        let decoded1 = try coordinator.toolsServices.imageEncoding.decodeImage(from: dragFiles[0].fileURL)
        let midColor1 = try XCTUnwrap(
            coordinator.toolsServices.imageProcessing.samplePixelColor(
                at: CGPoint(x: 100, y: 75),
                in: decoded1.image
            )
        )
        XCTAssertGreaterThan(midColor1.red, 0.75, "Rendered drag file #1 must include red arrow annotation")
        XCTAssertLessThan(midColor1.green, 0.35, "Rendered drag file #1 must include red arrow annotation")

        // Batch save all staged screenshots to a user-selected directory
        let chosenSaveDir = try makeTempDirectory()
        let savedURLs = try stack.saveAll(to: chosenSaveDir)
        XCTAssertEqual(savedURLs.count, 2)
        XCTAssertNotEqual(savedURLs[0].lastPathComponent, savedURLs[1].lastPathComponent)
        for url in savedURLs {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        }

        // Batch save must NOT destroy or close the stack floating window
        XCTAssertEqual(stack.state, .committed)
        XCTAssertEqual(stack.items.count, 2)
        XCTAssertTrue(stack.isFloatingWindowVisible)
    }

    // MARK: - 3. Whole-Window Drag Snap-Back & Native IM App Pass-Through (WeChat / Slack / Feishu)

    func testWholeWindowDragToWeChatOrIMAppPassesCanonicalImageFilesAndSnapsBackWithoutClosing() async throws {
        let targetState = MutableDropTargetState(bundleID: "com.tencent.xinWeChat", quartzPoint: CGPoint(x: 780, y: 400))
        let mockJS = InProcessDOMJavaScriptExecutor()
        let bridge = BrowserStackUploadBridge(jsExecutor: mockJS) { _ in
            BrowserStackUploadBridge.TargetWindowHit(
                ownerPID: 99999,
                bundleIdentifier: targetState.bundleID,
                windowBoundsQuartz: CGRect(x: 0, y: 0, width: 1200, height: 800),
                dropPointQuartz: targetState.quartzPoint
            )
        }

        let stack = CaptureStackWindowManager(
            preferencesStore: preferencesStore,
            canvas: coordinator.canvasServices,
            tools: coordinator.toolsServices,
            system: coordinator.systemServices,
            browserUploadBridge: bridge
        )
        stack.configure(coordinator: coordinator)
        defer { stack.closeFloatingWindowAndDestroyData() }

        // Even if user configured HEIC for disk saves, drag-out files must materialize as inline-compatible PNG/JPEG
        preferencesStore.update { $0.saveFormat = .heic }

        stack.startTransaction()
        stack.pushCapture(ScreenshotDocument(captureResult: makeCaptureResult(mode: .area)))
        stack.pushCapture(ScreenshotDocument(captureResult: makeCaptureResult(mode: .activeWindow)))
        stack.finishTransaction()

        let initialOrigin = try XCTUnwrap(stack.initialAnchorOrigin)
        let dragFiles = try stack.materializeDragFiles()
        XCTAssertEqual(dragFiles.count, 2)
        for file in dragFiles {
            XCTAssertFalse(file.fileURL.path.hasPrefix("/var/"), "Expected canonical /private/var path, got \(file.fileURL.path)")
            XCTAssertTrue(["png", "jpg"].contains(file.fileURL.pathExtension.lowercased()))
            let attrs = try FileManager.default.attributesOfItem(atPath: file.fileURL.path)
            let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
            XCTAssertEqual(perms & 0o444, 0o444, "Dragged file must be readable by target IM app")
        }

        // Simulate dragging the floating window far across the screen into WeChat at (780, 320)
        let outcome = await stack.handleCompletedWholeWindowDrag(
            endedAt: NSPoint(x: 780, y: 320),
            grabOffset: NSPoint(x: 40, y: 40),
            operation: .copy,
            animatedSnapBack: false
        )

        XCTAssertEqual(outcome, .nativeAppPassThrough(bundleIdentifier: "com.tencent.xinWeChat"))
        XCTAssertTrue(mockJS.executedScripts.isEmpty, "Dropping onto WeChat must not execute browser AppleScript")

        // Floating window MUST snap right back to its initial top-left position and MUST NOT close!
        XCTAssertEqual(stack.currentWindowFrame?.origin, initialOrigin)
        XCTAssertEqual(stack.state, .committed)
        XCTAssertTrue(stack.isFloatingWindowVisible)
        XCTAssertEqual(stack.items.count, 2)
        XCTAssertEqual(stack.completedDragCount, 1)

        for file in dragFiles {
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.fileURL.path))
        }

        // Can drag a second time (e.g., into Slack `com.tinyspeck.slackmacgap`) and snap back again!
        targetState.bundleID = "com.tinyspeck.slackmacgap"
        let secondOutcome = await stack.handleCompletedWholeWindowDrag(
            endedAt: NSPoint(x: 920, y: 260),
            grabOffset: NSPoint(x: 30, y: 30),
            operation: .copy,
            animatedSnapBack: false
        )
        XCTAssertEqual(secondOutcome, .nativeAppPassThrough(bundleIdentifier: "com.tinyspeck.slackmacgap"))
        XCTAssertEqual(stack.currentWindowFrame?.origin, initialOrigin)
        XCTAssertEqual(stack.completedDragCount, 2)
        XCTAssertEqual(stack.items.count, 2)
    }

    // MARK: - 4. Browser DOM Integration: Multi-File <input type="file" multiple> (One-Shot Batch)

    func testWebUploadDeliversAllFilesInOneBatchToMultiFileHTMLInput() async throws {
        let executor = InProcessDOMJavaScriptExecutor()
        executor.resetDOMAndEvaluate("""
        const input = document.createElement('input');
        input.setAttribute('id', 'multiInput');
        input.setAttribute('type', 'file');
        input.setAttribute('multiple', 'multiple');
        input._rect = { left: 20, top: 20, width: 300, height: 120 };
        document.body.appendChild(input);

        window.changeEvents = [];
        input.addEventListener('change', (e) => {
          window.changeEvents.push(Array.from(e.target.files).map(f => f.name));
        });
        """)

        let bridge = BrowserStackUploadBridge(jsExecutor: executor) { _ in
            BrowserStackUploadBridge.TargetWindowHit(
                ownerPID: 12345,
                bundleIdentifier: "com.google.Chrome",
                windowBoundsQuartz: CGRect(x: 0, y: 0, width: 800, height: 600),
                dropPointQuartz: CGPoint(x: 80, y: 60)
            )
        }

        let stack = CaptureStackWindowManager(
            preferencesStore: preferencesStore,
            canvas: coordinator.canvasServices,
            tools: coordinator.toolsServices,
            system: coordinator.systemServices,
            browserUploadBridge: bridge
        )
        stack.configure(coordinator: coordinator)
        defer { stack.closeFloatingWindowAndDestroyData() }

        stack.startTransaction()
        for _ in 0..<3 {
            stack.pushCapture(ScreenshotDocument(captureResult: makeCaptureResult(mode: .area)))
        }
        stack.finishTransaction()

        let outcome = await stack.handleCompletedWholeWindowDrag(
            endedAt: NSPoint(x: 80, y: 540),
            operation: .copy,
            animatedSnapBack: false
        )
        XCTAssertEqual(outcome, .webBatchMultiFile(count: 3))

        let eventsJSON = executor.evalString("JSON.stringify(window.changeEvents)")
        let parsed = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(eventsJSON.utf8)) as? [[String]]
        )
        XCTAssertEqual(parsed.count, 1, "Multi-file <input multiple> must receive all 3 screenshots in a single batch change event")
        XCTAssertEqual(parsed.first?.count, 3)
    }

    // MARK: - 5. Browser DOM Integration: Single-File <input type="file"> (Sequential Wait-For-Success)

    func testWebUploadDeliversSequentiallyWaitingForEachFetchUploadOnSingleFileHTMLInput() async throws {
        let executor = InProcessDOMJavaScriptExecutor()
        executor.resetDOMAndEvaluate("""
        const input = document.createElement('input');
        input.setAttribute('id', 'singleInput');
        input.setAttribute('type', 'file');
        input._rect = { left: 20, top: 20, width: 300, height: 120 };
        document.body.appendChild(input);

        window.uploadTimeline = [];
        window.inFlight = 0;
        window.maxConcurrent = 0;

        window.fetch = function(url, opts) {
          const fileName = opts && opts.headers && opts.headers['X-File-Name'];
          window.inFlight++;
          window.maxConcurrent = Math.max(window.maxConcurrent, window.inFlight);
          window.uploadTimeline.push('start:' + fileName);
          return new Promise((resolve) => {
            setTimeout(() => {
              window.inFlight--;
              window.uploadTimeline.push('done:' + fileName);
              resolve({ ok: true, status: 200 });
            }, 90);
          });
        };

        input.addEventListener('change', (e) => {
          if (e.target.files.length !== 1) {
            window.uploadTimeline.push('error:count=' + e.target.files.length);
            return;
          }
          const f = e.target.files[0];
          window.fetch('/upload', { method: 'POST', body: f, headers: { 'X-File-Name': f.name } });
        });
        """)

        let bridge = BrowserStackUploadBridge(jsExecutor: executor) { _ in
            BrowserStackUploadBridge.TargetWindowHit(
                ownerPID: 12345,
                bundleIdentifier: "com.google.Chrome",
                windowBoundsQuartz: CGRect(x: 0, y: 0, width: 800, height: 600),
                dropPointQuartz: CGPoint(x: 80, y: 60)
            )
        }

        let stack = CaptureStackWindowManager(
            preferencesStore: preferencesStore,
            canvas: coordinator.canvasServices,
            tools: coordinator.toolsServices,
            system: coordinator.systemServices,
            browserUploadBridge: bridge
        )
        stack.configure(coordinator: coordinator)
        defer { stack.closeFloatingWindowAndDestroyData() }

        stack.startTransaction()
        for _ in 0..<3 {
            stack.pushCapture(ScreenshotDocument(captureResult: makeCaptureResult(mode: .area)))
        }
        stack.finishTransaction()

        let materialized = try stack.materializeDragFiles()
        let outcome = await stack.handleCompletedWholeWindowDrag(
            endedAt: NSPoint(x: 80, y: 540),
            operation: .copy,
            animatedSnapBack: false
        )
        XCTAssertEqual(outcome, .webSequentialSingleFile(count: 3))

        let timelineJSON = executor.evalString("JSON.stringify(window.uploadTimeline)")
        let maxConcurrentStr = executor.evalString("String(window.maxConcurrent)")
        let timeline = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(timelineJSON.utf8)) as? [String]
        )

        let expectedTimeline = [
            "start:\(materialized[0].filename)",
            "done:\(materialized[0].filename)",
            "start:\(materialized[1].filename)",
            "done:\(materialized[1].filename)",
            "start:\(materialized[2].filename)",
            "done:\(materialized[2].filename)"
        ]
        XCTAssertEqual(maxConcurrentStr, "1", "Single-file upload must never overlap concurrent uploads")
        XCTAssertEqual(
            timeline,
            expectedTimeline,
            "Each screenshot must wait for the previous upload to succeed before injecting the next"
        )
    }

    // MARK: - 6. Browser DOM Integration: Custom DIV onDragOver / onDrop (Multi-File & Single-File XHR)

    func testWebUploadSupportsBothMultiFileAndSingleFileCustomDivOnDropControls() async throws {
        let executor = InProcessDOMJavaScriptExecutor()
        executor.resetDOMAndEvaluate("""
        const multiDiv = document.createElement('div');
        multiDiv.setAttribute('id', 'multiDiv');
        multiDiv._rect = { left: 20, top: 20, width: 320, height: 140 };
        document.body.appendChild(multiDiv);

        const singleDiv = document.createElement('div');
        singleDiv.setAttribute('id', 'singleDiv');
        singleDiv._rect = { left: 20, top: 220, width: 320, height: 140 };
        document.body.appendChild(singleDiv);

        window.multiDivDrops = [];
        multiDiv.addEventListener('dragover', (e) => { e.preventDefault(); });
        multiDiv.addEventListener('drop', (e) => {
          e.preventDefault();
          const names = [];
          for (const file of Array.from(e.dataTransfer.files)) {
            const fd = new FormData();
            fd.append('file', file);
            names.push(file.name);
          }
          window.multiDivDrops.push(names);
        });

        window.singleDivTimeline = [];
        window.singleDivInFlight = 0;
        window.singleDivMaxConcurrent = 0;

        XMLHttpRequest.prototype.send = function(body) {
          const fileName = (body && body.get && body.get('file') && body.get('file').name) || 'unknown';
          window.singleDivInFlight++;
          window.singleDivMaxConcurrent = Math.max(window.singleDivMaxConcurrent, window.singleDivInFlight);
          window.singleDivTimeline.push('xhr-start:' + fileName);
          const self = this;
          setTimeout(() => {
            window.singleDivInFlight--;
            window.singleDivTimeline.push('xhr-done:' + fileName);
            self.dispatchEvent(new Event('load'));
            self.dispatchEvent(new Event('loadend'));
          }, 80);
        };

        singleDiv.addEventListener('dragover', (e) => { e.preventDefault(); });
        singleDiv.addEventListener('drop', (e) => {
          e.preventDefault();
          // Pure custom DIV that consumes e.dataTransfer.files[0] only (no <input>, no data-multiple="false")
          const firstFile = e.dataTransfer.files[0];
          if (!firstFile) return;
          const fd = new FormData();
          fd.append('file', firstFile);
          const xhr = new XMLHttpRequest();
          xhr.open('POST', '/upload-single');
          xhr.send(fd);
        });
        """)

        let targetState = MutableDropTargetState(bundleID: "com.apple.Safari", quartzPoint: CGPoint(x: 100, y: 70))
        let bridge = BrowserStackUploadBridge(jsExecutor: executor) { _ in
            BrowserStackUploadBridge.TargetWindowHit(
                ownerPID: 22222,
                bundleIdentifier: targetState.bundleID,
                windowBoundsQuartz: CGRect(x: 0, y: 0, width: 800, height: 600),
                dropPointQuartz: targetState.quartzPoint
            )
        }

        let stack = CaptureStackWindowManager(
            preferencesStore: preferencesStore,
            canvas: coordinator.canvasServices,
            tools: coordinator.toolsServices,
            system: coordinator.systemServices,
            browserUploadBridge: bridge
        )
        stack.configure(coordinator: coordinator)
        defer { stack.closeFloatingWindowAndDestroyData() }

        stack.startTransaction()
        for _ in 0..<3 {
            stack.pushCapture(ScreenshotDocument(captureResult: makeCaptureResult(mode: .fullscreen)))
        }
        stack.finishTransaction()
        let files = try stack.materializeDragFiles()

        // Part A: Drop onto #multiDiv -> all 3 screenshots delivered in 1 drop event!
        let multiOutcome = await stack.handleCompletedWholeWindowDrag(
            endedAt: NSPoint(x: 100, y: 530),
            operation: .copy,
            animatedSnapBack: false
        )
        XCTAssertEqual(multiOutcome, .webBatchMultiFile(count: 3))

        let multiDropsJSON = executor.evalString("JSON.stringify(window.multiDivDrops)")
        let multiDrops = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(multiDropsJSON.utf8)) as? [[String]]
        )
        XCTAssertEqual(multiDrops.count, 1)
        XCTAssertEqual(multiDrops.first, files.map(\.filename))

        // Part B: Drop the SAME still-open stack onto #singleDiv (top: 220..360) -> auto-detects single-file
        // consumption and sequentially dispatches files 1 -> wait XHR done -> 2 -> wait XHR done -> 3!
        targetState.quartzPoint = CGPoint(x: 100, y: 270)
        let singleOutcome = await stack.handleCompletedWholeWindowDrag(
            endedAt: NSPoint(x: 100, y: 330),
            operation: .copy,
            animatedSnapBack: false
        )
        XCTAssertEqual(singleOutcome, .webSequentialSingleFile(count: 3))

        let singleTimelineJSON = executor.evalString("JSON.stringify(window.singleDivTimeline)")
        let singleMaxConc = executor.evalString("String(window.singleDivMaxConcurrent)")
        let singleTimeline = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(singleTimelineJSON.utf8)) as? [String]
        )

        XCTAssertEqual(singleMaxConc, "1")
        XCTAssertEqual(
            singleTimeline,
            [
                "xhr-start:\(files[0].filename)",
                "xhr-done:\(files[0].filename)",
                "xhr-start:\(files[1].filename)",
                "xhr-done:\(files[1].filename)",
                "xhr-start:\(files[2].filename)",
                "xhr-done:\(files[2].filename)"
            ]
        )
    }

    // MARK: - 7. Removing Any Arbitrary Middle Screenshot from Capture Stack

    func testRemovingArbitraryMiddleScreenshotsUpdatesSelectionDeletesTempFileAndExportsRemainingItems() async throws {
        let executor = InProcessDOMJavaScriptExecutor()
        executor.resetDOMAndEvaluate("""
        const input = document.createElement('input');
        input.setAttribute('id', 'multiInput');
        input.setAttribute('type', 'file');
        input.setAttribute('multiple', 'multiple');
        input._rect = { left: 20, top: 20, width: 300, height: 120 };
        document.body.appendChild(input);

        window.uploadedBatches = [];
        input.addEventListener('change', (e) => {
          window.uploadedBatches.push(Array.from(e.target.files).map(f => f.name));
        });
        """)

        let bridge = BrowserStackUploadBridge(jsExecutor: executor) { _ in
            BrowserStackUploadBridge.TargetWindowHit(
                ownerPID: 33333,
                bundleIdentifier: "com.google.Chrome",
                windowBoundsQuartz: CGRect(x: 0, y: 0, width: 800, height: 600),
                dropPointQuartz: CGPoint(x: 80, y: 60)
            )
        }

        let stack = CaptureStackWindowManager(
            preferencesStore: preferencesStore,
            canvas: coordinator.canvasServices,
            tools: coordinator.toolsServices,
            system: coordinator.systemServices,
            browserUploadBridge: bridge
        )
        stack.configure(coordinator: coordinator)
        defer { stack.closeFloatingWindowAndDestroyData() }

        let shot1 = makeCaptureResult(mode: .area, color: BSColor(r8: 255, g8: 200, b8: 200))
        let shot2 = makeCaptureResult(mode: .fullscreen, color: BSColor(r8: 200, g8: 255, b8: 200))
        let shot3 = makeCaptureResult(mode: .activeWindow, color: BSColor(r8: 200, g8: 200, b8: 255))
        let shot4 = makeCaptureResult(mode: .anyWindow, color: BSColor(r8: 255, g8: 255, b8: 200))

        stack.startTransaction()
        stack.pushCapture(ScreenshotDocument(captureResult: shot1))
        stack.pushCapture(ScreenshotDocument(captureResult: shot2))
        stack.pushCapture(ScreenshotDocument(captureResult: shot3))
        stack.pushCapture(ScreenshotDocument(captureResult: shot4))
        XCTAssertEqual(stack.items.map(\.id), [shot1.id, shot2.id, shot3.id, shot4.id])
        XCTAssertEqual(stack.selectedItemID, shot4.id)

        // Materialize all 4 files first so we can verify removing a middle item deletes its disk file
        let initialFiles = try stack.materializeDragFiles()
        XCTAssertEqual(initialFiles.count, 4)
        let removedMiddleFile2URL = initialFiles[1].fileURL
        let removedMiddleFile3URL = initialFiles[2].fileURL
        XCTAssertTrue(FileManager.default.fileExists(atPath: removedMiddleFile2URL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: removedMiddleFile3URL.path))

        // 1. Remove non-selected middle item #2 (`shot2`) while recording -> selection stays on `shot4`
        XCTAssertTrue(stack.removeItem(id: shot2.id))
        XCTAssertFalse(stack.removeItem(id: shot2.id), "Removing an already-removed ID returns false")
        XCTAssertEqual(stack.items.map(\.id), [shot1.id, shot3.id, shot4.id])
        XCTAssertEqual(stack.selectedItemID, shot4.id)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: removedMiddleFile2URL.path),
            "Removed middle item's temporary file must be unlinked immediately"
        )

        // 2. Finish transaction (.committed), select middle item `shot3` (index 1 of 3), and remove selected item!
        stack.finishTransaction()
        XCTAssertEqual(stack.state, .committed)
        stack.selectedItemID = shot3.id
        XCTAssertTrue(stack.removeSelectedItem())
        XCTAssertEqual(stack.items.map(\.id), [shot1.id, shot4.id])
        XCTAssertEqual(
            stack.selectedItemID,
            shot4.id,
            "Removing selected middle item must advance selection cleanly to the item at its slot"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: removedMiddleFile3URL.path))

        // 3. Batch save & web drag upload must export ONLY the remaining 2 items (`shot1` and `shot4`)
        let saveDir = try makeTempDirectory()
        let savedURLs = try stack.saveAll(to: saveDir)
        XCTAssertEqual(savedURLs.count, 2)

        let dropOutcome = await stack.handleCompletedWholeWindowDrag(
            endedAt: NSPoint(x: 80, y: 540),
            operation: .copy,
            animatedSnapBack: false
        )
        XCTAssertEqual(dropOutcome, .webBatchMultiFile(count: 2))
        let batchesJSON = executor.evalString("JSON.stringify(window.uploadedBatches)")
        let batches = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(batchesJSON.utf8)) as? [[String]]
        )
        XCTAssertEqual(batches.count, 1)
        XCTAssertEqual(batches.first, [initialFiles[0].filename, initialFiles[3].filename])

        // 4. Removing remaining items keeps the floating card open (only manual close destroys the card)
        XCTAssertTrue(stack.removeItem(id: shot1.id))
        XCTAssertTrue(stack.removeItem(id: shot4.id))
        XCTAssertTrue(stack.items.isEmpty)
        XCTAssertNil(stack.selectedItemID)
        XCTAssertTrue(stack.isFloatingWindowVisible, "Emptying items must not auto-close the stack floating window")
    }

    // MARK: - 8. Normal Editor Window Rightmost 【完成并复制剪切板】 Icon + Text Button

    func testEditorRightmostFinishAndCopyButtonCommitsInlineTextCopiesRenderedImageAndClosesWindow() throws {
        let previousLang = LocalizationManager.shared.preferredLanguage
        defer { LocalizationManager.shared.apply(language: previousLang) }

        final class InMemoryClipboardService: ExportAndClipboardServicing {
            private let backing: ExportAndClipboardService
            private let encoding: any ImageEncodingServicing
            var lastCopiedImage: (image: CGImage, scaleFactor: CGFloat)?

            init(backing: ExportAndClipboardService, encoding: any ImageEncodingServicing) {
                self.backing = backing
                self.encoding = encoding
            }

            func copyImageToClipboard(_ image: CGImage, scaleFactor: CGFloat, preferences: AppPreferences) throws {
                let encoded = try encoding.encode(
                    image,
                    format: .png,
                    quality: preferences.lossyQuality,
                    scaleFactor: max(scaleFactor, 1.0),
                    downscaleTo1x: preferences.downscaleRetinaTo1x
                )
                let decoded = try encoding.decodeImage(from: encoded.data)
                lastCopiedImage = (decoded, preferences.downscaleRetinaTo1x ? 1.0 : scaleFactor)
                try? backing.copyImageToClipboard(image, scaleFactor: scaleFactor, preferences: preferences)
            }

            func copyTextToClipboard(_ text: String) { backing.copyTextToClipboard(text) }
            func copyBase64ToClipboard(_ image: CGImage, scaleFactor: CGFloat, preferences: AppPreferences) throws {
                try backing.copyBase64ToClipboard(image, scaleFactor: scaleFactor, preferences: preferences)
            }
            func readImageFromClipboard() -> (image: CGImage, scaleFactor: CGFloat)? { lastCopiedImage }
            func saveImage(_ image: CGImage, metadata: CaptureMetadata, preferences: AppPreferences, customURL: URL?) throws -> URL {
                try backing.saveImage(image, metadata: metadata, preferences: preferences, customURL: customURL)
            }
            func presentSaveAsPanel(for image: CGImage, metadata: CaptureMetadata, preferences: AppPreferences, completion: @escaping @MainActor (Result<URL, Error>) -> Void) {
                backing.presentSaveAsPanel(for: image, metadata: metadata, preferences: preferences, completion: completion)
            }
            func makeFilePromiseProvider(for image: CGImage, metadata: CaptureMetadata, preferences: AppPreferences) -> NSFilePromiseProvider {
                backing.makeFilePromiseProvider(for: image, metadata: metadata, preferences: preferences)
            }
            func printImage(_ image: CGImage, scaleFactor: CGFloat) { backing.printImage(image, scaleFactor: scaleFactor) }
            func revealInFinder(_ url: URL) { backing.revealInFinder(url) }
            func presentShareSheet(for image: CGImage, fileURL: URL?, relativeTo view: NSView?) {
                backing.presentShareSheet(for: image, fileURL: fileURL, relativeTo: view)
            }
        }

        let baseSystem = SystemModule.makeServices(
            preferencesStore: preferencesStore,
            tools: coordinator.toolsServices
        )
        let backingClipboard = ExportAndClipboardService(
            imageEncoding: coordinator.toolsServices.imageEncoding,
            imageProcessing: coordinator.toolsServices.imageProcessing
        )
        let clipboardSpy = InMemoryClipboardService(
            backing: backingClipboard,
            encoding: coordinator.toolsServices.imageEncoding
        )
        let customSystem = SystemModuleServices(
            hotkeys: baseSystem.hotkeys,
            exportClipboard: clipboardSpy,
            s3Upload: baseSystem.s3Upload,
            sessionHistory: baseSystem.sessionHistory,
            library: baseSystem.library,
            urlRouter: baseSystem.urlRouter,
            launchAtLogin: baseSystem.launchAtLogin
        )
        let customUI = UIModule.makeServices(
            preferencesStore: preferencesStore,
            canvas: coordinator.canvasServices,
            tools: coordinator.toolsServices,
            system: customSystem
        )
        let localCoordinator = AppCoordinator(
            preferencesStore: preferencesStore,
            captureServices: coordinator.captureServices,
            canvasServices: coordinator.canvasServices,
            toolsServices: coordinator.toolsServices,
            uiServices: customUI,
            systemServices: customSystem
        )
        localCoordinator.start(isUnitTestHost: true)
        defer {
            localCoordinator.closeCaptureStack()
            localCoordinator.systemServices.hotkeys.unregisterAll()
            if let mgr = localCoordinator.uiServices.editorWindows as? EditorWindowManager {
                mgr.activeEditorController?.close()
            }
        }

        // Verify exact 3-language button title parity
        LocalizationManager.shared.apply(language: .simplifiedChinese)
        XCTAssertEqual(L10n.tr("editor.toolbar.finish_and_copy"), "完成并复制剪切板")
        LocalizationManager.shared.apply(language: .traditionalChinese)
        XCTAssertEqual(L10n.tr("editor.toolbar.finish_and_copy"), "完成並複製剪貼簿")
        LocalizationManager.shared.apply(language: .english)
        XCTAssertEqual(L10n.tr("editor.toolbar.finish_and_copy"), "Done & Copy")
        LocalizationManager.shared.apply(language: .simplifiedChinese)

        preferencesStore.update {
            $0.saveFormat = .png
            $0.downscaleRetinaTo1x = false
        }

        // Open a normal screenshot in the Editor window
        let whiteCapture = makeCaptureResult(mode: .area, width: 480, height: 240, color: .white)
        localCoordinator.uiServices.editorWindows.openEditor(for: whiteCapture)

        let editorManager = try XCTUnwrap(localCoordinator.uiServices.editorWindows as? EditorWindowManager)
        let editorController = try XCTUnwrap(editorManager.activeEditorController)
        let window = try XCTUnwrap(editorController.window)
        let contentView = try XCTUnwrap(window.contentView)
        XCTAssertFalse(editorController.isWindowClosed)

        // Layout the hosted toolbar hierarchy and verify the rightmost top-toolbar button is indeed at the far right edge
        window.alphaValue = 0.0
        window.orderBack(nil)
        window.layoutIfNeeded()
        contentView.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        let topBarProxies = contentView.subviews
            .filter { view in
                let name = String(describing: type(of: view))
                guard name.contains("KeyViewProxy") || name.contains("FocusRingView") else { return false }
                let rectInWin = view.convert(view.bounds, to: nil)
                return rectInWin.midY >= window.frame.height - 60 && rectInWin.width >= 16
            }
            .sorted { $0.convert($0.bounds, to: nil).maxX < $1.convert($1.bounds, to: nil).maxX }

        if let rightmostProxy = topBarProxies.last {
            let rightmostRect = rightmostProxy.convert(rightmostProxy.bounds, to: nil)
            XCTAssertGreaterThanOrEqual(
                rightmostRect.width,
                80,
                "Rightmost toolbar button must be the wider icon+text 【完成并复制剪切板】 button (got \(rightmostRect))"
            )
        }

        // Draw a bold red arrow across the center AND leave an active uncommitted inline NSTextView comment open!
        var redStyle = AnnotationStyle()
        redStyle.strokeColor = .annotationRed
        redStyle.customBorderWidth = 12
        redStyle.hasShadow = false
        editorController.session.addAnnotation(
            Annotation(
                kind: .arrow(start: CGPoint(x: 40, y: 120), end: CGPoint(x: 440, y: 120), controlPoint: nil),
                style: redStyle
            )
        )

        if let scrollContainer = editorController.canvasView as? CanvasContainerScrollView {
            scrollContainer.canvasView.beginInlineTextEditing(
                annotationID: nil,
                docOrigin: CGPoint(x: 80, y: 36),
                boxSize: CGSize(width: 120, height: 36),
                initialText: "批注"
            )
            XCTAssertNotNil(scrollContainer.canvasView.activeInlineTextView)
        }

        // Invoke 【完成并复制剪切板】
        let succeeded = editorController.viewModel.finishAndCopyToClipboard()
        XCTAssertTrue(succeeded)

        // 1. Uncommitted inline NSTextView was automatically committed into the document annotations
        XCTAssertEqual(editorController.session.document.annotations.count, 2)
        if let scrollContainer = editorController.canvasView as? CanvasContainerScrollView {
            XCTAssertNil(scrollContainer.canvasView.activeInlineTextView)
        }

        // 2. Rendered image (with red arrow annotation) was copied to the clipboard!
        let clipboardSnapshot = try XCTUnwrap(
            clipboardSpy.readImageFromClipboard(),
            "Clipboard must contain the rendered screenshot after clicking 【完成并复制剪切板】"
        )
        XCTAssertGreaterThanOrEqual(clipboardSnapshot.image.width, 480)
        XCTAssertGreaterThanOrEqual(clipboardSnapshot.image.height, 240)
        let arrowPixel = try XCTUnwrap(
            localCoordinator.toolsServices.imageProcessing.samplePixelColor(
                at: CGPoint(x: clipboardSnapshot.image.width / 2, y: clipboardSnapshot.image.height / 2),
                in: clipboardSnapshot.image
            )
        )
        XCTAssertGreaterThan(arrowPixel.red, 0.75, "Clipboard image must include the rendered red arrow annotation")
        XCTAssertLessThan(arrowPixel.green, 0.35, "Clipboard image must include the rendered red arrow annotation")

        // 3. Editor window was closed upon completion
        XCTAssertTrue(editorController.isWindowClosed, "Clicking 【完成并复制剪切板】 must close the editor window")
    }

    func testEditorSaveToChosenFolderCommitsEditsAndWritesIntoSelectedDirectory() throws {
        let previousLanguage = preferencesStore.preferences.appLanguage
        defer { LocalizationManager.shared.apply(language: previousLanguage) }

        // Verify 3-language button title & panel title parity
        LocalizationManager.shared.apply(language: .simplifiedChinese)
        XCTAssertEqual(L10n.tr("editor.toolbar.save_to_folder"), "保存")
        XCTAssertEqual(L10n.tr("editor.save_folder_panel.title"), "选择截图保存文件夹")
        LocalizationManager.shared.apply(language: .traditionalChinese)
        XCTAssertEqual(L10n.tr("editor.toolbar.save_to_folder"), "儲存")
        LocalizationManager.shared.apply(language: .english)
        XCTAssertEqual(L10n.tr("editor.toolbar.save_to_folder"), "Save")
        LocalizationManager.shared.apply(language: .simplifiedChinese)

        let defaultFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("JiestDefaultFolder-\(UUID().uuidString)", isDirectory: true)
        let chosenFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("JiestChosenFolder-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: defaultFolder)
            try? FileManager.default.removeItem(at: chosenFolder)
        }

        preferencesStore.update {
            $0.saveFolderPath = defaultFolder.path
            $0.saveFormat = .png
            $0.downscaleRetinaTo1x = false
        }

        let capture = makeCaptureResult(mode: .area, width: 320, height: 180, color: .white)
        coordinator.uiServices.editorWindows.openEditor(for: capture)

        let editorManager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        let editorController = try XCTUnwrap(editorManager.activeEditorController)
        defer { editorController.closeEditorWindow() }

        var redStyle = AnnotationStyle()
        redStyle.strokeColor = .annotationRed
        redStyle.customBorderWidth = 10
        redStyle.hasShadow = false
        editorController.session.addAnnotation(
            Annotation(
                kind: .arrow(start: CGPoint(x: 30, y: 90), end: CGPoint(x: 290, y: 90), controlPoint: nil),
                style: redStyle
            )
        )

        if let scrollContainer = editorController.canvasView as? CanvasContainerScrollView {
            scrollContainer.canvasView.beginInlineTextEditing(
                annotationID: nil,
                docOrigin: CGPoint(x: 60, y: 24),
                boxSize: CGSize(width: 110, height: 32),
                initialText: "保存测试"
            )
            XCTAssertNotNil(scrollContainer.canvasView.activeInlineTextView)
        }

        let savedURL = try XCTUnwrap(editorController.viewModel.saveImage(to: chosenFolder))
        XCTAssertEqual(savedURL.deletingLastPathComponent().standardizedFileURL, chosenFolder.standardizedFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: defaultFolder.path))
        XCTAssertEqual(editorController.session.document.annotations.count, 2)
        XCTAssertEqual(editorController.session.document.lastSavedURL?.standardizedFileURL, savedURL.standardizedFileURL)
        XCTAssertFalse(editorController.session.document.isDirty)
        XCTAssertFalse(editorController.isWindowClosed)

        let savedData = try Data(contentsOf: savedURL)
        let decoded = try coordinator.toolsServices.imageEncoding.decodeImage(from: savedData)
        let midPixel = try XCTUnwrap(
            coordinator.toolsServices.imageProcessing.samplePixelColor(
                at: CGPoint(x: decoded.width / 2, y: decoded.height / 2),
                in: decoded
            )
        )
        XCTAssertGreaterThan(midPixel.red, 0.75)
        XCTAssertLessThan(midPixel.green, 0.35)
    }
}
