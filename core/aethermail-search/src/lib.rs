mod query_parser;
mod tokenizer;

use std::collections::BTreeSet;
use std::fs;
use std::ops::Bound;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Instant;

use aethermail_types::{
    CoreError, CoreResult, ExtractionData, MessageCategory, MessageDetail, MessageSummary,
    ParsedSearchQuery, QueryNode, SearchEngine, SearchFilter, SearchHit, SearchRequest,
    SearchResponse,
};
use tantivy::collector::{Count, TopDocs};
use tantivy::directory::MmapDirectory;
use tantivy::query::{
    AllQuery, BooleanQuery, BoostQuery, DisjunctionMaxQuery, EmptyQuery, Occur, PhraseQuery,
    Query, RangeQuery, TermQuery,
};
use tantivy::schema::{
    FAST, Field, INDEXED, IndexRecordOption, STORED, STRING, Schema, TextFieldIndexing,
    TextOptions, Value,
};
use tantivy::snippet::SnippetGenerator;
use tantivy::{Index, IndexReader, IndexWriter, ReloadPolicy, TantivyDocument, Term};

use crate::tokenizer::JiebaTokenizer;

const JIEBA_TOKENIZER_NAME: &str = "jieba";
const WRITER_HEAP_BYTES: usize = 20_000_000;

#[derive(Debug, Clone, Copy)]
struct SchemaFields {
    message_id: Field,
    account_id: Field,
    folder_id: Field,
    folder_text: Field,
    category: Field,
    is_read: Field,
    has_attachments: Field,
    received_at_ms: Field,
    subject: Field,
    from_text: Field,
    to_text: Field,
    body_text: Field,
    summary_json: Field,
}

struct SearchInner {
    index_dir: PathBuf,
    reader: IndexReader,
    writer: Mutex<IndexWriter>,
    fields: SchemaFields,
    tokenizer: JiebaTokenizer,
}

impl std::fmt::Debug for SearchInner {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SearchInner")
            .field("index_dir", &self.index_dir)
            .finish()
    }
}

/// Tantivy + jieba-rs bilingual full-text search index.
#[derive(Debug, Clone)]
pub struct MailSearchIndex {
    inner: Arc<SearchInner>,
}

impl MailSearchIndex {
    /// Opens (or initializes) a persistent Tantivy search index with jieba CN/EN tokenization.
    pub fn open(index_dir: impl Into<PathBuf>) -> CoreResult<Self> {
        let index_dir = index_dir.into();
        fs::create_dir_all(&index_dir).map_err(map_io_err)?;

        let (schema, fields) = build_schema();
        let dir = MmapDirectory::open(&index_dir).map_err(|e| CoreError::Search(e.to_string()))?;
        let index = match Index::open_or_create(dir, schema.clone()) {
            Ok(idx) => idx,
            Err(tantivy::TantivyError::SchemaError(_)) => {
                // Schema evolved (e.g., folder_text added): recreate directory cleanly.
                let _ = fs::remove_dir_all(&index_dir);
                fs::create_dir_all(&index_dir).map_err(map_io_err)?;
                let fresh_dir =
                    MmapDirectory::open(&index_dir).map_err(|e| CoreError::Search(e.to_string()))?;
                Index::open_or_create(fresh_dir, schema).map_err(map_tantivy_err)?
            }
            Err(e) => return Err(map_tantivy_err(e)),
        };

        let tokenizer = JiebaTokenizer::new();
        index
            .tokenizers()
            .register(JIEBA_TOKENIZER_NAME, tokenizer.clone());

        let reader = index
            .reader_builder()
            .reload_policy(ReloadPolicy::Manual)
            .try_into()
            .map_err(map_tantivy_err)?;

        let writer = index
            .writer_with_num_threads(1, WRITER_HEAP_BYTES)
            .map_err(map_tantivy_err)?;

        Ok(Self {
            inner: Arc::new(SearchInner {
                index_dir,
                reader,
                writer: Mutex::new(writer),
                fields,
                tokenizer,
            }),
        })
    }

    pub fn index_dir(&self) -> &PathBuf {
        &self.inner.index_dir
    }

