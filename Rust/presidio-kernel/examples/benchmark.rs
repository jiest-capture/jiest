//! Text benchmark transport. Only emit labels and Unicode scalar offsets.
use presidio_kernel::{AnalyzeRequest, AnalyzerEngine};
use std::io::{self, BufRead, Write};
use std::path::Path;

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    let engine = AnalyzerEngine::new();
    let mask = match args.as_slice() {
        [] => 0,
        [dir, runtime, worker] => {
            engine.configure_hanlp(Path::new(dir), Path::new(runtime));
            engine.set_hanlp_worker(Path::new(worker));
            if !engine.preload_hanlp() || engine.hanlp_pid() <= 0 {
                return Err("could not load HanLP in the worker".into());
            }
            7
        }
        _ => return Err("expected [model_dir runtime_path worker_path]".into()),
    };
    let worker_pid = engine.hanlp_pid();
    let mut out = io::BufWriter::new(io::stdout().lock());
    for line in io::stdin().lock().lines() {
        let text = serde_json::from_str::<String>(&line?)?;
        let mut request = AnalyzeRequest::new(text);
        request.chinese_ai_mask = mask;
        let hits = engine.analyze(&request)?;
        if engine.hanlp_loaded() != (mask != 0) || engine.hanlp_pid() != worker_pid {
            return Err("unexpected model state, refusing to score a fallback run".into());
        }
        let spans: Vec<_> = hits
            .into_iter()
            .map(|hit| (hit.entity_type, hit.start, hit.end))
            .collect();
        serde_json::to_writer(&mut out, &spans)?;
        writeln!(out)?;
    }
    out.flush()?;
    Ok(())
}
