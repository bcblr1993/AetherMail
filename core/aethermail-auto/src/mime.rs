use std::sync::OnceLock;

use aethermail_types::{
    CoreError, CoreResult, EmailAddress, HeaderPair, ParsedAttachment, ParsedMimeMessage,
};
use chrono::{DateTime, Utc};
use encoding_rs::{BIG5, Encoding, GB18030, UTF_8, WINDOWS_1252};
use regex::Regex;

use crate::tracker::strip_tracking_pixels;

#[derive(Default)]
struct MimeBodies {
    text_body: Option<String>,
    html_body: Option<String>,
    attachments: Vec<ParsedAttachment>,
}

fn find_header_body_split(raw: &[u8]) -> (usize, usize) {
    let mut i = 0;
    while i < raw.len() {
        if i + 3 < raw.len() && &raw[i..i + 4] == b"\r\n\r\n" {
            return (i, i + 4);
        }
        if i + 1 < raw.len() && &raw[i..i + 2] == b"\n\n" {
            return (i, i + 2);
        }
        i += 1;
    }
    (raw.len(), raw.len())
}

fn parse_raw_headers(header_bytes: &[u8]) -> Vec<(String, Vec<u8>)> {
    let mut headers: Vec<(String, Vec<u8>)> = Vec::new();
    let mut start = 0usize;

    while start < header_bytes.len() {
        let mut end = start;
        while end < header_bytes.len() && header_bytes[end] != b'\n' {
            end += 1;
        }
        let mut line = &header_bytes[start..end];
        if line.ends_with(b"\r") {
            line = &line[..line.len() - 1];
        }
        start = if end < header_bytes.len() {
            end + 1
        } else {
            end
        };

        if line.is_empty() {
            continue;
        }
        if (line[0] == b' ' || line[0] == b'\t') && !headers.is_empty() {
            let trimmed_start = line
                .iter()
                .position(|&b| b != b' ' && b != b'\t')
                .unwrap_or(line.len());
            if let Some((_, prev_val)) = headers.last_mut() {
                prev_val.push(b' ');
                prev_val.extend_from_slice(&line[trimmed_start..]);
            }
        } else if let Some(colon) = line.iter().position(|&b| b == b':') {
            let name = String::from_utf8_lossy(&line[..colon]).trim().to_string();
            let val_start = line[colon + 1..]
                .iter()
                .position(|&b| b != b' ' && b != b'\t')
                .map(|p| colon + 1 + p)
                .unwrap_or(line.len());
            headers.push((name, line[val_start..].to_vec()));
        }
    }

    headers
}

fn resolve_encoding(label: &str) -> &'static Encoding {
    let norm = label.trim().trim_matches('"').to_ascii_lowercase();
    match norm.as_str() {
        "gb2312" | "gbk" | "x-gbk" | "cp936" | "ms936" | "gb18030" | "gb_2312-80" => GB18030,
        "big5" | "big5-hkscs" | "cp950" => BIG5,
        "utf-8" | "utf8" => UTF_8,
        "iso-8859-1" | "latin1" | "latin-1" | "us-ascii" | "ascii" => WINDOWS_1252,
        _ => Encoding::for_label(norm.as_bytes()).unwrap_or(UTF_8),
    }
}

fn decode_bytes_with_hint(bytes: &[u8], charset_hint: Option<&str>) -> String {
    if bytes.is_empty() {
        return String::new();
    }
    if bytes.is_ascii() {
        return String::from_utf8_lossy(bytes).into_owned();
    }
    if let Some(hint) = charset_hint {
        let norm = hint.trim().trim_matches('"').to_ascii_lowercase();
        // Mislabeled `us-ascii` / `ascii` carrying non-ASCII bytes should auto-detect UTF-8/GB18030
        // rather than forcing WINDOWS_1252 mojibake.
        if norm != "us-ascii" && norm != "ascii" {
            let enc = resolve_encoding(hint);
            if enc == UTF_8 {
                if let Ok(s) = std::str::from_utf8(bytes) {
                    return s.to_string();
                }
                let (decoded, had_errors) = GB18030.decode_without_bom_handling(bytes);
                if !had_errors {
                    return decoded.into_owned();
                }
            }
            let (decoded, had_errors) = enc.decode_without_bom_handling(bytes);
            if !had_errors {
                return decoded.into_owned();
            }
            if let Ok(s) = std::str::from_utf8(bytes) {
                return s.to_string();
            }
            if enc != UTF_8 {
                return decoded.into_owned();
            }
        }
    }

    if let Ok(s) = std::str::from_utf8(bytes) {
        return s.to_string();
    }
    let (gb, gb_err) = GB18030.decode_without_bom_handling(bytes);
    if !gb_err {
        return gb.into_owned();
    }
    let (b5, b5_err) = BIG5.decode_without_bom_handling(bytes);
    if !b5_err {
        return b5.into_owned();
    }
    let (lat, _) = WINDOWS_1252.decode_without_bom_handling(bytes);
    lat.into_owned()
}