    /// Indexes a batch of messages (replacing any existing docs with matching message IDs).
    pub fn index_batch(&self, messages: &[MessageDetail]) -> CoreResult<u64> {
        if messages.is_empty() {
            return Ok(0);
        }
        let mut seen = std::collections::HashSet::with_capacity(messages.len());
        let mut deduped: Vec<&MessageDetail> = Vec::with_capacity(messages.len());
        for msg in messages.iter().rev() {
            if seen.insert(msg.summary.id.as_str()) {
                deduped.push(msg);
            }
        }
        deduped.reverse();

        let writer = self
            .inner
            .writer
            .lock()
            .map_err(|_| CoreError::Search("index writer mutex poisoned".into()))?;
        for msg in &deduped {
            add_or_replace_doc(&writer, self.inner.fields, msg)?;
        }
        Ok(deduped.len() as u64)
    }

    /// Deletes all documents from the index and commits immediately.
    pub fn clear(&self) -> CoreResult<()> {
        {
            let mut writer = self
                .inner
                .writer
                .lock()
                .map_err(|_| CoreError::Search("index writer mutex poisoned".into()))?;
            writer.delete_all_documents().map_err(map_tantivy_err)?;
            writer.commit().map_err(map_tantivy_err)?;
        }
        self.inner.reader.reload().map_err(map_tantivy_err)?;
        Ok(())
    }

    /// Rebuilds the index cleanly from the supplied messages and commits.
    pub fn rebuild_from_messages(&self, messages: &[MessageDetail]) -> CoreResult<u64> {
        {
            let mut writer = self
                .inner
                .writer
                .lock()
                .map_err(|_| CoreError::Search("index writer mutex poisoned".into()))?;
            writer.delete_all_documents().map_err(map_tantivy_err)?;
            for msg in messages {
                let doc = build_document(self.inner.fields, msg)?;
                writer.add_document(doc).map_err(map_tantivy_err)?;
            }
            writer.commit().map_err(map_tantivy_err)?;
        }
        self.inner.reader.reload().map_err(map_tantivy_err)?;
        Ok(messages.len() as u64)
    }

    /// Returns the total number of committed searchable documents in the index.
    pub fn doc_count(&self) -> CoreResult<u64> {
        let searcher = self.inner.reader.searcher();
        Ok(searcher.num_docs())
    }

    fn compile_node(&self, node: &QueryNode) -> CoreResult<Box<dyn Query>> {
        let f = self.inner.fields;
        match node {
            QueryNode::Term(term_text) => {
                let tokens = self.inner.tokenizer.tokenize_terms(term_text);
                if tokens.is_empty() {
                    return Ok(Box::new(EmptyQuery));
                }
                if tokens.len() == 1 {
                    return Ok(weighted_multi_field_term_query(f, &tokens[0]));
                }
                let subqueries: Vec<(Occur, Box<dyn Query>)> = tokens
                    .into_iter()
                    .map(|tok| (Occur::Must, weighted_multi_field_term_query(f, &tok)))
                    .collect();
                Ok(Box::new(BooleanQuery::new(subqueries)))
            }
            QueryNode::Phrase(phrase_text) => {
                let tokens = self.inner.tokenizer.tokenize_terms(phrase_text);
                if tokens.is_empty() {
                    return Ok(Box::new(EmptyQuery));
                }
                if tokens.len() == 1 {
                    return Ok(weighted_multi_field_term_query(f, &tokens[0]));
                }
                Ok(weighted_multi_field_phrase_query(f, &tokens))
            }
            QueryNode::Filter(filter) => self.compile_filter(filter),
            QueryNode::Not(inner) => {
                let compiled_inner = self.compile_node(inner)?;
                Ok(Box::new(BooleanQuery::new(vec![
                    (Occur::Must, Box::new(AllQuery)),
                    (Occur::MustNot, compiled_inner),
                ])))
            }
            QueryNode::And(children) => {
                if children.is_empty() {
                    return Ok(Box::new(AllQuery));
                }
                let mut subqueries = Vec::with_capacity(children.len());
                let mut has_positive = false;
                for child in children {
                    if let QueryNode::Not(neg_inner) = child {
                        subqueries.push((Occur::MustNot, self.compile_node(neg_inner)?));
                    } else {
                        has_positive = true;
                        subqueries.push((Occur::Must, self.compile_node(child)?));
                    }
                }
                if !has_positive {
                    subqueries.push((Occur::Must, Box::new(AllQuery)));
                }
                Ok(Box::new(BooleanQuery::new(subqueries)))
            }
            QueryNode::Or(children) => {
                if children.is_empty() {
                    return Ok(Box::new(EmptyQuery));
                }
                let mut subqueries = Vec::with_capacity(children.len());
                for child in children {
                    subqueries.push((Occur::Should, self.compile_node(child)?));
                }
                Ok(Box::new(BooleanQuery::new(subqueries)))
            }
        }
    }

