#ifndef PRESIDIO_KERNEL_H
#define PRESIDIO_KERNEL_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/**
 * Opaque, thread-safe handle to a Rust `AnalyzerEngine` instance.
 *
 * JSON functions return NULL on an internal failure. Input pointers
 * remain owned by the caller and are not retained after a call.
 * A single handle may be shared concurrently across threads for all `const`
 * operations (`presidio_analyze_json`, `presidio_analyze_ocr_lines_json`,
 * `presidio_anonymize_json`, `presidio_supported_entities_json`).
 */
typedef struct PresidioEngineHandle PresidioEngineHandle;

/**
 * Allocates and initializes a new `PresidioEngineHandle`.
 *
 * Returns `NULL` if initialization fails.
 * Ownership: caller must release the returned handle with `presidio_engine_free`.
 */
PresidioEngineHandle *presidio_engine_new(void);

/**
 * Frees a `PresidioEngineHandle` previously returned by `presidio_engine_new`.
 *
 * Passing `NULL` is a safe no-op. Must not be called concurrently with any
 * other call using the same `handle`.
 */
void presidio_engine_free(PresidioEngineHandle *handle);

/** Emit [start,end) byte ranges into the original UTF-8 buffer synchronously.
 * No model, engine handle, retained pointers, or NUL terminator required. */
void presidio_detailed_address_ranges(const uint8_t *text, size_t length,
                                      void *context,
                                      void (*emit)(void *, size_t start, size_t end));

/** Configure absolute offline asset paths without loading the model.
 * AnalyzeRequest.chinese_ai_mask defaults to zero. Bits 1, 2 and 4 enable
 * CN_PERSON, CN_ORGANIZATION and CN_ADDRESS, subject to the entities filter.
 * Releasing the model invalidates pending inference and keeps the paths. */
void presidio_configure_hanlp(const PresidioEngineHandle *handle, const char *model_dir, const char *runtime_path);
void presidio_set_hanlp_worker(const PresidioEngineHandle *handle, const char *worker_path);
int presidio_hanlp_pid(const PresidioEngineHandle *handle);
void presidio_release_hanlp(const PresidioEngineHandle *handle);
int presidio_hanlp_loaded(const PresidioEngineHandle *handle);
/** Explicit load for benchmarks only. Returns 1 on success, 0 on failure. */
int presidio_preload_hanlp(const PresidioEngineHandle *handle);

/**
 * Analyzes text described by a JSON-encoded `AnalyzeRequest`.
 *
 * Returns a heap-allocated, null-terminated UTF-8 JSON string:
 *   - Success: `{"ok":true,"results":[...]}`
 *   - Error:   `{"ok":false,"error":"..."}`
 *
 * Ownership: caller must free the returned string with `presidio_free_string`.
 */
char *presidio_analyze_json(const PresidioEngineHandle *handle,
                            const char *request_json);

/**
 * Returns OCR offsets and geometry without including the recognized text.
 * Analyzes OCR lines described by a JSON-encoded `OcrAnalyzeFfiRequest`:
 *   `{"lines":[...],"request":{...}}`
 *
 * Returns a heap-allocated, null-terminated UTF-8 JSON string:
 *   - Success: `{"ok":true,"results":[...]}`
 *   - Error:   `{"ok":false,"error":"..."}`
 *
 * Ownership: caller must free the returned string with `presidio_free_string`.
 */
char *presidio_analyze_ocr_lines_json(const PresidioEngineHandle *handle,
                                      const char *request_json);

/**
 * Runs analysis and anonymization for a JSON-encoded `AnonymizeFfiRequest`:
 *   `{"request":{...},"default_operator":...,"per_entity_operators":{...}}`
 *
 * Returns a heap-allocated, null-terminated UTF-8 JSON string:
 *   - Success: `{"ok":true,"result":{...}}`
 *   - Error:   `{"ok":false,"error":"..."}`
 *
 * Ownership: caller must free the returned string with `presidio_free_string`.
 */
char *presidio_anonymize_json(const PresidioEngineHandle *handle,
                              const char *request_json);

/**
 * Returns all entity types supported by the engine as JSON:
 *   - Success: `{"ok":true,"entities":[...]}`
 *   - Error:   `{"ok":false,"error":"..."}`
 *
 * Ownership: caller must free the returned string with `presidio_free_string`.
 */
char *presidio_supported_entities_json(const PresidioEngineHandle *handle);

/**
 * Frees a null-terminated string returned by any `presidio_*_json` function.
 *
 * Passing `NULL` is a safe no-op.
 */
void presidio_free_string(char *ptr);

/**
 * Returns a static, null-terminated UTF-8 version string
 * (`"0.1.0-presidio-2.2.366"`).
 *
 * Ownership: statically allocated; MUST NOT be passed to `presidio_free_string`.
 */
const char *presidio_version(void);

#ifdef __cplusplus
}
#endif

#endif /* PRESIDIO_KERNEL_H */
