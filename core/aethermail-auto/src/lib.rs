pub mod extractors;
pub mod mime;
pub mod rules;
pub mod tracker;

use aethermail_types::{
    AutoProcessor, BackfillRequest, BackfillResult, CoreEvent, CoreResult, ExtractionResult,
    MailStorage, MessageDetail, ParsedMimeMessage, RuleAction, RuleDefinition,
};

pub use rules::{DelayedArchiveQueue, DelayedArchiveTask};

/// Automated MIME repair, tracking-pixel stripping, extraction, and rule engine.
#[derive(Debug, Default, Clone)]
pub struct MailAutoProcessor;

impl MailAutoProcessor {
    pub fn new() -> Self {
        Self
    }

    /// Retroactively executes a rule over stored messages and emits progress events.
    pub fn run_backfill_with_progress<F>(
        &self,
        storage: &dyn MailStorage,
        request: &BackfillRequest,
        on_progress: F,
    ) -> CoreResult<BackfillResult>
    where
        F: FnMut(CoreEvent),
    {
        rules::run_backfill_with_progress(storage, request, on_progress)
    }

    /// Retroactively executes a rule over stored messages, returning both result and modified IDs.
    pub fn run_backfill_collecting_ids<F>(
        &self,
        storage: &dyn MailStorage,
        request: &BackfillRequest,
        on_progress: F,
    ) -> CoreResult<(BackfillResult, Vec<String>)>
    where
        F: FnMut(CoreEvent),
    {
        rules::run_backfill_collecting_ids(storage, request, on_progress)
    }
}

impl AutoProcessor for MailAutoProcessor {
    fn parse_mime(&self, raw_rfc822: &[u8]) -> CoreResult<ParsedMimeMessage> {
        mime::parse_mime_message(raw_rfc822)
    }

    fn strip_tracking_pixels(&self, html: &str) -> (String, u32) {
        tracker::strip_tracking_pixels(html)
    }

    fn extract(&self, message: &MessageDetail) -> Option<ExtractionResult> {
        extractors::extract_structured_data(message)
    }

    fn evaluate_rules(
        &self,
        rules: &[RuleDefinition],
        message: &MessageDetail,
    ) -> Vec<RuleAction> {
        rules::evaluate_rules(rules, message)
    }

    fn run_backfill(
        &self,
        storage: &dyn MailStorage,
        request: &BackfillRequest,
    ) -> CoreResult<BackfillResult> {
        self.run_backfill_with_progress(storage, request, |_| {})
    }
}
