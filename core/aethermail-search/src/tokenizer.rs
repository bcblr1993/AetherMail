use std::sync::{Arc, OnceLock};

use jieba_rs::{Jieba, TokenizeMode};
use tantivy::tokenizer::{Token, TokenStream, Tokenizer};

static SHARED_JIEBA: OnceLock<Arc<Jieba>> = OnceLock::new();

fn shared_jieba() -> Arc<Jieba> {
    Arc::clone(SHARED_JIEBA.get_or_init(|| Arc::new(Jieba::new())))
}

/// Bilingual CN/EN tokenizer backed by `jieba-rs` with exact UTF-8 byte offsets.
#[derive(Clone)]
pub struct JiebaTokenizer {
    jieba: Arc<Jieba>,
}

impl Default for JiebaTokenizer {
    fn default() -> Self {
        Self::new()
    }
}

impl JiebaTokenizer {
    pub fn new() -> Self {
        Self {
            jieba: shared_jieba(),
        }
    }

    /// Tokenizes `text` into lowercased index terms (used consistently at index and query time).
    pub fn tokenize_terms(&self, text: &str) -> Vec<String> {
        self.jieba
            .tokenize(text, TokenizeMode::Default, true)
            .into_iter()
            .filter(|t| is_indexable_token(t.word))
            .map(|t| t.word.to_lowercase())
            .collect()
    }
}

fn is_indexable_token(word: &str) -> bool {
    !word.trim().is_empty() && word.chars().any(|c| c.is_alphanumeric())
}

pub struct JiebaTokenStream {
    tokens: Vec<Token>,
    index: usize,
}

impl TokenStream for JiebaTokenStream {
    fn advance(&mut self) -> bool {
        if self.index < self.tokens.len() {
            self.index += 1;
            true
        } else {
            false
        }
    }

    fn token(&self) -> &Token {
        &self.tokens[self.index - 1]
    }

    fn token_mut(&mut self) -> &mut Token {
        &mut self.tokens[self.index - 1]
    }
}

impl Tokenizer for JiebaTokenizer {
    type TokenStream<'a> = JiebaTokenStream;

    fn token_stream<'a>(&'a mut self, text: &'a str) -> Self::TokenStream<'a> {
        let char_offsets: Vec<usize> = text.char_indices().map(|(b, _)| b).collect();
        let raw_tokens = self.jieba.tokenize(text, TokenizeMode::Default, true);
        let mut tokens = Vec::with_capacity(raw_tokens.len());
        let mut pos = 0usize;

        for tok in raw_tokens {
            if !is_indexable_token(tok.word) {
                continue;
            }
            let byte_from = char_offsets.get(tok.start).copied().unwrap_or(text.len());
            let byte_to = char_offsets.get(tok.end).copied().unwrap_or(text.len());
            if byte_from >= byte_to || byte_to > text.len() {
                continue;
            }
            let lowered = tok.word.to_lowercase();
            tokens.push(Token {
                offset_from: byte_from,
                offset_to: byte_to,
                position: pos,
                text: lowered.clone(),
                position_length: 1,
            });
            // Expand dotted hostnames/domains (e.g. `message.cmbchina.com` -> `cmbchina.com`,
            // `message`, `cmbchina`, `com`) at the same token position so `from:cmbchina.com`
            // matches subdomains without breaking PhraseQuery positions.
            if lowered.contains('.') && lowered.bytes().any(|b| b.is_ascii_alphabetic()) {
                let mut part_start = 0usize;
                for (dot_idx, ch) in lowered.char_indices() {
                    if ch == '.' {
                        if dot_idx > part_start {
                            let part = &lowered[part_start..dot_idx];
                            if is_indexable_token(part) {
                                tokens.push(Token {
                                    offset_from: byte_from + part_start,
                                    offset_to: byte_from + dot_idx,
                                    position: pos,
                                    text: part.to_string(),
                                    position_length: 1,
                                });
                            }
                        }
                        let suffix = &lowered[dot_idx + 1..];
                        if suffix.contains('.') && is_indexable_token(suffix) {
                            tokens.push(Token {
                                offset_from: byte_from + dot_idx + 1,
                                offset_to: byte_to,
                                position: pos,
                                text: suffix.to_string(),
                                position_length: 1,
                            });
                        }
                        part_start = dot_idx + 1;
                    }
                }
                if part_start < lowered.len() {
                    let tail = &lowered[part_start..];
                    if is_indexable_token(tail) {
                        tokens.push(Token {
                            offset_from: byte_from + part_start,
                            offset_to: byte_to,
                            position: pos,
                            text: tail.to_string(),
                            position_length: 1,
                        });
                    }
                }
            }
            pos += 1;
        }

        JiebaTokenStream { tokens, index: 0 }
    }
}
