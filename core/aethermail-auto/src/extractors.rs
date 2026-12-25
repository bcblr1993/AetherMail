use std::sync::OnceLock;

use aethermail_types::{
    BillExtraction, ExtractionData, ExtractionKind, ExtractionResult, LogisticsExtraction,
    MessageDetail, OtpExtraction,
};
use chrono::{Duration, Utc};
use regex::Regex;
use uuid::Uuid;

fn strip_html_tags(html: &str) -> String {
    static BLOCK_RE: OnceLock<Regex> = OnceLock::new();
    static RE: OnceLock<Regex> = OnceLock::new();
    let without_blocks = BLOCK_RE
        .get_or_init(|| {
            Regex::new(r"(?is)<(?:style|script|head)[^>]*>.*?</(?:style|script|head)>")
                .expect("block regex")
        })
        .replace_all(html, " ");
    RE.get_or_init(|| Regex::new(r"(?is)<[^>]+>").expect("tag regex"))
        .replace_all(&without_blocks, " ")
        .replace("&nbsp;", " ")
        .replace("&amp;", "&")
}

fn combined_text(message: &MessageDetail) -> String {
    let body = message
        .text_body
        .clone()
        .or_else(|| message.sanitized_html_body.as_deref().map(strip_html_tags))
        .or_else(|| message.html_body.as_deref().map(strip_html_tags))
        .unwrap_or_default();
    format!("{}\n{}", message.summary.subject, body)
}

fn extract_service_name(message: &MessageDetail, text: &str) -> Option<String> {
    static BRACKET_RE: OnceLock<Regex> = OnceLock::new();
    let bracket_re = BRACKET_RE
        .get_or_init(|| Regex::new(r"^[【\[]([^】\]]{2,32})[】\]]").expect("bracket regex"));
    if let Some(caps) = bracket_re.captures(message.summary.subject.trim()) {
        return Some(caps[1].trim().to_string());
    }

    static EN_SVC_RE: OnceLock<Regex> = OnceLock::new();
    let en_re = EN_SVC_RE.get_or_init(|| {
        Regex::new(r"(?i)(?:Your\s+([A-Z][A-Za-z0-9._-]{1,24})\s+(?:verification|security|login)\s+code|sign\s+in\s+to\s+([A-Z][A-Za-z0-9._-]{1,24}))")
            .expect("en svc regex")
    });
    if let Some(caps) = en_re.captures(text) {
        if let Some(m) = caps.get(1).or_else(|| caps.get(2)) {
            return Some(m.as_str().trim().to_string());
        }
    }

    if let Some(name) = &message.summary.from.name {
        let trimmed = name.trim();
        if !trimmed.is_empty() {
            return Some(trimmed.to_string());
        }
    }
    message
        .summary
        .from
        .address
        .split('@')
        .nth(1)
        .map(|d| d.split('.').next().unwrap_or(d).to_string())
}

fn extract_expiry_seconds(text: &str) -> Option<u32> {
    static MIN_RE: OnceLock<Regex> = OnceLock::new();
    static HR_RE: OnceLock<Regex> = OnceLock::new();
    static SEC_RE: OnceLock<Regex> = OnceLock::new();

    if let Some(caps) = MIN_RE
        .get_or_init(|| Regex::new(r"(?i)(\d{1,3})\s*(?:分钟|min(?:ute)?s?)").unwrap())
        .captures(text)
    {
        if let Ok(m) = caps[1].parse::<u32>() {
            return Some(m * 60);
        }
    }
    if let Some(caps) = HR_RE
        .get_or_init(|| Regex::new(r"(?i)(\d{1,2})\s*(?:小时|hours?|hrs?)").unwrap())
        .captures(text)
    {
        if let Ok(h) = caps[1].parse::<u32>() {
            return Some(h * 3600);
        }
    }
    if let Some(caps) = SEC_RE
        .get_or_init(|| Regex::new(r"(?i)(\d{1,4})\s*(?:秒|seconds?|secs?)").unwrap())
        .captures(text)
    {
        if let Ok(s) = caps[1].parse::<u32>() {
            return Some(s);
        }
    }
    None
}