    fn compile_filter(&self, filter: &SearchFilter) -> CoreResult<Box<dyn Query>> {
        let f = self.inner.fields;
        match filter {
            SearchFilter::From(val) => Ok(tokenized_field_and_query(
                f.from_text,
                &self.inner.tokenizer,
                val,
            )),
            SearchFilter::To(val) => Ok(tokenized_field_and_query(
                f.to_text,
                &self.inner.tokenizer,
                val,
            )),
            SearchFilter::Subject(val) => Ok(tokenized_field_and_query(
                f.subject,
                &self.inner.tokenizer,
                val,
            )),
            SearchFilter::HasAttachment(has) => Ok(Box::new(TermQuery::new(
                Term::from_field_i64(f.has_attachments, i64::from(*has)),
                IndexRecordOption::Basic,
            ))),
            SearchFilter::Unread(unread) => Ok(Box::new(TermQuery::new(
                Term::from_field_i64(f.is_read, i64::from(!*unread)),
                IndexRecordOption::Basic,
            ))),
            SearchFilter::Account(account_id) => Ok(Box::new(TermQuery::new(
                Term::from_field_text(f.account_id, account_id),
                IndexRecordOption::Basic,
            ))),
            SearchFilter::Folder(folder_val) => {
                let exact: Box<dyn Query> = Box::new(TermQuery::new(
                    Term::from_field_text(f.folder_id, folder_val),
                    IndexRecordOption::Basic,
                ));
                let by_name = tokenized_field_and_query(
                    f.folder_text,
                    &self.inner.tokenizer,
                    folder_val,
                );
                Ok(Box::new(BooleanQuery::new(vec![
                    (Occur::Should, exact),
                    (Occur::Should, by_name),
                ])))
            }
            SearchFilter::MessageType(cat) => Ok(Box::new(TermQuery::new(
                Term::from_field_text(f.category, category_to_str(*cat)),
                IndexRecordOption::Basic,
            ))),
            SearchFilter::After(dt) => Ok(Box::new(RangeQuery::new(
                Bound::Included(Term::from_field_i64(
                    f.received_at_ms,
                    dt.timestamp_millis(),
                )),
                Bound::Unbounded,
            ))),
            SearchFilter::Before(dt) => Ok(Box::new(RangeQuery::new(
                Bound::Unbounded,
                Bound::Included(Term::from_field_i64(
                    f.received_at_ms,
                    dt.timestamp_millis(),
                )),
            ))),
        }
    }
}

impl SearchEngine for MailSearchIndex {
    fn parse_query(&self, raw: &str) -> CoreResult<ParsedSearchQuery> {
        query_parser::parse_search_query(raw)
    }

    fn index_message(&self, message: &MessageDetail) -> CoreResult<()> {
        let writer = self
            .inner
            .writer
            .lock()
            .map_err(|_| CoreError::Search("index writer mutex poisoned".into()))?;
        add_or_replace_doc(&writer, self.inner.fields, message)
    }

    fn delete_message(&self, message_id: &str) -> CoreResult<()> {
        let writer = self
            .inner
            .writer
            .lock()
            .map_err(|_| CoreError::Search("index writer mutex poisoned".into()))?;
        writer.delete_term(Term::from_field_text(
            self.inner.fields.message_id,
            message_id,
        ));
        Ok(())
    }