fn decode_base64_lenient(input: &str) -> Vec<u8> {
    let cleaned: String = input.chars().filter(|c| !c.is_ascii_whitespace()).collect();
    let mut out = Vec::with_capacity(cleaned.len() * 3 / 4);
    let mut acc: u32 = 0;
    let mut bits: u8 = 0;
    for b in cleaned.bytes() {
        let val = match b {
            b'A'..=b'Z' => b - b'A',
            b'a'..=b'z' => b - b'a' + 26,
            b'0'..=b'9' => b - b'0' + 52,
            b'+' | b'-' => 62,
            b'/' | b'_' => 63,
            b'=' => break,
            _ => continue,
        };
        acc = (acc << 6) | (val as u32);
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push(((acc >> bits) & 0xFF) as u8);
        }
    }
    out
}

fn decode_qp(bytes: &[u8], underscore_as_space: bool) -> Vec<u8> {
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0usize;
    while i < bytes.len() {
        match bytes[i] {
            b'_' if underscore_as_space => {
                out.push(b' ');
                i += 1;
            }
            b'=' => {
                if i + 2 < bytes.len() && bytes[i + 1] == b'\r' && bytes[i + 2] == b'\n' {
                    i += 3;
                } else if i + 1 < bytes.len() && bytes[i + 1] == b'\n' {
                    i += 2;
                } else if i + 2 < bytes.len() {
                    let hex = &bytes[i + 1..i + 3];
                    if let Ok(s) = std::str::from_utf8(hex) {
                        if let Ok(v) = u8::from_str_radix(s, 16) {
                            out.push(v);
                            i += 3;
                            continue;
                        }
                    }
                    out.push(b'=');
                    i += 1;
                } else {
                    out.push(b'=');
                    i += 1;
                }
            }
            b => {
                out.push(b);
                i += 1;
            }
        }
    }
    out
}

fn rfc2047_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(?is)=\?([^?]+)\?([bq])\?([^?]*)\?=").expect("rfc2047 regex"))
}

fn decode_header_value(raw_bytes: &[u8], body_charset_hint: Option<&str>) -> String {
    // First decode raw bytes only if there are no RFC 2047 tokens, or convert ASCII-safe wrapper
    let has_rfc2047 = raw_bytes.windows(2).any(|w| w == b"=?");
    if !has_rfc2047 {
        return decode_bytes_with_hint(raw_bytes, body_charset_hint);
    }

    // Replace non-UTF8 bytes outside =?...?= lazily after extracting tokens via lossy or split
    let raw_str = if let Ok(s) = std::str::from_utf8(raw_bytes) {
        s.to_string()
    } else {
        decode_bytes_with_hint(raw_bytes, body_charset_hint)
    };

    let re = rfc2047_regex();
    let mut result = String::with_capacity(raw_str.len());
    let mut cursor = 0usize;
    let mut pending_enc: Option<&'static Encoding> = None;
    let mut pending_bytes: Vec<u8> = Vec::new();

    let flush_pending = |enc_opt: &mut Option<&'static Encoding>,
                         buf: &mut Vec<u8>,
                         out: &mut String| {
        if let Some(enc) = enc_opt.take() {
            if !buf.is_empty() {
                let (decoded, _) = enc.decode_without_bom_handling(buf);
                out.push_str(&decoded);
                buf.clear();
            }
        }
    };

    for caps in re.captures_iter(&raw_str) {
        let full = caps.get(0).unwrap();
        let between = &raw_str[cursor..full.start()];
        let charset = caps.get(1).unwrap().as_str();
        let encoding_char = caps.get(2).unwrap().as_str();
        let payload = caps.get(3).unwrap().as_str();

        let decoded_chunk = if encoding_char.eq_ignore_ascii_case("b") {
            decode_base64_lenient(payload)
        } else {
            decode_qp(payload.as_bytes(), true)
        };
        let enc = resolve_encoding(charset);

        // RFC 2047 §6.2: whitespace strictly between adjacent encoded words is ignored.
        if pending_enc.is_some() && between.chars().all(|c| c.is_ascii_whitespace()) {
            if pending_enc == Some(enc) {
                pending_bytes.extend_from_slice(&decoded_chunk);
            } else {
                flush_pending(&mut pending_enc, &mut pending_bytes, &mut result);
                pending_enc = Some(enc);
                pending_bytes.extend_from_slice(&decoded_chunk);
            }
        } else {
            flush_pending(&mut pending_enc, &mut pending_bytes, &mut result);
            result.push_str(between);
            pending_enc = Some(enc);
            pending_bytes.extend_from_slice(&decoded_chunk);
        }
        cursor = full.end();
    }

    flush_pending(&mut pending_enc, &mut pending_bytes, &mut result);
    result.push_str(&raw_str[cursor..]);
    result
}

