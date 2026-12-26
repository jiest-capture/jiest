use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use crate::ner_worker::Worker;

const IDLE: Duration = Duration::from_secs(60);
const RETRY: Duration = Duration::from_secs(15);
// Limit CPU and transient memory even if several FFI clients request inference.
static INFERENCE: Mutex<()> = Mutex::new(());

#[derive(Default)]
struct State {
    paths: Option<(PathBuf, PathBuf)>,
    worker: Option<PathBuf>,
    generation: u64,
    model: Option<Worker>,
    retired: Vec<Worker>,
    deadline: Option<Instant>,
    retry: Option<Instant>,
}

#[derive(Default)]
struct Shared {
    state: Mutex<State>,
    wake: Condvar,
}

impl Shared {
    fn lock(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn reap(self: Arc<Self>, generation: u64) {
        let mut state = self.lock();
        while state.generation == generation {
            let Some(deadline) = state.deadline else {
                return;
            };
            let Some(wait) = deadline.checked_duration_since(Instant::now()) else {
                state.deadline = None;
                let expired = state.model.take();
                drop(state);
                drop(expired);
                return;
            };
            state = self
                .wake
                .wait_timeout(state, wait)
                .unwrap_or_else(|e| e.into_inner())
                .0;
        }
        let retired = std::mem::take(&mut state.retired);
        drop(state);
        drop(retired);
    }
}

/// No thread, tokenizer or ORT environment is created until an enabled request arrives.
#[derive(Default)]
pub(crate) struct ModelCache(Arc<Shared>);

impl ModelCache {
    pub fn configure(&self, dir: &Path, runtime: &Path) {
        let mut state = self.0.lock();
        if state
            .paths
            .as_ref()
            .is_some_and(|(d, r)| d == dir && r == runtime)
        {
            return;
        }
        state.paths = Some((dir.into(), runtime.into()));
        self.clear(state);
    }

    pub fn set_worker(&self, executable: &Path) {
        let mut state = self.0.lock();
        if state.worker.as_deref() != Some(executable) {
            state.worker = Some(executable.to_owned());
            self.clear(state);
        }
    }

    pub fn pid(&self) -> i32 {
        self.0.lock().model.as_ref().map_or(0, Worker::pid)
    }

    pub fn release(&self) {
        self.clear(self.0.lock());
    }

    fn clear(&self, mut state: std::sync::MutexGuard<'_, State>) {
        state.generation = state.generation.wrapping_add(1);
        state.deadline = None;
        state.retry = None;
        // Session and dictionary destruction run on the existing idle thread.
        if let Some(model) = state.model.take() {
            state.retired.push(model);
        }
        self.0.wake.notify_all();
    }

    pub fn loaded(&self) -> bool {
        self.0.lock().model.is_some()
    }

    pub fn run<T>(&self, f: impl FnOnce(&mut Worker) -> std::io::Result<T>) -> Option<T> {
        let generation = self.0.lock().generation;
        let _permit = INFERENCE.lock().unwrap_or_else(|e| e.into_inner());
        let (model, paths, worker) = {
            let mut state = self.0.lock();
            if generation != state.generation || state.retry.is_some_and(|t| t > Instant::now()) {
                return None;
            }
            (
                state.model.take(),
                state.paths.clone()?,
                state.worker.clone()?,
            )
        };
        // Allow release to invalidate both queued and in-flight calls without
        // waiting on the runtime. Never return errors that may contain OCR text.
        let outcome = catch_unwind(AssertUnwindSafe(|| {
            let mut model = match model {
                Some(model) => model,
                None => Worker::load(&worker, &paths.0, &paths.1).ok()?,
            };
            let result = f(&mut model).ok()?;
            Some((model, result))
        }))
        .ok()
        .flatten();

        let mut state = self.0.lock();
        if generation != state.generation {
            return None;
        }
        let Some((model, result)) = outcome else {
            state.retry = Some(Instant::now() + RETRY);
            return None;
        };
        if state.deadline.is_none() {
            let shared = self.0.clone();
            if std::thread::Builder::new()
                .name("jiest-ner-idle".into())
                .spawn(move || shared.reap(generation))
                .is_err()
            {
                return Some(result);
            }
        }
        state.deadline = Some(Instant::now() + IDLE);
        state.model = Some(model);
        state.retry = None;
        Some(result)
    }
}

impl Drop for ModelCache {
    fn drop(&mut self) {
        self.release();
    }
}