    fn commit(&self) -> CoreResult<()> {
        {
            let mut writer = self
                .inner
                .writer
                .lock()
                .map_err(|_| CoreError::Search("index writer mutex poisoned".into()))?;
            writer.commit().map_err(map_tantivy_err)?;
        }
        self.inner.reader.reload().map_err(map_tantivy_err)?;
        Ok(())
    }

    fn search(&self, request: &SearchRequest) -> CoreResult<SearchResponse> {
        let started = Instant::now();
        let parsed = self.parse_query(&request.query)?;

        let mut base_query: Box<dyn Query> = match &parsed.root {
            Some(root) => self.compile_node(root)?,
            None => Box::new(AllQuery),
        };

        if let Some(account_id) = &request.account_id {
            let acc_filter: Box<dyn Query> = Box::new(TermQuery::new(
                Term::from_field_text(self.inner.fields.account_id, account_id),
                IndexRecordOption::Basic,
            ));
            base_query = Box::new(BooleanQuery::new(vec![
                (Occur::Must, base_query),
                (Occur::Must, acc_filter),
            ]));
        }

        let searcher = self.inner.reader.searcher();
        let limit = request.limit as usize;
        let offset = request.offset as usize;

        let (total_hits, top_docs) = if limit == 0 {
            let count = searcher.search(&*base_query, &Count).map_err(map_tantivy_err)?;
            (count as u64, Vec::new())
        } else {
            searcher
                .search(
                    &*base_query,
                    &(
                        Count,
                        TopDocs::with_limit(limit)
                            .and_offset(offset)
                            .order_by_score(),
                    ),
                )
                .map_err(map_tantivy_err)
                .map(|(c, docs)| (c as u64, docs))?
        };

        let f = self.inner.fields;
        let (subj_gen, body_gen) = if request.highlight && !top_docs.is_empty() {
            let mut sg =
                SnippetGenerator::create(&searcher, &*base_query, f.subject).map_err(map_tantivy_err)?;
            sg.set_max_num_chars(240);
            let mut bg = SnippetGenerator::create(&searcher, &*base_query, f.body_text)
                .map_err(map_tantivy_err)?;
            bg.set_max_num_chars(180);
            (Some(sg), Some(bg))
        } else {
            (None, None)
        };

        let query_terms: BTreeSet<String> = parsed
            .free_text
            .iter()
            .flat_map(|t| self.inner.tokenizer.tokenize_terms(t))
            .collect();

        let mut hits = Vec::with_capacity(top_docs.len());
        for (score, doc_addr) in top_docs {
            let doc: TantivyDocument = searcher.doc(doc_addr).map_err(map_tantivy_err)?;
            let summary_str = doc
                .get_first(f.summary_json)
                .and_then(|v| v.as_str())
                .ok_or_else(|| CoreError::Search("missing summary_json in Tantivy doc".into()))?;
            let summary: MessageSummary =
                serde_json::from_str(summary_str).map_err(|e| CoreError::Search(e.to_string()))?;

            let mut matched_fields = Vec::new();
            let (highlighted_subject, highlighted_snippet) =
                if let (Some(sg), Some(bg)) = (&subj_gen, &body_gen) {
                    let mut s_snip = sg.snippet_from_doc(&doc);
                    let hl_subj = if !s_snip.is_empty() {
                        matched_fields.push("subject".to_string());
                        s_snip.set_snippet_prefix_postfix("<mark>", "</mark>");
                        s_snip.to_html()
                    } else {
                        summary.subject.clone()
                    };

                    let mut b_snip = bg.snippet_from_doc(&doc);
                    let hl_body = if !b_snip.is_empty() {
                        matched_fields.push("body".to_string());
                        b_snip.set_snippet_prefix_postfix("<mark>", "</mark>");
                        b_snip.to_html()
                    } else {
                        summary.snippet.clone()
                    };
                    (Some(hl_subj), hl_body)
                } else {
                    (None, summary.snippet.clone())
                };

            if !query_terms.is_empty() {
                if !matched_fields.iter().any(|x| x == "subject")
                    && field_matches_any(&self.inner.tokenizer, &summary.subject, &query_terms)
                {
                    matched_fields.push("subject".to_string());
                }
                let sender_text = format!(
                    "{} {}",
                    summary.from.name.as_deref().unwrap_or_default(),
                    summary.from.address
                );
                if field_matches_any(&self.inner.tokenizer, &sender_text, &query_terms) {
                    matched_fields.push("from".to_string());
                }
                if request.highlight && !matched_fields.iter().any(|x| x == "body") {
                    if let Some(body_str) = doc.get_first(f.body_text).and_then(|v| v.as_str()) {
                        if field_matches_any(&self.inner.tokenizer, body_str, &query_terms) {
                            matched_fields.push("body".to_string());
                        }
                    }
                }
            }

            hits.push(SearchHit {
                message: summary,
                score,
                highlighted_subject,
                highlighted_snippet,
                matched_fields,
            });
        }

        let took_ms = started.elapsed().as_millis() as u64;
        Ok(SearchResponse {
            hits,
            total_hits,
            took_ms,
            parsed_query: parsed,
        })
    }
}

