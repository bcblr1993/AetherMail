use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

/// Category of structured data extracted from an email.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ExtractionKind {
    Otp,
    Bill,
    Logistics,
}

/// One-time verification code extracted from an email.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct OtpExtraction {
    pub code: String,
    pub service_name: Option<String>,
    pub expires_in_seconds: Option<u32>,
    pub expires_at: Option<DateTime<Utc>>,
    pub purpose: Option<String>,
    pub confidence: f32,
}

/// Billing or invoice summary extracted from an email.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BillExtraction {
    /// Exact decimal amount string (e.g. "142.80") to prevent floating-point rounding.
    pub amount: String,
    /// Optional minor currency units (e.g. cents/fen).
    pub amount_minor_units: Option<i64>,
    /// ISO 4217 currency code (e.g. "CNY", "USD", "EUR").
    pub currency: String,
    pub merchant: Option<String>,
    pub due_date: Option<String>,
    pub billing_period: Option<String>,
    pub invoice_number: Option<String>,
    pub status: Option<String>,
    pub confidence: f32,
}

/// Shipment or parcel tracking record extracted from an email.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LogisticsExtraction {
    pub tracking_number: String,
    pub carrier: Option<String>,
    pub carrier_code: Option<String>,
    pub status: Option<String>,
    pub estimated_delivery: Option<String>,
    pub origin: Option<String>,
    pub destination: Option<String>,
    pub confidence: f32,
}

/// Tagged extraction payload.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", content = "data", rename_all = "snake_case")]
pub enum ExtractionData {
    Otp(OtpExtraction),
    Bill(BillExtraction),
    Logistics(LogisticsExtraction),
}

/// Persisted extraction record bound to a message.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ExtractionResult {
    pub id: String,
    pub message_id: String,
    pub account_id: String,
    pub kind: ExtractionKind,
    pub data: ExtractionData,
    pub extracted_at: DateTime<Utc>,
}
