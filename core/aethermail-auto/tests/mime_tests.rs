use aethermail_auto::MailAutoProcessor;
use aethermail_types::AutoProcessor;
use encoding_rs::{BIG5, GB18030, GBK};

fn b64_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity((input.len() + 2) / 3 * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((triple >> 18) & 0x3F) as usize] as char);
        out.push(TABLE[((triple >> 12) & 0x3F) as usize] as char);
        out.push(if chunk.len() > 1 {
            TABLE[((triple >> 6) & 0x3F) as usize] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            TABLE[(triple & 0x3F) as usize] as char
        } else {
            '='
        });
    }
    out
}

fn qp_encode_bytes(input: &[u8]) -> String {
    let mut out = String::new();
    for &b in input {
        if (0x21..=0x7E).contains(&b) && b != b'=' && b != b'?' && b != b'_' {
            out.push(b as char);
        } else if b == b' ' {
            out.push('_');
        } else {
            out.push_str(&format!("={:02X}", b));
        }
    }
    out
}

#[test]
fn au01_parses_raw_gbk_headers_and_body_without_mojibake() {
    let processor = MailAutoProcessor::new();
    let subject_utf8 = "招商银行信用卡电子账单通知";
    let sender_utf8 = "招商银行客服";
    let body_utf8 = "尊敬的客户您好，您本期的信用卡账单已生成，金额为 ￥3,482.50。";

    let (subject_gbk, _, _) = GBK.encode(subject_utf8);
    let (sender_gbk, _, _) = GBK.encode(sender_utf8);
    let (body_gbk, _, _) = GBK.encode(body_utf8);

    // Raw unencoded GBK bytes inside headers (common in legacy QQ Mail / Chinese MTAs)
    let mut raw = Vec::new();
    raw.extend_from_slice(b"From: ");
    raw.extend_from_slice(&sender_gbk);
    raw.extend_from_slice(b" <bill@cmbchina.com>\r\n");
    raw.extend_from_slice(b"To: user@qq.com\r\n");
    raw.extend_from_slice(b"Subject: ");
    raw.extend_from_slice(&subject_gbk);
    raw.extend_from_slice(b"\r\n");
    raw.extend_from_slice(b"Date: Thu, 04 Dec 2026 10:30:00 +0800\r\n");
    raw.extend_from_slice(b"Message-ID: <cmb-001@cmbchina.com>\r\n");
    raw.extend_from_slice(b"Content-Type: text/plain; charset=gbk\r\n\r\n");
    raw.extend_from_slice(&body_gbk);

    let parsed = processor.parse_mime(&raw).expect("GBK email should parse");
    assert_eq!(parsed.subject, subject_utf8);
    assert_eq!(parsed.from.address, "bill@cmbchina.com");
    assert_eq!(parsed.from.name.as_deref(), Some(sender_utf8));
    assert!(parsed.text_body.as_deref().unwrap_or("").contains("￥3,482.50"));
    assert_eq!(parsed.message_id_header.as_deref(), Some("<cmb-001@cmbchina.com>"));
    assert!(!parsed.subject.contains('\u{FFFD}'));
}

