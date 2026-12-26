use std::cmp::Ordering;
use std::collections::BTreeMap;

use crate::types::RecognizerResult;

fn by_span(a: &RecognizerResult, b: &RecognizerResult) -> Ordering {
    a.start
        .cmp(&b.start)
        .then_with(|| b.end.cmp(&a.end))
        .then_with(|| b.score.total_cmp(&a.score))
        .then_with(|| a.entity_type.cmp(&b.entity_type))
        .then_with(|| {
            a.recognition_metadata
                .recognizer_identifier
                .cmp(&b.recognition_metadata.recognizer_identifier)
        })
}

pub(crate) fn is_valid(r: &RecognizerResult) -> bool {
    r.score.is_finite() && r.score > 0.0 && !r.is_empty()
}

fn sort_by_entity(results: &mut Vec<RecognizerResult>) {
    results.retain(is_valid);
    results.sort_by(|a, b| {
        a.entity_type
            .cmp(&b.entity_type)
            .then_with(|| by_span(a, b))
    });
}

/// Drop same-type matches fully contained in an equally or more confident match.
pub fn remove_duplicates(mut results: Vec<RecognizerResult>) -> Vec<RecognizerResult> {
    sort_by_entity(&mut results);
    let mut kept: Vec<RecognizerResult> = Vec::with_capacity(results.len());
    let mut frontier = BTreeMap::new();

    for result in results {
        if kept
            .last()
            .is_some_and(|prev| prev.entity_type != result.entity_type)
        {
            frontier.clear();
        }

        // Scores on the frontier decrease with end position, so one lookup suffices.
        if frontier
            .range(result.end..)
            .next()
            .is_some_and(|(_, score)| *score >= result.score)
        {
            continue;
        }
        while let Some((&end, &score)) = frontier.range(..result.end).next_back() {
            if score > result.score {
                break;
            }
            frontier.remove(&end);
        }
        frontier.insert(result.end, result.score);
        kept.push(result);
    }

    kept.sort_by(|a, b| b.score.total_cmp(&a.score).then_with(|| by_span(a, b)));
    kept
}

/// Merge same-type intersections, prefer containing spans, then give only the
/// overlap of two crossing spans to the stronger match. Touching spans stay separate.
pub fn resolve_cross_entity_overlaps(mut results: Vec<RecognizerResult>) -> Vec<RecognizerResult> {
    sort_by_entity(&mut results);
    let mut merged: Vec<RecognizerResult> = Vec::with_capacity(results.len());
    for result in results {
        if let Some(prev) = merged.last_mut() {
            if prev.entity_type == result.entity_type && prev.end > result.start {
                let end = prev.end.max(result.end);
                if result.score > prev.score {
                    let start = prev.start;
                    *prev = result;
                    prev.start = start;
                }
                prev.end = end;
                continue;
            }
        }
        merged.push(result);
    }

    merged.sort_by(by_span);
    let mut resolved: Vec<RecognizerResult> = Vec::with_capacity(merged.len());
    for mut candidate in merged {
        if resolved
            .last()
            .is_some_and(|prev| candidate.end <= prev.end)
        {
            continue;
        }

        while let Some(prev) = resolved.last_mut() {
            if prev.end <= candidate.start {
                break;
            }
            if prev.score >= candidate.score {
                candidate.start = prev.end;
                break;
            }
            if prev.start < candidate.start {
                prev.end = candidate.start;
                break;
            }
            // A previous trim moved this match wholly into the overlap.
            resolved.pop();
        }
        resolved.push(candidate);
    }
    resolved
}