fn build_schema() -> (Schema, SchemaFields) {
    let mut builder = Schema::builder();

    let jieba_indexed_stored = TextOptions::default()
        .set_indexing_options(
            TextFieldIndexing::default()
                .set_tokenizer(JIEBA_TOKENIZER_NAME)
                .set_index_option(IndexRecordOption::WithFreqsAndPositions),
        )
        .set_stored();

    let jieba_indexed_only = TextOptions::default().set_indexing_options(
        TextFieldIndexing::default()
            .set_tokenizer(JIEBA_TOKENIZER_NAME)
            .set_index_option(IndexRecordOption::WithFreqsAndPositions),
    );

    let message_id = builder.add_text_field("message_id", STRING);
    let account_id = builder.add_text_field("account_id", STRING);
    let folder_id = builder.add_text_field("folder_id", STRING);
    let folder_text = builder.add_text_field("folder_text", jieba_indexed_only.clone());
    let category = builder.add_text_field("category", STRING);
    let is_read = builder.add_i64_field("is_read", INDEXED | FAST);
    let has_attachments = builder.add_i64_field("has_attachments", INDEXED | FAST);
    let received_at_ms = builder.add_i64_field("received_at_ms", INDEXED | FAST);

    let subject = builder.add_text_field("subject", jieba_indexed_stored.clone());
    let from_text = builder.add_text_field("from_text", jieba_indexed_only.clone());
    let to_text = builder.add_text_field("to_text", jieba_indexed_only);
    let body_text = builder.add_text_field("body_text", jieba_indexed_stored);
    let summary_json = builder.add_text_field("summary_json", STORED);

    let schema = builder.build();
    let fields = SchemaFields {
        message_id,
        account_id,
        folder_id,
        folder_text,
        category,
        is_read,
        has_attachments,
        received_at_ms,
        subject,
        from_text,
        to_text,
        body_text,
        summary_json,
    };
    (schema, fields)
}

fn add_or_replace_doc(
    writer: &IndexWriter,
    fields: SchemaFields,
    msg: &MessageDetail,
) -> CoreResult<()> {
    writer.delete_term(Term::from_field_text(fields.message_id, &msg.summary.id));
    let doc = build_document(fields, msg)?;
    writer.add_document(doc).map_err(map_tantivy_err)?;
    Ok(())
}

