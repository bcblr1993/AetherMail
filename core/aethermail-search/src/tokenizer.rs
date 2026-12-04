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
        let raw_tokens = self.jieba.tokenize(text, TokenizeMode::Default, true);
        let mut tokens = Vec::with_capacity(raw_tokens.len());
        let mut pos = 0usize;

        for tok in raw_tokens {
            if !is_indexable_token(tok.word) {
                continue;
            }
            // jieba-rs returns char indices (`start`/`end` in Unicode scalar offsets) or byte offsets?
            // Let's compute exact UTF-8 byte offsets safely!
            let byte_from = char_idx_to_byte_idx(text, tok.start);
            let byte_to = char_idx_to_byte_idx(text, tok.end);
            if byte_from >= byte_to || byte_to > text.len() {
                continue;
            }
            tokens.push(Token {
                offset_from: byte_from,
                offset_to: byte_to,
                position: pos,
                text: tok.word.to_lowercase(),
                position_length: 1,
            });
            pos += 1;
        }

        JiebaTokenStream { tokens, index: 0 }
    }
}

fn char_idx_to_byte_idx(text: &str, char_idx: usize) -> usize {
    if char_idx == 0 {
        return 0;
    }
    text.char_indices()
        .nth(char_idx)
        .map(|(byte_idx, _)| byte_idx)
        .unwrap_or(text.len())
}