#[test]
fn au01_repairs_qq_mail_gb2312_declared_as_gb18030_and_missing_charset() {
    let processor = MailAutoProcessor::new();
    // Includes '€' and '镕' which require GB18030/GBK superset beyond strict GB2312
    let subject_utf8 = "朱镕基传记订单确认 €29.90";
    let body_utf8 = "感谢订购，实付金额 €29.90，收件人：朱镕基先生。";

    let (subject_gb18030, _, _) = GB18030.encode(subject_utf8);
    let (body_gb18030, _, _) = GB18030.encode(body_utf8);

    // Case A: Content-Type lies and claims charset=gb2312 while payload is GB18030
    let mut raw_declared_gb2312 = Vec::new();
    raw_declared_gb2312.extend_from_slice(b"From: \"=?gb2312?B?");
    raw_declared_gb2312.extend_from_slice(b64_encode(GB18030.encode("QQ邮箱团队").0.as_ref()).as_bytes());
    raw_declared_gb2312.extend_from_slice(b"?=\" <noreply@qq.com>\r\n");
    raw_declared_gb2312.extend_from_slice(b"To: buyer@qq.com\r\n");
    raw_declared_gb2312.extend_from_slice(b"Subject: =?gb2312?B?");
    raw_declared_gb2312.extend_from_slice(b64_encode(&subject_gb18030).as_bytes());
    raw_declared_gb2312.extend_from_slice(b"?=\r\n");
    raw_declared_gb2312.extend_from_slice(b"Content-Type: text/plain; charset=\"gb2312\"\r\n\r\n");
    raw_declared_gb2312.extend_from_slice(&body_gb18030);

    let parsed = processor
        .parse_mime(&raw_declared_gb2312)
        .expect("GB18030 email labeled gb2312 should repair cleanly");
    assert_eq!(parsed.subject, subject_utf8);
    assert_eq!(parsed.from.name.as_deref(), Some("QQ邮箱团队"));
    assert!(parsed.text_body.as_deref().unwrap_or("").contains("朱镕基先生"));
    assert!(parsed.text_body.as_deref().unwrap_or("").contains("€29.90"));

    // Case B: Missing charset parameter completely with raw GB18030 bytes in body
    let mut raw_missing_charset = Vec::new();
    raw_missing_charset.extend_from_slice(b"From: sender@163.com\r\n");
    raw_missing_charset.extend_from_slice(b"To: receiver@163.com\r\n");
    raw_missing_charset.extend_from_slice(b"Subject: ");
    raw_missing_charset.extend_from_slice(&subject_gb18030);
    raw_missing_charset.extend_from_slice(b"\r\nContent-Type: text/plain\r\n\r\n");
    raw_missing_charset.extend_from_slice(&body_gb18030);

    let parsed_missing = processor
        .parse_mime(&raw_missing_charset)
        .expect("missing charset raw GB18030 should auto-detect and decode");
    assert_eq!(parsed_missing.subject, subject_utf8);
    assert!(parsed_missing.text_body.as_deref().unwrap_or("").contains("朱镕基先生"));
}

#[test]
fn au01_parses_big5_and_iso8859_1_emails() {
    let processor = MailAutoProcessor::new();

    // BIG5 Traditional Chinese
    let big5_subject = "台灣高鐵訂位確認通知";
    let big5_body = "親愛的旅客您好，您的車票已開立完成。";
    let (sub_b5, _, _) = BIG5.encode(big5_subject);
    let (body_b5, _, _) = BIG5.encode(big5_body);

    let mut raw_big5 = Vec::new();
    raw_big5.extend_from_slice(b"From: service@thsrc.com.tw\r\nTo: me@aether.test\r\n");
    raw_big5.extend_from_slice(format!("Subject: =?BIG5?B?{}?=\r\n", b64_encode(&sub_b5)).as_bytes());
    raw_big5.extend_from_slice(b"Content-Type: text/plain; charset=big5\r\n\r\n");
    raw_big5.extend_from_slice(&body_b5);

    let parsed_b5 = processor.parse_mime(&raw_big5).expect("BIG5 email should parse");
    assert_eq!(parsed_b5.subject, big5_subject);
    assert_eq!(parsed_b5.text_body.as_deref().unwrap_or("").trim(), big5_body);

    // ISO-8859-1 (Latin-1)
    let raw_latin1: &[u8] = b"From: Caf\xe9 Paris <info@cafe.fr>\r\n\
To: guest@aether.test\r\n\
Subject: R\xe9servation confirm\xe9e\r\n\
Content-Type: text/plain; charset=iso-8859-1\r\n\r\n\
Votre r\xe9servation pour d\xe9jeuner est confirm\xe9e.";

    let parsed_l1 = processor.parse_mime(raw_latin1).expect("ISO-8859-1 email should parse");
    assert_eq!(parsed_l1.subject, "Réservation confirmée");
    assert_eq!(parsed_l1.from.name.as_deref(), Some("Café Paris"));
    assert!(parsed_l1
        .text_body
        .as_deref()
        .unwrap_or("")
        .contains("Votre réservation pour déjeuner"));
}