fn split_semicolon_params(header_val: &str) -> Vec<&str> {
    let mut parts = Vec::new();
    let mut start = 0usize;
    let mut in_quotes = false;
    let mut escaped = false;
    for (idx, ch) in header_val.char_indices() {
        if escaped {
            escaped = false;
            continue;
        }
        if ch == '\\' && in_quotes {
            escaped = true;
            continue;
        }
        if ch == '"' {
            in_quotes = !in_quotes;
        } else if ch == ';' && !in_quotes {
            parts.push(&header_val[start..idx]);
            start = idx + 1;
        }
    }
    parts.push(&header_val[start..]);
    parts
}

fn unquote_param_value(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.starts_with('"') && trimmed.ends_with('"') && trimmed.len() >= 2 {
        let inner = &trimmed[1..trimmed.len() - 1];
        inner.replace("\\\"", "\"").replace("\\\\", "\\")
    } else {
        trimmed.to_string()
    }
}

fn extract_header_param(header_val: &str, param_name: &str) -> Option<String> {
    // Parse standard `param=...`, RFC 2231 `param*=charset'lang'...`, and continuations `param*0*=...; param*1*=...`.
    let target = param_name.to_ascii_lowercase();
    let mut exact_ext: Option<String> = None;
    let mut exact_plain: Option<String> = None;
    let mut cont_segments: Vec<(usize, bool, String)> = Vec::new();

    for segment in split_semicolon_params(header_val) {
        let Some((raw_k, raw_v)) = segment.split_once('=') else {
            continue;
        };
        let key = raw_k.trim().to_ascii_lowercase();
        let val = raw_v.trim();
        if key == format!("{target}*") {
            exact_ext = Some(val.trim_matches('"').to_string());
        } else if key == target {
            exact_plain = Some(unquote_param_value(val));
        } else if let Some(rest) = key.strip_prefix(&target) {
            if let Some(num_str) = rest.strip_prefix('*') {
                let (num_part, is_percent) = if let Some(stripped) = num_str.strip_suffix('*') {
                    (stripped, true)
                } else {
                    (num_str, false)
                };
                if !num_part.is_empty()
                    && num_part.bytes().all(|b| b.is_ascii_digit())
                    && let Ok(idx) = num_part.parse::<usize>()
                {
                    cont_segments.push((idx, is_percent, unquote_param_value(val)));
                }
            }
        }
    }

    if let Some(raw) = exact_ext {
        if let Some((charset_lang, rest)) = raw.split_once("''") {
            let cs = charset_lang.split('\'').next().unwrap_or(charset_lang);
            return Some(percent_decode_with_charset(rest, Some(cs)));
        }
        if let Some((cs, rest)) = raw.split_once('\'').and_then(|(c, r)| {
            r.split_once('\'').map(|(_, actual)| (c, actual))
        }) {
            return Some(percent_decode_with_charset(rest, Some(cs)));
        }
        return Some(percent_decode_with_charset(&raw, None));
    }

    if !cont_segments.is_empty() {
        cont_segments.sort_by_key(|(idx, _, _)| *idx);
        let mut combined_bytes = Vec::new();
        let mut charset_hint: Option<String> = None;
        for (pos, (_, is_percent, seg)) in cont_segments.iter().enumerate() {
            let slice = if pos == 0 && *is_percent {
                if let Some((cs, rest)) = seg.split_once("''") {
                    let c = cs.split('\'').next().unwrap_or(cs).trim();
                    if !c.is_empty() {
                        charset_hint = Some(c.to_string());
                    }
                    rest
                } else {
                    seg.as_str()
                }
            } else {
                seg.as_str()
            };
            if *is_percent {
                combined_bytes.extend_from_slice(&percent_decode_raw(slice));
            } else {
                combined_bytes.extend_from_slice(slice.as_bytes());
            }
        }
        return Some(decode_bytes_with_hint(&combined_bytes, charset_hint.as_deref()));
    }

    exact_plain.map(|raw| decode_header_value(raw.as_bytes(), None))
}

