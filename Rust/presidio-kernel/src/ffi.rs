use std::collections::HashMap;
use std::ffi::c_void;
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};

use serde::{de::DeserializeOwned, Deserialize, Serialize};

use crate::anonymizer::{anonymize, AnonymizerOperator, AnonymizerResult};
use crate::engine::AnalyzerEngine;
use crate::types::{AnalyzeRequest, ImageRecognizerResult, OcrLineInput, RecognizerResult};

/// Opaque handle exposed across the C ABI.
pub struct PresidioEngineHandle {
    engine: AnalyzerEngine,
}

#[derive(Serialize)]
#[serde(untagged)]
enum Payload {
    Analysis { results: Vec<RecognizerResult> },
    Image { results: Vec<ImageRecognizerResult> },
    Anonymized { result: AnonymizerResult },
    Supported { entities: Vec<String> },
    Failure { error: String },
}

#[derive(Serialize)]
struct Envelope {
    ok: bool,
    #[serde(flatten)]
    payload: Payload,
}

#[derive(Deserialize)]
struct OcrAnalyzeFfiRequest {
    lines: Vec<OcrLineInput>,
    request: AnalyzeRequest,
}

#[derive(Deserialize)]
struct AnonymizeFfiRequest {
    request: AnalyzeRequest,
    #[serde(default)]
    default_operator: AnonymizerOperator,
    #[serde(default)]
    per_entity_operators: HashMap<String, AnonymizerOperator>,
}

unsafe fn parse<T: DeserializeOwned>(ptr: *const c_char) -> Result<T, String> {
    if ptr.is_null() {
        return Err("null input pointer".into());
    }
    // Avoid echoing request data into error strings.
    serde_json::from_slice(CStr::from_ptr(ptr).to_bytes())
        .map_err(|_| "invalid request JSON".into())
}

unsafe fn respond(
    handle: *const PresidioEngineHandle,
    run: impl FnOnce(&AnalyzerEngine) -> Result<Payload, String>,
) -> *mut c_char {
    catch_unwind(AssertUnwindSafe(|| {
        let result = match handle.as_ref() {
            Some(handle) => run(&handle.engine),
            None => Err("null engine handle".into()),
        };
        let response = Envelope {
            ok: result.is_ok(),
            payload: result.unwrap_or_else(|error| Payload::Failure { error }),
        };
        let json = serde_json::to_vec(&response).ok()?;
        Some(CString::new(json).ok()?.into_raw())
    }))
    .ok()
    .flatten()
    .unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub extern "C" fn presidio_engine_new() -> *mut PresidioEngineHandle {
    catch_unwind(|| {
        Box::into_raw(Box::new(PresidioEngineHandle {
            engine: AnalyzerEngine::new(),
        }))
    })
    .unwrap_or(std::ptr::null_mut())
}

/// # Safety
/// Pass null or a live handle returned by `presidio_engine_new`, exactly once
/// after all concurrent calls on that handle have completed.
#[no_mangle]
pub unsafe extern "C" fn presidio_engine_free(handle: *mut PresidioEngineHandle) {
    if !handle.is_null() {
        drop(Box::from_raw(handle));
    }
}

/// # Safety
/// Keep the buffer readable for `length` bytes and the callback context valid
/// until return. The callback must not mutate the input or unwind.
#[no_mangle]
pub unsafe extern "C" fn presidio_detailed_address_ranges(
    text: *const u8,
    length: usize,
    context: *mut c_void,
    emit: Option<unsafe extern "C" fn(*mut c_void, usize, usize)>,
) {
    let Some(emit) = emit else { return };
    if text.is_null() || length == 0 || length > isize::MAX as usize {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let bytes = std::slice::from_raw_parts(text, length);
        if let Ok(source) = std::str::from_utf8(bytes) {
            for span in crate::chinese::detailed_addresses(source) {
                emit(context, span.start, span.end);
            }
        }
    }));
}

/// # Safety
/// Non-null pointers must refer to a live engine and a NUL-terminated request
/// for the duration of the call. Release the result with `presidio_free_string`.
#[no_mangle]
pub unsafe extern "C" fn presidio_analyze_json(
    handle: *const PresidioEngineHandle,
    request_json: *const c_char,
) -> *mut c_char {
    respond(handle, |engine| {
        let req = parse(request_json)?;
        Ok(Payload::Analysis {
            results: engine.analyze(&req)?,
        })
    })
}