#[test]
fn au01_repairs_malformed_and_split_rfc2047_encoded_headers() {
    let processor = MailAutoProcessor::new();

    // Split adjacent RFC 2047 encoded words in GB2312 Q-encoding and GBK B-encoding,
    // plus missing whitespace between encoded word and email address.
    let part1_utf8 = "【顺丰速运】";
    let part2_utf8 = "您的快件 SF1029384756123 已签收";
    let (p1_gbk, _, _) = GBK.encode(part1_utf8);
    let (p2_gbk, _, _) = GBK.encode(part2_utf8);

    let encoded_subject = format!(
        "=?gb2312?Q?{}?=\r\n =?GBK?B?{}?=",
        qp_encode_bytes(&p1_gbk),
        b64_encode(&p2_gbk)
    );
    let (sender_gbk, _, _) = GBK.encode("顺丰客服");
    // Malformed: no space before <...> and mixed lowercase/uppercase charset
    let encoded_from = format!("=?gbk?B?{}?=<notify@sf-express.com>", b64_encode(&sender_gbk));

    let raw = format!(
        "From: {encoded_from}\r\n\
         To: \"Alice\" <alice@aether.test>, \"Bob\" <bob@aether.test>\r\n\
         Cc: carol@aether.test\r\n\
         Reply-To: support@sf-express.com\r\n\
         Subject: {encoded_subject}\r\n\
         Content-Type: text/plain; charset=utf-8\r\n\r\n\
         快件已签收。"
    );

    let parsed = processor
        .parse_mime(raw.as_bytes())
        .expect("malformed RFC2047 should decode cleanly");
    assert_eq!(parsed.subject, format!("{part1_utf8}{part2_utf8}"));
    assert_eq!(parsed.from.name.as_deref(), Some("顺丰客服"));
    assert_eq!(parsed.from.address, "notify@sf-express.com");
    assert_eq!(parsed.to.len(), 2);
    assert_eq!(parsed.cc.len(), 1);
    assert_eq!(parsed.reply_to[0].address, "support@sf-express.com");
}

#[test]
fn au01_parses_multipart_alternative_related_inline_cids_and_attachments() {
    let processor = MailAutoProcessor::new();
    let (att_name_gbk, _, _) = GBK.encode("电子发票_202612.pdf");
    let att_name_rfc2047 = format!("=?gbk?B?{}?=", b64_encode(&att_name_gbk));
    let pdf_bytes = b"%PDF-1.4\n%fake-invoice-payload\n%%EOF";
    let png_bytes = b"\x89PNG\r\n\x1a\nINLINE_LOGO_BYTES";

    let html_body = concat!(
        "<html><body>",
        "<img src=\"cid:logo@aether.test\" alt=\"Logo\">",
        "<img src=\"https://pixel.example/open.gif\" width=\"1\" height=\"1\">",
        "<p>您好，附件为您的电子发票。</p>",
        "</body></html>"
    );

    let raw = format!(
        "From: \"Billing\" <billing@example.com>\r\n\
         To: user@example.com\r\n\
         Subject: =?UTF-8?B?{}?=\r\n\
         MIME-Version: 1.0\r\n\
         Content-Type: multipart/mixed; boundary=\"MIXED_BOUND\"\r\n\
         \r\n\
         --MIXED_BOUND\r\n\
         Content-Type: multipart/related; boundary=\"REL_BOUND\"\r\n\
         \r\n\
         --REL_BOUND\r\n\
         Content-Type: multipart/alternative; boundary=\"ALT_BOUND\"\r\n\
         \r\n\
         --ALT_BOUND\r\n\
         Content-Type: text/plain; charset=utf-8\r\n\
         Content-Transfer-Encoding: base64\r\n\
         \r\n\
         {}\r\n\
         --ALT_BOUND\r\n\
         Content-Type: text/html; charset=utf-8\r\n\
         \r\n\
         {html_body}\r\n\
         --ALT_BOUND--\r\n\
         --REL_BOUND\r\n\
         Content-Type: image/png; name=\"logo.png\"\r\n\
         Content-Transfer-Encoding: base64\r\n\
         Content-ID: <logo@aether.test>\r\n\
         Content-Disposition: inline; filename=\"logo.png\"\r\n\
         \r\n\
         {}\r\n\
         --REL_BOUND--\r\n\
         --MIXED_BOUND\r\n\
         Content-Type: application/pdf; name=\"{att_name_rfc2047}\"\r\n\
         Content-Transfer-Encoding: base64\r\n\
         Content-Disposition: attachment; filename=\"{att_name_rfc2047}\"\r\n\
         \r\n\
         {}\r\n\
         --MIXED_BOUND--\r\n",
        b64_encode("您的电子发票已开具".as_bytes()),
        b64_encode("您好，附件为您的电子发票。".as_bytes()),
        b64_encode(png_bytes),
        b64_encode(pdf_bytes),
    );

    let parsed = processor
        .parse_mime(raw.as_bytes())
        .expect("nested multipart MIME should parse");

    assert_eq!(parsed.subject, "您的电子发票已开具");
    assert_eq!(parsed.text_body.as_deref(), Some("您好，附件为您的电子发票。"));
    assert!(parsed.html_body.as_deref().unwrap_or("").contains("cid:logo@aether.test"));
    assert_eq!(parsed.tracking_pixels_stripped, 1);
    assert!(!parsed
        .sanitized_html_body
        .as_deref()
        .unwrap_or("")
        .contains("pixel.example"));
    assert!(parsed
        .sanitized_html_body
        .as_deref()
        .unwrap_or("")
        .contains("cid:logo@aether.test"));
    assert!(!parsed.snippet.is_empty());

    assert_eq!(parsed.attachments.len(), 2);

    let inline = parsed
        .attachments
        .iter()
        .find(|a| a.is_inline)
        .expect("should have inline CID attachment");
    assert_eq!(inline.content_id.as_deref(), Some("logo@aether.test"));
    assert_eq!(inline.content_type, "image/png");
    assert_eq!(inline.bytes, png_bytes);

    let pdf = parsed
        .attachments
        .iter()
        .find(|a| !a.is_inline)
        .expect("should have PDF attachment");
    assert_eq!(pdf.filename, "电子发票_202612.pdf");
    assert_eq!(pdf.content_type, "application/pdf");
    assert_eq!(pdf.bytes, pdf_bytes);
}