fn percent_decode_raw(s: &str) -> Vec<u8> {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(hex) = std::str::from_utf8(&bytes[i + 1..i + 3]) {
                if let Ok(b) = u8::from_str_radix(hex, 16) {
                    out.push(b);
                    i += 3;
                    continue;
                }
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    out
}

fn percent_decode_with_charset(s: &str, charset: Option<&str>) -> String {
    let raw = percent_decode_raw(s);
    decode_bytes_with_hint(&raw, charset)
}

fn header_str(headers: &[(String, Vec<u8>)], name: &str, charset_hint: Option<&str>) -> Option<String> {
    headers
        .iter()
        .find(|(k, _)| k.eq_ignore_ascii_case(name))
        .map(|(_, v)| decode_header_value(v, charset_hint))
}

fn parse_address_list(raw: &str) -> Vec<EmailAddress> {
    let mut addrs = Vec::new();
    let mut cur = String::new();
    let mut in_quotes = false;
    for ch in raw.chars() {
        match ch {
            '"' => {
                in_quotes = !in_quotes;
                cur.push(ch);
            }
            ',' if !in_quotes => {
                if let Some(a) = parse_single_address(&cur) {
                    addrs.push(a);
                }
                cur.clear();
            }
            _ => cur.push(ch),
        }
    }
    if let Some(a) = parse_single_address(&cur) {
        addrs.push(a);
    }
    addrs
}

fn parse_single_address(raw: &str) -> Option<EmailAddress> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let (Some(lt), Some(gt)) = (trimmed.rfind('<'), trimmed.rfind('>')) {
        if lt < gt {
            let email = trimmed[lt + 1..gt].trim().to_string();
            let name_raw = trimmed[..lt].trim().trim_matches('"').trim();
            let name = if name_raw.is_empty() {
                None
            } else {
                Some(name_raw.to_string())
            };
            return Some(EmailAddress {
                name,
                address: email,
            });
        }
    }
    Some(EmailAddress {
        name: None,
        address: trimmed.to_string(),
    })
}

fn split_multipart_parts<'a>(body: &'a [u8], boundary: &str) -> Vec<&'a [u8]> {
    if boundary.is_empty() {
        return Vec::new();
    }
    let marker = format!("--{boundary}");
    let marker_bytes = marker.as_bytes();
    let mut markers: Vec<(usize, Option<usize>)> = Vec::new();
    let mut i = 0;
    while i + marker_bytes.len() <= body.len() {
        let at_line_start = i == 0 || body[i - 1] == b'\n';
        if at_line_start && &body[i..i + marker_bytes.len()] == marker_bytes {
            let mut after = i + marker_bytes.len();
            if after + 2 <= body.len() && &body[after..after + 2] == b"--" {
                let mut tail = after + 2;
                while tail < body.len() && (body[tail] == b' ' || body[tail] == b'\t') {
                    tail += 1;
                }
                if tail == body.len()
                    || body[tail] == b'\n'
                    || (tail + 1 < body.len() && &body[tail..tail + 2] == b"\r\n")
                {
                    markers.push((i, None));
                    break;
                }
            } else {
                while after < body.len() && (body[after] == b' ' || body[after] == b'\t') {
                    after += 1;
                }
                if after + 2 <= body.len() && &body[after..after + 2] == b"\r\n" {
                    markers.push((i, Some(after + 2)));
                    i = after + 2;
                    continue;
                } else if after < body.len() && body[after] == b'\n' {
                    markers.push((i, Some(after + 1)));
                    i = after + 1;
                    continue;
                }
            }
        }
        i += 1;
    }

    let mut parts = Vec::new();
    for idx in 0..markers.len() {
        let Some(content_start) = markers[idx].1 else {
            break;
        };
        let content_end = if idx + 1 < markers.len() {
            let mut end = markers[idx + 1].0;
            if end >= 2 && &body[end - 2..end] == b"\r\n" {
                end -= 2;
            } else if end >= 1 && body[end - 1] == b'\n' {
                end -= 1;
            }
            end
        } else {
            body.len()
        };
        if content_start <= content_end {
            parts.push(&body[content_start..content_end]);
        }
    }
    parts
}

