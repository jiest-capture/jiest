use crate::chinese::detailed_addresses;
use crate::engine::AnalyzerEngine;
use crate::types::{AnalyzeRequest, ImageRecognizerResult, OcrLineInput, RecognizerResult};
use std::ops::Range;

// Vision can split a label and its value into two nearby observations.
// A space has the same offset cost as the newline used for unrelated rows.
fn follows_label(label: &OcrLineInput, value: &OcrLineInput) -> bool {
    if !label.text.trim_end().ends_with([':', '：', '=', '＝']) {
        return false;
    }
    let height = label.height.min(value.height);
    let gap = value.left - (label.left + label.width);
    let vertical_overlap =
        (label.top + label.height).min(value.top + value.height) - label.top.max(value.top);
    height > 0.0
        && label.width > 0.0
        && value.width > 0.0
        && vertical_overlap >= 0.7 * height
        && (-0.1 * height..=1.5 * height).contains(&gap)
}

fn center(line: &OcrLineInput) -> f64 {
    line.top + 0.5 * line.height
}

fn address_component(text: &str) -> bool {
    text.contains(|c| {
        "省市区區县縣镇鎮乡鄉村屯里路街巷号號弄道园園苑栋棟幢座楼樓院厦廈室铺层層梯房门".contains(c)
    }) || ["单元", "單元", "基地", "厂区", "车间", "仓库"]
        .iter()
        .any(|word| text.contains(word))
}

fn continuation(line: &OcrLineInput) -> bool {
    let text = line.text.trim();
    // A room number and the next field can share one OCR observation.
    let prefix = text
        .split([':', '：', '=', '＝'])
        .next()
        .unwrap_or_default();
    prefix.contains(|c: char| c.is_numeric())
        || (prefix.len() == text.len() && address_component(prefix))
}

fn aligned_below(line: &OcrLineInput, next: &OcrLineInput) -> bool {
    let h = line.height;
    if !(0.55..=1.7).contains(&(next.height / h))
        || !(0.6..=2.6).contains(&((center(next) - center(line)) / h))
        || line.width <= 0.
        || next.width <= 0.
    {
        return false;
    }
    let dx = next.left - line.left;
    if dx.abs() <= 1.3 * h {
        return true;
    }
    // A wrapped value may be indented to the right of a field label.
    line.text
        .split_once(['：', ':', '=', '＝'])
        .is_some_and(|(label, value)| {
            if !label.contains(['址', '地']) || value.trim().is_empty() {
                return false;
            }
            let inset =
                line.width * (label.chars().count() + 1) as f64 / line.text.chars().count() as f64;
            (dx - inset).abs() <= 1.3 * h
        })
}

fn right_fragment(line: &OcrLineInput, next: &OcrLineInput) -> bool {
    let h = line.height.min(next.height);
    line.width > 0.
        && next.width > 0.
        && next.left > line.left
        && (0.55..=1.7).contains(&(next.height / line.height))
        && (center(line) - center(next)).abs() <= 0.35 * h
        && (-0.1..=1.0).contains(&((next.left - line.left - line.width) / h))
}

fn adjacent(line: &OcrLineInput, next: &OcrLineInput) -> bool {
    // Identical placeholders carry no usable layout information.
    (line.left == next.left && line.top == next.top)
        || (aligned_below(line, next) && continuation(next))
        || right_fragment(line, next)
}

struct Projection<'a> {
    kind: &'a str,
    start: usize,
    end: usize,
    score: f64,
}

fn address_kind(kind: &str) -> bool {
    matches!(kind, "LOCATION_ADDRESS" | "CN_ADDRESS")
}

