use aethermail_types::{
    AutoProcessor, BackfillRequest, BackfillResult, CoreError, CoreResult, ExtractionResult,
    MailStorage, MessageDetail, ParsedMimeMessage, RuleAction, RuleDefinition,
};

/// Automated MIME repair, tracking-pixel stripping, extraction, and rule engine.
#[derive(Debug, Default, Clone)]
pub struct MailAutoProcessor;

impl MailAutoProcessor {
    pub fn new() -> Self {
        Self
    }
}

impl AutoProcessor for MailAutoProcessor {
    fn parse_mime(&self, _raw_rfc822: &[u8]) -> CoreResult<ParsedMimeMessage> {
        Err(CoreError::NotImplemented("auto::parse_mime".into()))
    }

    fn strip_tracking_pixels(&self, html: &str) -> (String, u32) {
        (html.to_string(), 0)
    }

    fn extract(&self, _message: &MessageDetail) -> Option<ExtractionResult> {
        None
    }

    fn evaluate_rules(
        &self,
        _rules: &[RuleDefinition],
        _message: &MessageDetail,
    ) -> Vec<RuleAction> {
        Vec::new()
    }

    fn run_backfill(
        &self,
        _storage: &dyn MailStorage,
        _request: &BackfillRequest,
    ) -> CoreResult<BackfillResult> {
        Err(CoreError::NotImplemented("auto::run_backfill".into()))
    }
}