fn decode_transfer_encoding(body: &[u8], cte: Option<&str>) -> Vec<u8> {
    match cte.map(|s| s.trim().to_ascii_lowercase()).as_deref() {
        Some("base64") => decode_base64_lenient(&String::from_utf8_lossy(body)),
        Some("quoted-printable") => decode_qp(body, false),
        _ => body.to_vec(),
    }
}

fn parse_mime_entity(raw: &[u8], out: &mut MimeBodies, in_alternative: bool) {
    let (hdr_end, body_start) = find_header_body_split(raw);
    let headers = parse_raw_headers(&raw[..hdr_end]);
    let body_bytes = &raw[body_start..];

    let content_type = header_str(&headers, "Content-Type", None)
        .unwrap_or_else(|| "text/plain; charset=utf-8".to_string());
    let ct_essence = content_type
        .split(';')
        .next()
        .unwrap_or("text/plain")
        .trim()
        .to_ascii_lowercase();
    let charset = extract_header_param(&content_type, "charset");

    if ct_essence.starts_with("multipart/") {
        if let Some(boundary) = extract_header_param(&content_type, "boundary") {
            let child_alt = in_alternative || ct_essence == "multipart/alternative";
            for part in split_multipart_parts(body_bytes, &boundary) {
                parse_mime_entity(part, out, child_alt);
            }
            return;
        }
    }

    let cte = header_str(&headers, "Content-Transfer-Encoding", None);
    let decoded_bytes = decode_transfer_encoding(body_bytes, cte.as_deref());

    let disposition = header_str(&headers, "Content-Disposition", charset.as_deref());
    let disp_kind = disposition
        .as_deref()
        .and_then(|d| d.split(';').next())
        .map(|s| s.trim().to_ascii_lowercase());
    let content_id = header_str(&headers, "Content-ID", None)
        .map(|cid| cid.trim().trim_start_matches('<').trim_end_matches('>').to_string())
        .filter(|s| !s.is_empty());

    let filename = disposition
        .as_deref()
        .and_then(|d| extract_header_param(d, "filename"))
        .or_else(|| extract_header_param(&content_type, "name"));

    let is_attachment_disp = disp_kind.as_deref() == Some("attachment");
    let is_inline_disp = disp_kind.as_deref() == Some("inline") || content_id.is_some();

    let is_html_body_filename = filename.as_deref().is_some_and(|n| {
        let lower = n.to_ascii_lowercase();
        lower.ends_with(".html") || lower.ends_with(".htm")
    });
    let is_body_text = (ct_essence == "text/plain" || ct_essence == "text/html")
        && !is_attachment_disp
        && content_id.is_none()
        && (filename.is_none() || (ct_essence == "text/html" && is_html_body_filename));

    if is_body_text {
        let text = decode_bytes_with_hint(&decoded_bytes, charset.as_deref());
        if ct_essence == "text/plain" {
            match &mut out.text_body {
                None => out.text_body = Some(text),
                Some(existing) if !in_alternative && !text.trim().is_empty() => {
                    existing.push_str("\n\n");
                    existing.push_str(&text);
                }
                _ => {}
            }
        } else if ct_essence == "text/html" {
            match &mut out.html_body {
                None => out.html_body = Some(text),
                Some(existing) if !in_alternative && !text.trim().is_empty() => {
                    existing.push_str("<br>");
                    existing.push_str(&text);
                }
                _ => {}
            }
        }
        return;
    }

    let fallback_name = filename.unwrap_or_else(|| {
        if let Some(cid) = &content_id {
            format!("inline-{cid}")
        } else {
            format!("attachment.{}", ct_essence.split('/').nth(1).unwrap_or("bin"))
        }
    });

    out.attachments.push(ParsedAttachment {
        filename: fallback_name,
        content_type: ct_essence,
        content_id,
        is_inline: is_inline_disp && !is_attachment_disp,
        bytes: decoded_bytes,
    });
}

fn html_to_snippet_text(html: &str) -> String {
    static BLOCK_RE: OnceLock<Regex> = OnceLock::new();
    static TAG_RE: OnceLock<Regex> = OnceLock::new();
    let without_blocks = BLOCK_RE
        .get_or_init(|| {
            Regex::new(r"(?is)<(?:style|script|head|title)[^>]*>.*?</(?:style|script|head|title)>")
                .expect("block regex")
        })
        .replace_all(html, " ");
    let stripped = TAG_RE
        .get_or_init(|| Regex::new(r"(?is)<[^>]+>").expect("tag regex"))
        .replace_all(&without_blocks, " ");
    stripped
        .replace("&nbsp;", " ")
        .replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
}