fn build_document(fields: SchemaFields, msg: &MessageDetail) -> CoreResult<TantivyDocument> {
    let s = &msg.summary;
    let summary_json =
        serde_json::to_string(s).map_err(|e| CoreError::Search(e.to_string()))?;

    let from_text = match &s.from.name {
        Some(name) if !name.is_empty() => format!("{name} {}", s.from.address),
        _ => s.from.address.clone(),
    };

    let mut to_parts = Vec::with_capacity(s.to.len() + msg.cc.len());
    for addr in s.to.iter().chain(msg.cc.iter()) {
        if let Some(name) = &addr.name {
            if !name.is_empty() {
                to_parts.push(name.as_str());
            }
        }
        to_parts.push(addr.address.as_str());
    }
    let to_text = to_parts.join(" ");

    let base_body = if let Some(text) = msg.text_body.as_deref().filter(|b| !b.trim().is_empty()) {
        text.to_string()
    } else if let Some(html) = msg
        .sanitized_html_body
        .as_deref()
        .or(msg.html_body.as_deref())
        .filter(|h| !h.trim().is_empty())
    {
        strip_html_for_search(html)
    } else {
        s.snippet.clone()
    };

    let mut extra_terms: Vec<String> = Vec::new();
    for att in &msg.attachments {
        if !att.filename.trim().is_empty() {
            extra_terms.push(att.filename.clone());
        }
    }
    if let Some(ext) = &msg.extraction {
        match &ext.data {
            ExtractionData::Otp(otp) => {
                extra_terms.push(otp.code.clone());
                if let Some(svc) = &otp.service_name {
                    extra_terms.push(svc.clone());
                }
            }
            ExtractionData::Bill(bill) => {
                extra_terms.push(bill.amount.clone());
                if let Some(m) = &bill.merchant {
                    extra_terms.push(m.clone());
                }
                if let Some(inv) = &bill.invoice_number {
                    extra_terms.push(inv.clone());
                }
            }
            ExtractionData::Logistics(log) => {
                extra_terms.push(log.tracking_number.clone());
                if let Some(c) = &log.carrier {
                    extra_terms.push(c.clone());
                }
            }
        }
    }

    let body_text = if extra_terms.is_empty() {
        base_body
    } else {
        format!("{base_body}\n{}", extra_terms.join(" "))
    };

    let folder_tail = s
        .folder_id
        .rsplit("::")
        .next()
        .unwrap_or(&s.folder_id);
    let folder_role_alias = {
        let lower = folder_tail.to_ascii_lowercase();
        if lower == "inbox" {
            "inbox"
        } else if lower.contains("sent") || folder_tail.contains("已发送") {
            "sent"
        } else if lower.contains("draft") || folder_tail.contains("草稿") {
            "drafts"
        } else if lower.contains("trash") || lower.contains("deleted") || folder_tail.contains("已删除") {
            "trash"
        } else if lower.contains("spam") || lower.contains("junk") || folder_tail.contains("垃圾") {
            "spam"
        } else if lower.contains("archive") || folder_tail.contains("归档") {
            "archive"
        } else {
            ""
        }
    };
    let folder_text = format!("{} {} {}", s.folder_id, folder_tail, folder_role_alias);

    let mut doc = TantivyDocument::default();
    doc.add_text(fields.message_id, &s.id);
    doc.add_text(fields.account_id, &s.account_id);
    doc.add_text(fields.folder_id, &s.folder_id);
    doc.add_text(fields.folder_text, &folder_text);
    doc.add_text(fields.category, category_to_str(s.category));
    doc.add_i64(fields.is_read, i64::from(s.is_read));
    doc.add_i64(fields.has_attachments, i64::from(s.has_attachments));
    doc.add_i64(fields.received_at_ms, s.received_at.timestamp_millis());
    doc.add_text(fields.subject, &s.subject);
    doc.add_text(fields.from_text, &from_text);
    doc.add_text(fields.to_text, &to_text);
    doc.add_text(fields.body_text, &body_text);
    doc.add_text(fields.summary_json, &summary_json);
    Ok(doc)
}

/// Strips HTML tags, `<style>`/`<script>` blocks, and common entities into clean searchable text.
fn strip_html_for_search(html: &str) -> String {
    let mut out = String::with_capacity(html.len() / 2);
    let bytes = html.as_bytes();
    let lower = html.to_ascii_lowercase();
    let mut i = 0usize;
    let mut last_space = true;

    while i < bytes.len() {
        if bytes[i] == b'<' {
            let rest_lower = &lower[i..];
            if rest_lower.starts_with("<style") {
                if let Some(end_rel) = rest_lower.find("</style>") {
                    i += end_rel + "</style>".len();
                    continue;
                }
            } else if rest_lower.starts_with("<script") {
                if let Some(end_rel) = rest_lower.find("</script>") {
                    i += end_rel + "</script>".len();
                    continue;
                }
            }
            if let Some(gt_rel) = html[i..].find('>') {
                i += gt_rel + 1;
                if !last_space {
                    out.push(' ');
                    last_space = true;
                }
                continue;
            }
        }
        if let Some(ch) = html[i..].chars().next() {
            if ch.is_whitespace() {
                if !last_space {
                    out.push(' ');
                    last_space = true;
                }
            } else {
                out.push(ch);
                last_space = false;
            }
            i += ch.len_utf8();
        } else {
            break;
        }
    }

    out.replace("&nbsp;", " ")
        .replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .trim()
        .to_string()
}