/// # Safety
/// Same pointer and ownership requirements as `presidio_analyze_json`.
#[no_mangle]
pub unsafe extern "C" fn presidio_analyze_ocr_lines_json(
    handle: *const PresidioEngineHandle,
    request_json: *const c_char,
) -> *mut c_char {
    respond(handle, |engine| {
        let req: OcrAnalyzeFfiRequest = parse(request_json)?;
        Ok(Payload::Image {
            results: engine.analyze_ocr_lines(&req.lines, &req.request)?,
        })
    })
}

/// # Safety
/// Same pointer and ownership requirements as `presidio_analyze_json`.
#[no_mangle]
pub unsafe extern "C" fn presidio_anonymize_json(
    handle: *const PresidioEngineHandle,
    request_json: *const c_char,
) -> *mut c_char {
    respond(handle, |engine| {
        let req: AnonymizeFfiRequest = parse(request_json)?;
        let hits = engine.analyze(&req.request)?;
        Ok(Payload::Anonymized {
            result: anonymize(
                &req.request.text,
                &hits,
                &req.default_operator,
                &req.per_entity_operators,
            ),
        })
    })
}

/// # Safety
/// Keep the handle alive until return. Release the result with `presidio_free_string`.
#[no_mangle]
pub unsafe extern "C" fn presidio_supported_entities_json(
    handle: *const PresidioEngineHandle,
) -> *mut c_char {
    respond(handle, |engine| {
        Ok(Payload::Supported {
            entities: engine.supported_entities(),
        })
    })
}

/// # Safety
/// Pass null or an unmodified string from a `presidio_*_json` call exactly once.
#[no_mangle]
pub unsafe extern "C" fn presidio_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(CString::from_raw(ptr));
    }
}

#[no_mangle]
pub extern "C" fn presidio_version() -> *const c_char {
    concat!(env!("CARGO_PKG_VERSION"), "-presidio-2.2.366\0")
        .as_ptr()
        .cast()
}

/// # Safety
/// Keep the handle and NUL-terminated UTF-8 path strings alive until return.
#[no_mangle]
pub unsafe extern "C" fn presidio_configure_hanlp(
    handle: *const PresidioEngineHandle,
    model_dir: *const c_char,
    runtime_path: *const c_char,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let Some(handle) = handle.as_ref() else {
            return;
        };
        if model_dir.is_null() || runtime_path.is_null() {
            return;
        }
        if let (Ok(dir), Ok(runtime)) = (
            CStr::from_ptr(model_dir).to_str(),
            CStr::from_ptr(runtime_path).to_str(),
        ) {
            handle
                .engine
                .configure_hanlp(dir.as_ref(), runtime.as_ref());
        }
    }));
}

/// # Safety
/// Keep the handle alive until return.
#[no_mangle]
pub unsafe extern "C" fn presidio_release_hanlp(handle: *const PresidioEngineHandle) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if let Some(handle) = handle.as_ref() {
            handle.engine.release_hanlp();
        }
    }));
}

/// # Safety
/// Keep the handle alive until return.
#[no_mangle]
pub unsafe extern "C" fn presidio_hanlp_loaded(handle: *const PresidioEngineHandle) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        handle.as_ref().is_some_and(|h| h.engine.hanlp_loaded()) as i32
    }))
    .unwrap_or(0)
}

/// # Safety
/// Keep the handle alive until return.
#[no_mangle]
pub unsafe extern "C" fn presidio_preload_hanlp(handle: *const PresidioEngineHandle) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        handle.as_ref().is_some_and(|h| h.engine.preload_hanlp()) as i32
    }))
    .unwrap_or(0)
}

/// # Safety
/// Keep the handle and the NUL-terminated UTF-8 path alive until return.
#[no_mangle]
pub unsafe extern "C" fn presidio_set_hanlp_worker(
    handle: *const PresidioEngineHandle,
    worker_path: *const c_char,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if let Some(handle) = handle.as_ref() {
            if !worker_path.is_null() {
                if let Ok(path) = CStr::from_ptr(worker_path).to_str() {
                    handle.engine.set_hanlp_worker(path.as_ref());
                }
            }
        }
    }));
}

/// # Safety
/// Keep the handle alive until return.
#[no_mangle]
pub unsafe extern "C" fn presidio_hanlp_pid(handle: *const PresidioEngineHandle) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        handle.as_ref().map_or(0, |h| h.engine.hanlp_pid())
    }))
    .unwrap_or(0)
}
