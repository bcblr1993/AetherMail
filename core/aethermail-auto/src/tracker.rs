use std::sync::OnceLock;

use regex::Regex;

const TRACKER_DOMAINS: &[&str] = &[
    "pixel.example",
    "open.track",
    "mailtrack.io",
    "sendgrid.net/wf/open",
    "list-manage.com/track/open",
    "sidekickopen",
    "mandrillapp.com/track/open",
    "track.hubspot.com",
    "postmarkapp.com/track",
    "clicks.aweber.com/y/ct",
];

fn img_tag_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r#"(?is)<img\b(?:"[^"]*"|'[^']*'|[^'">])*>"#).expect("valid img regex")
    })
}

fn attr_regex(name: &str) -> Regex {
    Regex::new(&format!(
        r#"(?is)\b{name}\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#
    ))
    .expect("valid attr regex")
}

fn extract_attr(tag: &str, name: &str) -> Option<String> {
    let re = attr_regex(name);
    let caps = re.captures(tag)?;
    caps.get(1)
        .or_else(|| caps.get(2))
        .or_else(|| caps.get(3))
        .map(|m| m.as_str().trim().to_string())
}

fn parse_px_dimension(raw: &str) -> Option<u32> {
    let cleaned = raw
        .trim()
        .trim_end_matches("px")
        .trim_end_matches("PX")
        .trim();
    cleaned.parse::<u32>().ok()
}

fn style_has_hidden_or_tiny(style: &str) -> bool {
    let lower = style.to_ascii_lowercase();
    let compact: String = lower.chars().filter(|c| !c.is_ascii_whitespace()).collect();
    if compact.contains("display:none") || compact.contains("visibility:hidden") {
        return true;
    }
    if compact.contains("opacity:0;") || compact.ends_with("opacity:0") {
        return true;
    }
    let tiny_w = compact.contains("width:0") || compact.contains("width:1px");
    let tiny_h = compact.contains("height:0") || compact.contains("height:1px");
    tiny_w && tiny_h
}

fn is_tracking_pixel(tag: &str) -> bool {
    let src = extract_attr(tag, "src").unwrap_or_default();
    let src_lower = src.to_ascii_lowercase();
    let is_cid = src_lower.starts_with("cid:");

    if let Some(style) = extract_attr(tag, "style") {
        if style_has_hidden_or_tiny(&style) {
            return true;
        }
    }

    if !is_cid {
        let width = extract_attr(tag, "width").and_then(|v| parse_px_dimension(&v));
        let height = extract_attr(tag, "height").and_then(|v| parse_px_dimension(&v));

        if matches!(width, Some(0)) || matches!(height, Some(0)) {
            return true;
        }
        if matches!((width, height), (Some(w), Some(h)) if w <= 1 && h <= 1) {
            return true;
        }
        if TRACKER_DOMAINS.iter().any(|dom| src_lower.contains(dom)) {
            return true;
        }
    }

    false
}

/// Removes tracking-pixel `<img>` tags from HTML while preserving legitimate content and `cid:` images.
pub fn strip_tracking_pixels(html: &str) -> (String, u32) {
    let re = img_tag_regex();
    let mut out = String::with_capacity(html.len());
    let mut last_end = 0usize;
    let mut stripped = 0u32;

    for m in re.find_iter(html) {
        out.push_str(&html[last_end..m.start()]);
        let tag = m.as_str();
        if is_tracking_pixel(tag) {
            stripped += 1;
        } else {
            out.push_str(tag);
        }
        last_end = m.end();
    }
    out.push_str(&html[last_end..]);

    (out, stripped)
}
