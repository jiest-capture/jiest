use super::segmenter::Segmenter;
use std::collections::HashMap;
use std::path::Path;

const UNK: i64 = 100;
const CLS: i64 = 101;
const SEP: i64 = 102;
const MAX_PIECES: usize = 510;
// Bound the padded [N,K,256] gather even for a long identifier surrounded by single Han characters.
const MAX_GATHER: usize = 4096;

pub(super) struct Tokenizer {
    segmenter: Segmenter,
    vocab: HashMap<String, i64>,
    normalize: HashMap<char, char>,
}

pub(super) struct Word {
    pub start: usize,
    pub end: usize,
    pieces: Vec<i64>,
}

impl Tokenizer {
    pub fn load(dir: &Path, normalize: HashMap<char, char>) -> Result<Self, String> {
        let vocab: HashMap<_, _> = std::fs::read_to_string(dir.join("vocab.txt"))
            .map_err(|_| "missing vocabulary")?
            .lines()
            .enumerate()
            .map(|(i, s)| (s.to_owned(), i as i64))
            .collect();
        for (key, id) in [("[UNK]", UNK), ("[CLS]", CLS), ("[SEP]", SEP), ("[PAD]", 0)] {
            if vocab.get(key) != Some(&id) {
                return Err("invalid ELECTRA vocabulary".into());
            }
        }

        // Keep the dictionary owned by this model. Jieba's embedded dictionary is process-global.
        let segmenter = Segmenter::new(
            std::fs::read_to_string(dir.join("jieba.txt")).map_err(|_| "missing dictionary")?,
        )?;
        Ok(Self {
            segmenter,
            vocab,
            normalize,
        })
    }

    pub fn words(&self, text: &str) -> Vec<Word> {
        let mut cursor = 0;
        self.segmenter
            .cut(text)
            .into_iter()
            .map(|t| {
                let start = cursor;
                cursor += t.len();
                Word {
                    start,
                    end: cursor,
                    pieces: self.encode(t),
                }
            })
            .collect()
    }

    fn encode(&self, word: &str) -> Vec<i64> {
        let mut ids = Vec::new();
        let mut ascii = String::new();
        for ch in word.chars() {
            let ch = self
                .normalize
                .get(&ch)
                .copied()
                .unwrap_or(ch)
                .to_ascii_lowercase();
            if ch.is_ascii_alphanumeric() {
                ascii.push(ch);
                continue;
            }
            self.wordpiece(&ascii, &mut ids);
            ascii.clear();
            if !ch.is_whitespace() && !ch.is_control() {
                ids.push(
                    *self
                        .vocab
                        .get(&*ch.encode_utf8(&mut [0; 4]))
                        .unwrap_or(&UNK),
                );
            }
        }
        self.wordpiece(&ascii, &mut ids);
        if ids.is_empty() || ids.len() > MAX_PIECES {
            return vec![UNK];
        }
        ids
    }

    fn wordpiece(&self, ascii: &str, ids: &mut Vec<i64>) {
        if ascii.len() > 100 {
            ids.push(UNK);
            return;
        }
        let prior = ids.len();
        let mut start = 0;
        while start < ascii.len() {
            let found = (start + 1..=ascii.len()).rev().find_map(|end| {
                let part = &ascii[start..end];
                let id = if start == 0 {
                    self.vocab.get(part)
                } else {
                    self.vocab.get(&format!("##{part}"))
                };
                id.map(|id| (*id, end))
            });
            let Some((id, end)) = found else {
                ids.truncate(prior);
                ids.push(UNK);
                return;
            };
            ids.push(id);
            start = end;
        }
    }
}

pub(super) struct Input {
    pub ids: Vec<i64>,
    pub spans: Vec<i64>,
    pub width: usize,
    pub count: usize,
}

impl Input {
    pub fn window(words: &[Word]) -> Self {
        let mut width = 0;
        let mut count = 0;
        let mut ids = vec![CLS];
        for word in words {
            let next_width = width.max(word.pieces.len());
            if ids.len() - 1 + word.pieces.len() > MAX_PIECES
                || next_width * (count + 1) > MAX_GATHER
            {
                break;
            }
            ids.extend_from_slice(&word.pieces);
            width = next_width;
            count += 1;
        }
        ids.push(SEP);
        let mut spans = vec![0; width * count];
        let mut position = 1;
        for (i, word) in words.iter().take(count).enumerate() {
            for j in 0..word.pieces.len() {
                spans[i * width + j] = position;
                position += 1;
            }
        }
        Self {
            ids,
            spans,
            width,
            count,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preserve_original_offsets_and_wordpiece_boundaries() {
        let segmenter = Segmenter::new("王小明 300".into()).unwrap();
        let tokenizer = Tokenizer {
            segmenter,
            vocab: HashMap::from([
                ("王".into(), 8),
                ("小".into(), 9),
                ("明".into(), 10),
                ("x".into(), 11),
                ("xy".into(), 12),
                ("##12".into(), 13),
            ]),
            normalize: HashMap::from([('Ｘ', 'x')]),
        };
        let text = "😀王小明\r\n";
        let words = tokenizer.words(text);
        assert_eq!(&text[words[1].start..words[1].end], "王小明");
        let input = Input::window(&words);
        assert_eq!(input.ids, [CLS, UNK, 8, 9, 10, UNK, SEP]);
        assert_eq!(input.spans, [1, 0, 0, 2, 3, 4, 5, 0, 0]);
        assert_eq!(tokenizer.encode("ＸY12"), [12, 13]);
        assert_eq!(tokenizer.encode("xy120"), [UNK]);
        assert_eq!(tokenizer.encode(&"x".repeat(101)), [UNK]);
    }

    #[test]
    fn long_windows_bound_tokens_and_padded_gather() {
        let mut words: Vec<_> = (0..600)
            .map(|i| Word {
                start: i,
                end: i + 1,
                pieces: vec![1],
            })
            .collect();
        let window = Input::window(&words);
        assert_eq!(window.count, 510);
        assert_eq!(window.ids.len(), 512);
        words[0].pieces = vec![1; 100];
        let window = Input::window(&words);
        assert!(window.count > 0);
        assert!(window.spans.len() <= MAX_GATHER);
    }
}