fn build_snippet(text_body: Option<&str>, html_body: Option<&str>) -> String {
    let source = if let Some(t) = text_body {
        t.to_string()
    } else if let Some(h) = html_body {
        html_to_snippet_text(h)
    } else {
        String::new()
    };
    let collapsed: String = source.split_whitespace().collect::<Vec<_>>().join(" ");
    collapsed.chars().take(160).collect()
}

fn parse_mime_date(raw: &str) -> Option<DateTime<Utc>> {
    let trimmed = raw.trim();
    if let Ok(dt) = DateTime::parse_from_rfc2822(trimmed) {
        return Some(dt.with_timezone(&Utc));
    }
    // Strip trailing RFC 5322 comments like `(CST)` or `(UTC)`.
    let without_comment = trimmed.split('(').next().unwrap_or(trimmed).trim();
    let without_weekday = without_comment
        .split_once(',')
        .map(|(_, rest)| rest.trim())
        .unwrap_or(without_comment);
    DateTime::parse_from_rfc2822(without_comment)
        .or_else(|_| DateTime::parse_from_str(without_comment, "%a, %d %b %Y %H:%M:%S %z"))
        .or_else(|_| DateTime::parse_from_str(without_weekday, "%d %b %Y %H:%M:%S %z"))
        .or_else(|_| DateTime::parse_from_str(without_weekday, "%d %b %Y %H:%M %z"))
        .ok()
        .map(|dt| dt.with_timezone(&Utc))
}

/// Parses a raw RFC822 message, repairing QQ Mail / GBK / GB18030 / BIG5 / RFC2047 encodings.
pub fn parse_mime_message(raw_rfc822: &[u8]) -> CoreResult<ParsedMimeMessage> {
    if raw_rfc822.is_empty() {
        return Err(CoreError::Auto("empty RFC822 payload".into()));
    }

    let (hdr_end, _) = find_header_body_split(raw_rfc822);
    let raw_headers = parse_raw_headers(&raw_rfc822[..hdr_end]);

    let root_ct = header_str(&raw_headers, "Content-Type", None).unwrap_or_default();
    let root_charset = extract_header_param(&root_ct, "charset");
    let hint = root_charset.as_deref();

    let subject = header_str(&raw_headers, "Subject", hint).unwrap_or_default();
    let from = header_str(&raw_headers, "From", hint)
        .and_then(|s| parse_address_list(&s).into_iter().next())
        .unwrap_or_else(|| EmailAddress {
            name: None,
            address: String::new(),
        });
    let to = header_str(&raw_headers, "To", hint)
        .map(|s| parse_address_list(&s))
        .unwrap_or_default();
    let cc = header_str(&raw_headers, "Cc", hint)
        .map(|s| parse_address_list(&s))
        .unwrap_or_default();
    let bcc = header_str(&raw_headers, "Bcc", hint)
        .map(|s| parse_address_list(&s))
        .unwrap_or_default();
    let reply_to = header_str(&raw_headers, "Reply-To", hint)
        .map(|s| parse_address_list(&s))
        .unwrap_or_default();
    let message_id_header = header_str(&raw_headers, "Message-ID", None)
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let sent_at = header_str(&raw_headers, "Date", None).and_then(|d| parse_mime_date(&d));

    let headers: Vec<HeaderPair> = raw_headers
        .iter()
        .map(|(k, v)| HeaderPair {
            name: k.clone(),
            value: decode_header_value(v, hint),
        })
        .collect();

    let mut bodies = MimeBodies::default();
    parse_mime_entity(raw_rfc822, &mut bodies, false);

    let (sanitized_html_body, tracking_pixels_stripped) = match &bodies.html_body {
        Some(html) => {
            let (clean, count) = strip_tracking_pixels(html);
            (Some(clean), count)
        }
        None => (None, 0),
    };

    let snippet = build_snippet(
        bodies.text_body.as_deref(),
        sanitized_html_body.as_deref(),
    );

    Ok(ParsedMimeMessage {
        subject,
        from,
        to,
        cc,
        bcc,
        reply_to,
        message_id_header,
        sent_at,
        text_body: bodies.text_body,
        html_body: bodies.html_body,
        sanitized_html_body,
        tracking_pixels_stripped,
        snippet,
        headers,
        attachments: bodies.attachments,
    })
}