fn try_extract_otp(message: &MessageDetail, text: &str) -> Option<OtpExtraction> {
    static OTP_KEYWORD_RE: OnceLock<Regex> = OnceLock::new();
    let has_keyword = OTP_KEYWORD_RE
        .get_or_init(|| {
            Regex::new(r"(?i)(?:验证码|动态口令|校验码|安全码|一次性密码|verification\s+code|security\s+code|one-time\s+(?:password|code|passcode)|login\s+code|passcode|\botp\b)")
                .unwrap()
        })
        .is_match(text);
    if !has_keyword {
        return None;
    }

    static CN_EN_OTP_RE: OnceLock<Regex> = OnceLock::new();
    let re = CN_EN_OTP_RE.get_or_init(|| {
        Regex::new(
            r"(?i)(?:验证码|动态口令|校验码|安全码|一次性密码|verification\s+code|security\s+code|one-time\s+(?:verification\s+)?code|login\s+code|passcode|\botp\b)\s*(?:为|是|is|:|：|\s)*[【\[「“]?\s*([A-Z0-9]{4,8})\s*[】\]」”]?\b",
        )
        .unwrap()
    });
    static BEFORE_KW_OTP_RE: OnceLock<Regex> = OnceLock::new();
    let before_re = BEFORE_KW_OTP_RE.get_or_init(|| {
        Regex::new(
            r"(?i)\b([A-Z0-9]{4,8})\s+(?:is\s+your\s+(?:verification|security|login|one-time)\s+code|为您的?验证码|是您的?验证码)",
        )
        .unwrap()
    });

    let code = re
        .captures(text)
        .or_else(|| before_re.captures(text))
        .and_then(|caps| caps.get(1))
        .map(|m| m.as_str().to_string())?;
    // Must contain at least one digit so plain words like "valid" are never captured.
    if !code.bytes().any(|b| b.is_ascii_digit()) {
        return None;
    }

    let expires_in_seconds = extract_expiry_seconds(text);
    let expires_at =
        expires_in_seconds.map(|sec| message.summary.received_at + Duration::seconds(sec as i64));

    Some(OtpExtraction {
        code,
        service_name: extract_service_name(message, text),
        expires_in_seconds,
        expires_at,
        purpose: Some("login_verification".to_string()),
        confidence: 0.92,
    })
}

fn try_extract_logistics(text: &str) -> Option<LogisticsExtraction> {
    static LOG_KW_RE: OnceLock<Regex> = OnceLock::new();
    let has_kw = LOG_KW_RE
        .get_or_init(|| {
            Regex::new(r"(?i)(?:顺丰|京东物流|京东包裹|中通|圆通|申通|ems|菜鸟|快递|速运|物流|包裹|运单|快件|揽收|派送|签收|ups|fedex|tracking|shipment|package|delivery)")
                .unwrap()
        })
        .is_match(text);
    if !has_kw {
        return None;
    }

    static CARRIER_PATTERNS: OnceLock<Vec<(Regex, &'static str, &'static str)>> = OnceLock::new();
    let patterns = CARRIER_PATTERNS.get_or_init(|| {
        vec![
            (Regex::new(r"\b(SF\d{10,15})\b").unwrap(), "顺丰速运", "SF"),
            (Regex::new(r"\b(JD[A-Z0-9]{10,16})\b").unwrap(), "京东物流", "JD"),
            (Regex::new(r"\b(ZTO\d{10,15})\b").unwrap(), "中通快递", "ZTO"),
            (Regex::new(r"\b(YT\d{10,15})\b").unwrap(), "圆通速递", "YTO"),
            (Regex::new(r"\b(STO\d{10,15})\b").unwrap(), "申通快递", "STO"),
            (Regex::new(r"\b(E[A-Z]\d{9}[A-Z]{2})\b").unwrap(), "EMS", "EMS"),
            (Regex::new(r"\b(CN\d{10,15})\b").unwrap(), "菜鸟裹裹", "CAINIAO"),
            (Regex::new(r"\b(1Z[0-9A-Z]{16})\b").unwrap(), "UPS", "UPS"),
        ]
    });

    let mut matched: Option<(String, &str, &str)> = None;
    for (re, carrier, code) in patterns {
        if let Some(caps) = re.captures(text) {
            matched = Some((caps[1].to_string(), carrier, code));
            break;
        }
    }

    // Fallback numeric tracking numbers when carrier is explicitly named
    if matched.is_none() {
        let lower = text.to_ascii_lowercase();
        static NUM_RE: OnceLock<Regex> = OnceLock::new();
        let num_re = NUM_RE.get_or_init(|| Regex::new(r"\b(\d{12,15})\b").unwrap());
        if let Some(caps) = num_re.captures(text) {
            if lower.contains("fedex") {
                matched = Some((caps[1].to_string(), "FedEx", "FEDEX"));
            } else if text.contains("中通") {
                matched = Some((caps[1].to_string(), "中通快递", "ZTO"));
            } else if text.contains("圆通") {
                matched = Some((caps[1].to_string(), "圆通速递", "YTO"));
            } else if text.contains("申通") {
                matched = Some((caps[1].to_string(), "申通快递", "STO"));
            }
        }
    }

    let (tracking_number, carrier, carrier_code) = matched?;

    let status = [
        ("已签收", "已签收"),
        ("派送中", "派送中"),
        ("待取件", "待取件"),
        ("已揽收", "已揽收"),
        ("运输中", "运输中"),
        ("正在运输途中", "运输中"),
        ("Out for Delivery", "Out for Delivery"),
        ("In Transit", "In Transit"),
        ("Delivered", "Delivered"),
    ]
    .iter()
    .find(|(needle, _)| text.to_ascii_lowercase().contains(&needle.to_ascii_lowercase()))
    .map(|(_, norm)| (*norm).to_string())
    .or_else(|| Some("In Transit".to_string()));

    static ETA_RE: OnceLock<Regex> = OnceLock::new();
    let estimated_delivery = ETA_RE
        .get_or_init(|| {
            Regex::new(r"(?i)(?:预计|estimated\s+delivery)\s*[:：]?\s*(\d{4}-\d{2}-\d{2})").unwrap()
        })
        .captures(text)
        .map(|c| c[1].to_string());

    Some(LogisticsExtraction {
        tracking_number,
        carrier: Some(carrier.to_string()),
        carrier_code: Some(carrier_code.to_string()),
        status,
        estimated_delivery,
        origin: None,
        destination: None,
        confidence: 0.91,
    })
}