fn projections<'a>(
    engine: &AnalyzerEngine,
    request: &AnalyzeRequest,
    lines: &[OcrLineInput],
    spans: &[Range<usize>],
    matches: &'a [RecognizerResult],
) -> Vec<Projection<'a>> {
    let mut projected = Vec::with_capacity(matches.len());
    let mut interrupted = vec![false; lines.len()];
    let allow_repair = lines.len() > 1 && request.allow_list.is_empty();
    for m in matches {
        if allow_repair
            && address_kind(&m.entity_type)
            && !m
                .recognition_metadata
                .recognizer_name
                .starts_with("CustomPattern_")
        {
            let start = spans.partition_point(|r| r.end <= m.start);
            let end = spans.partition_point(|r| r.start < m.end);
            if end > start + 1
                && lines[start..end]
                    .windows(2)
                    .any(|pair| !adjacent(&pair[0], &pair[1]))
            {
                interrupted[start..end].fill(true);
                continue;
            }
        }
        projected.push(Projection {
            kind: &m.entity_type,
            start: m.start,
            end: m.end,
            score: m.score,
        });
    }

    // A geometry repair must never reintroduce a suppressed entity.
    if !allow_repair {
        return projected;
    }
    let entities = request.entities.as_deref().unwrap_or_default();
    let enabled = |name: &str| entities.is_empty() || entities.iter().any(|e| e == name);
    // Another concurrent request can already be using the cached worker.
    let kind = if request.chinese_ai_mask & 4 != 0
        && enabled("CN_ADDRESS")
        && (engine.hanlp_loaded()
            || matches
                .iter()
                .any(|m| m.recognition_metadata.recognizer_name == "HanLPChineseRecognizer"))
    {
        "CN_ADDRESS"
    } else if enabled("LOCATION_ADDRESS") && engine.has_address_rules() {
        "LOCATION_ADDRESS"
    } else {
        return projected;
    };

    // Vision can interleave columns. Re-scan at most five nearby rows with
    // the detailed-address parser, leaving all other document offsets intact.
    let mut order = None;
    for (first, head) in lines.iter().enumerate() {
        if !interrupted[first] && !head.text.contains('址') && !address_component(&head.text) {
            continue;
        }
        let order = order.get_or_insert_with(|| {
            let mut indices: Vec<_> = (0..lines.len()).collect();
            indices.sort_unstable_by(|&i, &j| center(&lines[i]).total_cmp(&center(&lines[j])));
            indices
        });
        let mut window = Vec::new();
        let mut last = first;
        let mut split_row = false;
        for _ in 0..5 {
            let prev = &lines[last];
            window.push(last);
            // Complete a split row from left to right. The next row still
            // aligns with its first block, not the end of the previous value.
            let mut block = prev;
            for _ in 0..3 {
                let y = center(block);
                let dy = 0.35 * block.height;
                let begin = order.partition_point(|&i| center(&lines[i]) < y - dy);
                let Some(&right) = order[begin..]
                    .iter()
                    .take_while(|&&i| center(&lines[i]) <= y + dy)
                    .filter(|&&i| right_fragment(block, &lines[i]))
                    .min_by(|&&a, &&b| lines[a].left.total_cmp(&lines[b].left))
                else {
                    break;
                };
                if !continuation(&lines[right]) || window.contains(&right) {
                    break;
                }
                block = &lines[right];
                window.push(right);
                split_row = true;
            }
            let after = order.partition_point(|&i| center(&lines[i]) <= center(prev));
            let Some(&next) = order[after..]
                .iter()
                .take_while(|&&i| center(&lines[i]) <= center(prev) + 2.6 * prev.height)
                .find(|&&i| aligned_below(prev, &lines[i]))
            else {
                break;
            };
            if !continuation(&lines[next]) || window.contains(&next) {
                break;
            }
            last = next;
        }
        if !interrupted[first]
            && !split_row
            && window.iter().copied().eq(first..first + window.len())
        {
            continue;
        }
        let mut text = String::new();
        let mut offsets = Vec::new();
        for (pos, &index) in window.iter().enumerate() {
            if pos > 0 {
                text.push(if right_fragment(&lines[window[pos - 1]], &lines[index]) {
                    ' '
                } else {
                    '\n'
                });
            }
            offsets.push(text.len());
            text.push_str(&lines[index].text);
        }
        for hit in detailed_addresses(&text) {
            let score = f64::from(hit.score);
            if hit.start >= head.text.len()
                || (!interrupted[first] && hit.end <= head.text.len())
                || score < request.score_threshold.unwrap_or(0.75)
            {
                continue;
            }
            for (&index, offset) in window.iter().zip(&offsets) {
                let value = &lines[index].text;
                let from = hit.start.saturating_sub(*offset);
                let to = hit.end.saturating_sub(*offset).min(value.len());
                if from >= to {
                    continue;
                }
                let start = spans[index].start + value[..from].chars().count();
                let end = start + value[from..to].chars().count();
                if let Some(old) = projected
                    .iter_mut()
                    .find(|p| address_kind(p.kind) && p.start < end && p.end > start)
                {
                    old.start = old.start.min(start);
                    old.end = old.end.max(end);
                    old.score = old.score.max(score);
                } else {
                    projected.push(Projection {
                        kind,
                        start,
                        end,
                        score,
                    });
                }
            }
        }
    }
    projected
}

/// Analyze the document once, then project scalar offsets to Vision's UTF-16
/// ranges. No recognized text is copied back across the image-analysis ABI.
pub fn analyze_ocr_lines_with_engine(
    engine: &AnalyzerEngine,
    lines: &[OcrLineInput],
    base_request: &AnalyzeRequest,
) -> Result<Vec<ImageRecognizerResult>, String> {
    if lines.is_empty() {
        return Ok(Vec::new());
    }

    let mut req = base_request.clone();
    req.text.clear();
    let mut spans = Vec::with_capacity(lines.len());
    let mut utf16 = vec![0usize];
    let mut units = 0;
    for (index, line) in lines.iter().enumerate() {
        if index > 0 {
            let separator = if follows_label(&lines[index - 1], line) {
                ' '
            } else {
                '\n'
            };
            req.text.push(separator);
            units += 1;
            utf16.push(units);
        }
        let start = utf16.len() - 1;
        req.text.push_str(&line.text);
        for ch in line.text.chars() {
            units += ch.len_utf16();
            utf16.push(units);
        }
        spans.push(start..utf16.len() - 1);
    }

    let matches = engine.analyze(&req)?;
    let mut out = Vec::with_capacity(matches.len());
    if matches
        .iter()
        .any(|m| m.start >= m.end || m.end >= utf16.len())
    {
        return Err("invalid OCR match range".to_owned());
    }
    for m in projections(engine, &req, lines, &spans, &matches) {
        let first = spans.partition_point(|line| line.end <= m.start);
        for (index, span) in spans.iter().enumerate().skip(first) {
            if span.start >= m.end {
                break;
            }
            let start = m.start.max(span.start);
            let end = m.end.min(span.end);
            if start >= end {
                continue;
            }
            let line = &lines[index];
            let char_width = line.width / span.len() as f64;
            out.push(ImageRecognizerResult {
                entity_type: m.kind.to_owned(),
                start: m.start,
                end: m.end,
                utf16_start: utf16[m.start],
                utf16_end: utf16[m.end],
                line_index: index,
                line_char_start: start - span.start,
                line_char_end: end - span.start,
                line_utf16_start: utf16[start] - utf16[span.start],
                line_utf16_end: utf16[end] - utf16[span.start],
                score: m.score,
                left: line.left + char_width * (start - span.start) as f64,
                top: line.top,
                width: char_width * (end - start) as f64,
                height: line.height,
            });
        }
    }
    Ok(out)
}
