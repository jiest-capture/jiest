# Jiest Presidio kernel

Jiest uses an on-device Rust port of the rule-based parts of [Presidio, revision 3efad13](https://github.com/data-privacy-stack/presidio/tree/3efad1328ddd9f94ffe20dccf4e181d1719ddcb3). The [upstream MIT license](../../Resources/Presidio-LICENSE.txt) ships with the app.

| Upstream component | Jiest implementation |
| --- | --- |
| [AnalyzerEngine](https://github.com/data-privacy-stack/presidio/blob/3efad1328ddd9f94ffe20dccf4e181d1719ddcb3/presidio-analyzer/presidio_analyzer/analyzer_engine.py) and [PatternRecognizer](https://github.com/data-privacy-stack/presidio/blob/3efad1328ddd9f94ffe20dccf4e181d1719ddcb3/presidio-analyzer/presidio_analyzer/pattern_recognizer.py) | Normalize full-width and invisible characters, run selected recognizers and validators, score local context, filter and deduplicate. Return offsets in the original text. |
| [ImageAnalyzerEngine](https://github.com/data-privacy-stack/presidio/blob/3efad1328ddd9f94ffe20dccf4e181d1719ddcb3/presidio-image-redactor/presidio_image_redactor/image_analyzer_engine.py) | Reuse Vision observations. Map recognized spans to each line's UTF-16 range. Swift requests the actual glyph bounds and renders masks on the existing canvas. |
| [AnonymizerEngine](https://github.com/data-privacy-stack/presidio/blob/3efad1328ddd9f94ffe20dccf4e181d1719ddcb3/presidio-anonymizer/presidio_anonymizer/anonymizer_engine.py) | Resolve overlapping text spans and apply replace, mask, redact, hash or keep. Image redaction uses Jiest's selected concealment mode. |

## Scope

- Enable **Use local Rust Presidio engine** under **Settings → Privacy**. It defaults to off, including when loading older preferences. Capture-time automation has its own switch.
- The [category mapping](../../Sources/Tools/PresidioKernelBridge.swift) limits analysis to enabled types. It covers contact information, addresses, IDs, cards, bank details, IPs, credentials, tokens, signed links and key material. Generic URLs are excluded from image redaction.
- The default score threshold is 0.5. Context scoring uses nearby text on the same line. Adjacent label and value boxes can share a line. Multi-line private keys project to individual payload rows.
- Existing custom ICU regular expressions stay in Swift. Custom keywords can also match normalized text, even if all built-in types are disabled.
- [SensitiveEntityScanner](../../Sources/Tools/SensitiveEntityScanner.swift) combines Rust results with native detection, including faces and QR codes. If Vision cannot locate the substring, the whole OCR line is masked. Engine failures propagate to the existing output blocker.
- The image API processes OCR text in memory and returns locations, types and scores. It uses no network service or Python runtime. OCR errors and unrecognized formats can cause missed detections. Review the image before sharing.

## Optional Chinese NER

- Configure absolute bundle paths with `presidio_configure_hanlp` and `presidio_set_hanlp_worker`. Neither function starts inference. Set `chinese_ai_mask` to a bitwise combination of 1 (CN_PERSON), 2 (CN_ORGANIZATION), 4 (CN_ADDRESS). The default is zero. Explicit entity filters also apply.
- The first eligible request starts the signed `jiest-ner` process. An anonymous socket carries UTF-8 text and returns only spans, labels and scores. The host applies contextual rules, restores Unicode scalar offsets and maps them to per-line UTF-16 offsets. The worker never receives pixels.
- Inference is serialized. Call `presidio_release_hanlp` when disabling the feature. After 60 idle seconds the same resources are released automatically. Model errors leave the selected rules running. A failed load has a 15-second retry delay.
- See [conversion, model restrictions and tests](../../docs/hanlp-benchmark.md). The app bundles only the selected weights, supporting files and CPU runtime for explicit research builds.

## Build and test

Xcode invokes [build-rust-kernel.sh](../../scripts/build-rust-kernel.sh) for the selected architectures and links the static library from DerivedData. Run these commands from the repository root with Rust 1.88+ and Xcode installed.

```sh
cargo test --locked --manifest-path Rust/presidio-kernel/Cargo.toml
cargo clippy --locked --manifest-path Rust/presidio-kernel/Cargo.toml --all-targets -- -D warnings
./scripts/build.sh test
```

For a universal build, install both targets with `rustup target add aarch64-apple-darwin x86_64-apple-darwin`. After the first dependency fetch, use `CARGO_NET_OFFLINE=true` for offline builds.