#[test]
fn au07_html_snippet_strips_style_and_script_blocks() {
    let processor = MailAutoProcessor::new();
    let raw = b"From: TikTok <notification@service.tiktok.com>\r\n\
Subject: New update\r\n\
Content-Type: text/html; charset=utf-8\r\n\r\n\
<html><head><style>@import 'https://cdn.example.com/a.css'; body, html { margin: 0 auto !important; }</style>\
<script>console.log('ignored');</script></head>\
<body><p>Hello&nbsp;world &amp; welcome!</p></body></html>";

    let parsed = processor.parse_mime(raw).expect("HTML mail parses cleanly");
    assert!(!parsed.snippet.contains("@import"));
    assert!(!parsed.snippet.contains("margin: 0"));
    assert!(!parsed.snippet.contains("console.log"));
    assert!(parsed.snippet.contains("Hello world & welcome!"));
}

#[test]
fn au08_us_ascii_mislabeled_utf8_rfc2231_boundary_prefix_and_cst_date() {
    let processor = MailAutoProcessor::new();
    let mut raw = Vec::new();
    raw.extend_from_slice(
        b"From: sender@example.com\r\n\
          To: me@example.com\r\n\
          Subject: ",
    );
    raw.extend_from_slice("中文邮件主题".as_bytes());
    raw.extend_from_slice(
        b"\r\n\
          Date: Fri, 04 Dec 2026 12:00:00 +0800 (CST)\r\n\
          Content-Type: multipart/mixed; boundary=\"bnd\"\r\n\r\n\
          --bnd \r\n\
          Content-Type: multipart/alternative; boundary=\"bnd_inner\"\r\n\r\n\
          --bnd_inner\r\n\
          Content-Type: text/plain; charset=us-ascii\r\n\r\n",
    );
    raw.extend_from_slice("正文 mislabeled us-ascii UTF-8".as_bytes());
    raw.extend_from_slice(
        b"\r\n\
          --bnd_inner\r\n\
          Content-Type: text/html; charset=utf-8; name=\"email.html\"\r\n\
          Content-Disposition: inline; filename=\"email.html\"\r\n\r\n\
          <p>HTML body</p>\r\n\
          --bnd_inner--\r\n\
          --bnd\r\n\
          Content-Type: text/plain; charset=utf-8\r\n\r\n\
          -- \r\nFooter disclaimer\r\n\
          --bnd\r\n\
          Content-Type: application/pdf\r\n\
          Content-Disposition: attachment; filename*0*=gb18030''%B5%E7%D7%D3; filename*1*=%B7%A2%C6%B1.pdf\r\n\r\n\
          %PDF-1.4\r\n\
          --bnd--\r\n",
    );

    let parsed = processor.parse_mime(&raw).expect("complex MIME should parse");
    assert_eq!(parsed.subject, "中文邮件主题");
    assert!(parsed.sent_at.is_some(), "Date with (CST) comment should parse");
    let text = parsed.text_body.as_deref().unwrap_or("");
    assert!(text.contains("正文 mislabeled us-ascii UTF-8"), "got {text:?}");
    assert!(text.contains("Footer disclaimer"), "multipart/mixed footer preserved: {text:?}");
    assert_eq!(parsed.html_body.as_deref().map(str::trim), Some("<p>HTML body</p>"));
    assert_eq!(parsed.attachments.len(), 1);
    assert_eq!(parsed.attachments[0].filename, "电子发票.pdf");
}