fn parse_minor_units(normalized_decimal: &str) -> Option<i64> {
    let mut parts = normalized_decimal.split('.');
    let int_part = parts.next()?.parse::<i64>().ok()?;
    let frac_str = parts.next().unwrap_or("00");
    let padded = match frac_str.len() {
        0 => "00".to_string(),
        1 => format!("{frac_str}0"),
        2 => frac_str.to_string(),
        _ => frac_str[..2].to_string(),
    };
    let frac_part = padded.parse::<i64>().ok()?;
    Some(int_part * 100 + frac_part)
}

fn try_extract_bill(message: &MessageDetail, text: &str) -> Option<BillExtraction> {
    static STRONG_BILL_KW_RE: OnceLock<Regex> = OnceLock::new();
    static SOFT_BILL_KW_RE: OnceLock<Regex> = OnceLock::new();
    static PROMO_NOISE_RE: OnceLock<Regex> = OnceLock::new();

    let has_strong_bill_kw = STRONG_BILL_KW_RE
        .get_or_init(|| {
            Regex::new(r"(?i)(?:电子账单|信用卡账单|月度.*?账单|消费账单|电子发票|增值税.*?发票|应还|本期应还|支付凭证|支付金额|付款成功|实付|订单金额|开票金额|invoice\s*#|total\s+due|amount\s+due|total\s+billed|receipt\s+from|billing\s+period)")
                .unwrap()
        })
        .is_match(text);
    let has_soft_bill_kw = SOFT_BILL_KW_RE
        .get_or_init(|| {
            Regex::new(r"(?i)(?:账单|发票|收据|invoice|billing|statement|receipt)")
                .unwrap()
        })
        .is_match(text);
    let has_invoice_pdf = message.attachments.iter().any(|a| {
        let lower = a.filename.to_ascii_lowercase();
        a.content_type == "application/pdf"
            && (lower.contains("invoice") || a.filename.contains("发票") || a.filename.contains("账单"))
    });

    if !has_strong_bill_kw && !has_soft_bill_kw && !has_invoice_pdf {
        return None;
    }

    // Reject marketing / credit-limit / coupon emails that only mention a soft keyword without
    // an invoice PDF or explicit payment/billing-due phrasing.
    let is_promo_noise = PROMO_NOISE_RE
        .get_or_init(|| {
            Regex::new(r"(?i)(?:最高可借|授信额度|可借额度|信用额度|立减|满\d+减|优惠券|抵用券|现金红包|抽奖|赢取|免费领|限时特惠|promo\s+code|coupon|up\s+to\s+[\$¥€])")
                .unwrap()
        })
        .is_match(text);
    if is_promo_noise && !has_invoice_pdf && !has_strong_bill_kw {
        return None;
    }

    static AMOUNT_RE: OnceLock<Regex> = OnceLock::new();
    let amount_re = AMOUNT_RE.get_or_init(|| {
        Regex::new(r"(?i)([¥￥$€]|RMB|CNY|USD|EUR|HKD)\s*([0-9]{1,3}(?:,[0-9]{3})*(?:\.[0-9]{1,2})?|[0-9]+(?:\.[0-9]{1,2})?)")
            .unwrap()
    });
    static YUAN_SUFFIX_RE: OnceLock<Regex> = OnceLock::new();
    let yuan_re = YUAN_SUFFIX_RE.get_or_init(|| {
        Regex::new(r"([0-9]{1,3}(?:,[0-9]{3})*(?:\.[0-9]{1,2})?|[0-9]+(?:\.[0-9]{1,2})?)\s*元")
            .unwrap()
    });
    static SKIP_PREFIX_RE: OnceLock<Regex> = OnceLock::new();
    let skip_prefix_re = SKIP_PREFIX_RE.get_or_init(|| {
        Regex::new(r"(?i)(?:最高|额度|满|立减|优惠|红包|奖池|奖金|赠送|up\s+to|save|off)\s*$")
            .unwrap()
    });

    let mut picked: Option<(String, String)> = None;
    for caps in amount_re.captures_iter(text) {
        let Some(m0) = caps.get(0) else { continue };
        let prefix_start = m0.start().saturating_sub(24);
        let mut safe_start = prefix_start;
        while safe_start < m0.start() && !text.is_char_boundary(safe_start) {
            safe_start += 1;
        }
        let prefix = &text[safe_start..m0.start()];
        if skip_prefix_re.is_match(prefix) {
            continue;
        }
        picked = Some((caps[1].to_string(), caps[2].replace(',', "")));
        break;
    }
    if picked.is_none() {
        for caps in yuan_re.captures_iter(text) {
            let Some(m0) = caps.get(0) else { continue };
            let prefix_start = m0.start().saturating_sub(24);
            let mut safe_start = prefix_start;
            while safe_start < m0.start() && !text.is_char_boundary(safe_start) {
                safe_start += 1;
            }
            let prefix = &text[safe_start..m0.start()];
            if skip_prefix_re.is_match(prefix) {
                continue;
            }
            picked = Some(("CNY".to_string(), caps[1].replace(',', "")));
            break;
        }
    }
    let (symbol, raw_num) = picked?;
    let formatted_amount = if raw_num.contains('.') {
        let mut p = raw_num.split('.');
        let i = p.next().unwrap_or("0");
        let f = p.next().unwrap_or("00");
        match f.len() {
            0 => format!("{i}.00"),
            1 => format!("{i}.{f}0"),
            _ => format!("{i}.{}", &f[..2]),
        }
    } else {
        format!("{raw_num}.00")
    };
    let amount_minor_units = parse_minor_units(&formatted_amount);

    let currency = match symbol.to_ascii_uppercase().as_str() {
        "¥" | "￥" | "RMB" | "CNY" => "CNY",
        "$" | "USD" => "USD",
        "€" | "EUR" => "EUR",
        "HKD" => "HKD",
        _ => "USD",
    }
    .to_string();

    static INV_RE: OnceLock<Regex> = OnceLock::new();
    let invoice_number = INV_RE
        .get_or_init(|| {
            Regex::new(r"(?i)Invoice\s*#?\s*([A-Z0-9-]{4,20})\b").unwrap()
        })
        .captures(text)
        .map(|c| c[1].to_string());

    static DUE_RE: OnceLock<Regex> = OnceLock::new();
    let due_date = DUE_RE
        .get_or_init(|| {
            Regex::new(r"(?i)(?:最后还款日|due\s+date|due\s+by)\s*[:：]?\s*(\d{4}-\d{2}-\d{2})")
                .unwrap()
        })
        .captures(text)
        .map(|c| c[1].to_string());

    let merchant = [
        ("招商银行", "招商银行"),
        ("支付宝", "支付宝"),
        ("微信支付", "微信支付"),
        ("Apple Store", "Apple Store"),
        ("Amazon Web Services", "Amazon Web Services"),
        ("AWS", "AWS"),
        ("Hetzner", "Hetzner Online"),
    ]
    .iter()
    .find(|(needle, _)| {
        text.contains(needle)
            || message
                .summary
                .from
                .name
                .as_deref()
                .is_some_and(|n| n.contains(needle))
    })
    .map(|(_, m)| (*m).to_string())
    .or_else(|| message.summary.from.name.clone());

    Some(BillExtraction {
        amount: formatted_amount,
        amount_minor_units,
        currency,
        merchant,
        due_date,
        billing_period: None,
        invoice_number,
        status: Some(if has_invoice_pdf {
            "invoiced".to_string()
        } else {
            "due".to_string()
        }),
        confidence: 0.90,
    })
}

/// Runs deterministic OTP, Bill/Invoice, and Logistics extractors over a message.
pub fn extract_structured_data(message: &MessageDetail) -> Option<ExtractionResult> {
    let text = combined_text(message);

    let (kind, data) = if let Some(otp) = try_extract_otp(message, &text) {
        (ExtractionKind::Otp, ExtractionData::Otp(otp))
    } else if let Some(logistics) = try_extract_logistics(&text) {
        (ExtractionKind::Logistics, ExtractionData::Logistics(logistics))
    } else if let Some(bill) = try_extract_bill(message, &text) {
        (ExtractionKind::Bill, ExtractionData::Bill(bill))
    } else {
        return None;
    };

    Some(ExtractionResult {
        id: Uuid::new_v4().to_string(),
        message_id: message.summary.id.clone(),
        account_id: message.summary.account_id.clone(),
        kind,
        data,
        extracted_at: Utc::now(),
    })
}