fn weighted_multi_field_term_query(f: SchemaFields, token: &str) -> Box<dyn Query> {
    let q_subject = BoostQuery::new(
        Box::new(TermQuery::new(
            Term::from_field_text(f.subject, token),
            IndexRecordOption::WithFreqsAndPositions,
        )),
        4.0,
    );
    let q_from = BoostQuery::new(
        Box::new(TermQuery::new(
            Term::from_field_text(f.from_text, token),
            IndexRecordOption::WithFreqsAndPositions,
        )),
        2.5,
    );
    let q_to = BoostQuery::new(
        Box::new(TermQuery::new(
            Term::from_field_text(f.to_text, token),
            IndexRecordOption::WithFreqsAndPositions,
        )),
        1.5,
    );
    let q_body = BoostQuery::new(
        Box::new(TermQuery::new(
            Term::from_field_text(f.body_text, token),
            IndexRecordOption::WithFreqsAndPositions,
        )),
        1.0,
    );
    Box::new(DisjunctionMaxQuery::new(vec![
        Box::new(q_subject),
        Box::new(q_from),
        Box::new(q_to),
        Box::new(q_body),
    ]))
}

fn weighted_multi_field_phrase_query(f: SchemaFields, tokens: &[String]) -> Box<dyn Query> {
    let make_phrase = |field: Field, boost: f32| -> Box<dyn Query> {
        let terms: Vec<Term> = tokens
            .iter()
            .map(|t| Term::from_field_text(field, t))
            .collect();
        Box::new(BoostQuery::new(Box::new(PhraseQuery::new(terms)), boost))
    };
    Box::new(DisjunctionMaxQuery::new(vec![
        make_phrase(f.subject, 4.0),
        make_phrase(f.from_text, 2.5),
        make_phrase(f.to_text, 1.5),
        make_phrase(f.body_text, 1.0),
    ]))
}

fn tokenized_field_and_query(
    field: Field,
    tokenizer: &JiebaTokenizer,
    raw: &str,
) -> Box<dyn Query> {
    let tokens = tokenizer.tokenize_terms(raw);
    if tokens.is_empty() {
        return Box::new(EmptyQuery);
    }
    if tokens.len() == 1 {
        return Box::new(TermQuery::new(
            Term::from_field_text(field, &tokens[0]),
            IndexRecordOption::WithFreqsAndPositions,
        ));
    }
    let subqueries: Vec<(Occur, Box<dyn Query>)> = tokens
        .into_iter()
        .map(|tok| {
            (
                Occur::Must,
                Box::new(TermQuery::new(
                    Term::from_field_text(field, &tok),
                    IndexRecordOption::WithFreqsAndPositions,
                )) as Box<dyn Query>,
            )
        })
        .collect();
    Box::new(BooleanQuery::new(subqueries))
}

fn field_matches_any(
    tokenizer: &JiebaTokenizer,
    text: &str,
    query_terms: &BTreeSet<String>,
) -> bool {
    tokenizer
        .tokenize_terms(text)
        .iter()
        .any(|t| query_terms.contains(t))
}

fn category_to_str(category: MessageCategory) -> &'static str {
    match category {
        MessageCategory::Normal => "normal",
        MessageCategory::Otp => "otp",
        MessageCategory::Bill => "bill",
        MessageCategory::Logistics => "logistics",
        MessageCategory::Newsletter => "newsletter",
        MessageCategory::Notification => "notification",
    }
}

fn map_tantivy_err(err: tantivy::TantivyError) -> CoreError {
    CoreError::Search(err.to_string())
}

fn map_io_err(err: std::io::Error) -> CoreError {
    CoreError::Search(err.to_string())
}
