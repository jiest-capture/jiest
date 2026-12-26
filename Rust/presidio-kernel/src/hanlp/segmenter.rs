use jieba_rs::Jieba;
use regex::Regex;

// Index the original dictionary by byte range, keeping a single releasable copy.
#[derive(Copy, Clone)]
struct Entry {
    start: u32,
    len: u16,
    frequency: u32,
}

impl Entry {
    fn term(self, data: &str) -> &str {
        let start = self.start as usize;
        &data[start..start + self.len as usize]
    }
}

pub(super) struct Segmenter {
    data: String,
    entries: Vec<Entry>,
    log_total: f64,
    hmm: Jieba,
    blocks: Regex,
}

impl Segmenter {
    pub fn new(data: String) -> Result<Self, String> {
        let mut total = 0u64;
        let mut entries = Vec::with_capacity(data.lines().count());
        for line in data.lines() {
            let mut fields = line.split_ascii_whitespace();
            let term = fields.next().ok_or("invalid dictionary")?;
            let frequency = fields
                .next()
                .and_then(|s| s.parse::<u32>().ok())
                .ok_or("invalid frequency")?;
            total += frequency as u64;
            let offset = term.as_ptr() as usize - data.as_ptr() as usize;
            entries.push(Entry {
                start: u32::try_from(offset).map_err(|_| "oversize dictionary")?,
                len: u16::try_from(term.len()).map_err(|_| "oversize term")?,
                frequency,
            });
        }
        if total == 0 {
            return Err("empty dictionary".into());
        }
        entries.sort_unstable_by(|a, b| a.term(&data).cmp(b.term(&data)));
        Ok(Self {
            data,
            entries,
            log_total: (total as f64).ln(),
            hmm: Jieba::empty(),
            blocks: Regex::new(r"[一-鿕a-zA-Z0-9+#&._%\-]+|\r\n|(?s:.)").unwrap(),
        })
    }

    pub fn cut<'a>(&self, text: &'a str) -> Vec<&'a str> {
        let mut out = Vec::new();
        for block in self.blocks.find_iter(text) {
            let part = block.as_str();
            if part.chars().count() == 1 || part == "\r\n" {
                out.push(part);
                continue;
            }
            let chars = part
                .char_indices()
                .map(|(i, _)| i)
                .chain([part.len()])
                .collect::<Vec<_>>();
            let n = chars.len() - 1;
            let mut route = vec![(0., 0); n + 1];
            // Jieba's maximum log-probability route, preferring longer words on ties.
            for i in (0..n).rev() {
                let mut candidates = &self.entries[..];
                let mut best = (f64::NEG_INFINITY, i + 1);
                for j in i + 1..=n {
                    let w = &part[chars[i]..chars[j]];
                    let pos = candidates.partition_point(|e| e.term(&self.data) < w);
                    candidates = &candidates[pos..];
                    let Some(first) = candidates.first() else {
                        break;
                    };
                    let term = first.term(&self.data);
                    if !term.starts_with(w) {
                        break;
                    }
                    if term == w {
                        let score = (first.frequency as f64).ln() - self.log_total + route[j].0;
                        if score >= best.0 {
                            best = (score, j);
                        }
                    }
                }
                if !best.0.is_finite() {
                    best.0 = route[i + 1].0 - self.log_total;
                }
                route[i] = best;
            }
            let mut i = 0;
            while i < n {
                let mut j = route[i].1;
                if j == i + 1 {
                    while j < n && route[j].1 == j + 1 {
                        j += 1;
                    }
                    let piece = &part[chars[i]..chars[j]];
                    if j == i + 1 {
                        out.push(piece);
                    } else if self
                        .entries
                        .binary_search_by(|entry| entry.term(&self.data).cmp(piece))
                        .is_ok()
                    {
                        out.extend((i..j).map(|k| &part[chars[k]..chars[k + 1]]));
                    } else {
                        // Only unresolved runs of singletons need Jieba's HMM.
                        out.extend(self.hmm.cut(piece, true).into_iter().map(|t| t.word));
                    }
                } else {
                    out.push(&part[chars[i]..chars[j]]);
                }
                i = j;
            }
        }
        out
    }
}
