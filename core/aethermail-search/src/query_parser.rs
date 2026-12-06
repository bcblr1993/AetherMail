use aethermail_types::{
    CoreError, CoreResult, MessageCategory, ParsedSearchQuery, QueryNode, SearchFilter,
};
use chrono::{DateTime, NaiveDate, TimeZone, Utc};

#[derive(Debug, Clone, PartialEq, Eq)]
enum LexItem {
    Or,
    And,
    Negated(Box<LexItem>),
    Phrase(String),
    Word(String),
}

/// Parses a structured search query string into a `ParsedSearchQuery` AST.
pub fn parse_search_query(raw: &str) -> CoreResult<ParsedSearchQuery> {
    let lexed = lex_query(raw)?;
    let mut filters = Vec::new();
    let mut free_text = Vec::new();

    let root = build_or_ast(&lexed, &mut filters, &mut free_text)?;
    Ok(ParsedSearchQuery {
        raw: raw.to_string(),
        root,
        filters,
        free_text,
    })
}

fn lex_query(raw: &str) -> CoreResult<Vec<LexItem>> {
    let chars: Vec<char> = raw.chars().collect();
    let mut items = Vec::new();
    let mut i = 0usize;

    while i < chars.len() {
        while i < chars.len() && chars[i].is_whitespace() {
            i += 1;
        }
        if i >= chars.len() {
            break;
        }

        let negated = if chars[i] == '-' && i + 1 < chars.len() && !chars[i + 1].is_whitespace() {
            i += 1;
            true
        } else {
            false
        };

        let item = if chars[i] == '"' {
            i += 1;
            let mut phrase = String::new();
            while i < chars.len() && chars[i] != '"' {
                phrase.push(chars[i]);
                i += 1;
            }
            if i < chars.len() && chars[i] == '"' {
                i += 1;
            }
            LexItem::Phrase(phrase)
        } else {
            let mut token = String::new();
            while i < chars.len() && !chars[i].is_whitespace() {
                if chars[i] == '"' {
                    // Support field:"quoted value"
                    i += 1;
                    while i < chars.len() && chars[i] != '"' {
                        token.push(chars[i]);
                        i += 1;
                    }
                    if i < chars.len() && chars[i] == '"' {
                        i += 1;
                    }
                } else {
                    token.push(chars[i]);
                    i += 1;
                }
            }
            if !negated && token == "OR" {
                LexItem::Or
            } else if !negated && token == "AND" {
                LexItem::And
            } else {
                LexItem::Word(token)
            }
        };

        if negated {
            items.push(LexItem::Negated(Box::new(item)));
        } else {
            items.push(item);
        }
    }

    Ok(items)
}

fn build_or_ast(
    items: &[LexItem],
    filters: &mut Vec<SearchFilter>,
    free_text: &mut Vec<String>,
) -> CoreResult<Option<QueryNode>> {
    if items.is_empty() {
        return Ok(None);
    }

    let mut or_branches: Vec<QueryNode> = Vec::new();
    let mut current_and_items: Vec<QueryNode> = Vec::new();

    for item in items {
        match item {
            LexItem::Or => {
                if !current_and_items.is_empty() {
                    or_branches.push(collapse_and(std::mem::take(&mut current_and_items)));
                }
            }
            LexItem::And => {}
            other => {
                if let Some(node) = convert_atom(other, false, filters, free_text)? {
                    current_and_items.push(node);
                }
            }
        }
    }

    if !current_and_items.is_empty() {
        or_branches.push(collapse_and(current_and_items));
    }

    Ok(match or_branches.len() {
        0 => None,
        1 => or_branches.into_iter().next(),
        _ => Some(QueryNode::Or(or_branches)),
    })
}

fn collapse_and(mut nodes: Vec<QueryNode>) -> QueryNode {
    if nodes.len() == 1 {
        nodes.pop().expect("len == 1")
    } else {
        QueryNode::And(nodes)
    }
}

fn convert_atom(
    item: &LexItem,
    is_negated: bool,
    filters: &mut Vec<SearchFilter>,
    free_text: &mut Vec<String>,
) -> CoreResult<Option<QueryNode>> {
    match item {
        LexItem::Negated(inner) => {
            let inner_node = convert_atom(inner, true, filters, free_text)?;
            Ok(inner_node.map(|n| QueryNode::Not(Box::new(n))))
        }
        LexItem::Phrase(phrase) => {
            let trimmed = phrase.trim();
            if trimmed.is_empty() {
                return Ok(None);
            }
            if !is_negated {
                free_text.push(trimmed.to_string());
            }
            Ok(Some(QueryNode::Phrase(trimmed.to_string())))
        }
        LexItem::Word(word) => {
            if let Some(filter) = try_parse_filter(word)? {
                if !is_negated {
                    filters.push(filter.clone());
                }
                Ok(Some(QueryNode::Filter(filter)))
            } else {
                if !is_negated {
                    free_text.push(word.clone());
                }
                Ok(Some(QueryNode::Term(word.clone())))
            }
        }
        LexItem::Or | LexItem::And => Ok(None),
    }
}

fn try_parse_filter(word: &str) -> CoreResult<Option<SearchFilter>> {
    let Some((raw_key, raw_val)) = word.split_once(':') else {
        return Ok(None);
    };
    if raw_val.is_empty() {
        return Ok(None);
    }
    let key = raw_key.to_ascii_lowercase();
    let filter = match key.as_str() {
        "from" => SearchFilter::From(raw_val.to_string()),
        "to" => SearchFilter::To(raw_val.to_string()),
        "subject" => SearchFilter::Subject(raw_val.to_string()),
        "account" => SearchFilter::Account(raw_val.to_string()),
        "folder" => SearchFilter::Folder(raw_val.to_string()),
        "has" => {
            let lower = raw_val.to_ascii_lowercase();
            if lower == "attachment" || lower == "attachments" || lower == "attachment=true" {
                SearchFilter::HasAttachment(true)
            } else if lower == "attachment=false" {
                SearchFilter::HasAttachment(false)
            } else {
                return Ok(None);
            }
        }
        "unread" => {
            let val = parse_bool(raw_val)?;
            SearchFilter::Unread(val)
        }
        "is" => match raw_val.to_ascii_lowercase().as_str() {
            "unread" => SearchFilter::Unread(true),
            "read" => SearchFilter::Unread(false),
            _ => return Ok(None),
        },
        "type" => {
            let cat = match raw_val.to_ascii_lowercase().as_str() {
                "otp" => MessageCategory::Otp,
                "bill" | "invoice" => MessageCategory::Bill,
                "logistics" | "shipment" => MessageCategory::Logistics,
                "newsletter" => MessageCategory::Newsletter,
                "notification" => MessageCategory::Notification,
                "normal" => MessageCategory::Normal,
                other => {
                    return Err(CoreError::Validation(format!(
                        "unsupported search type filter `{other}`"
                    )));
                }
            };
            SearchFilter::MessageType(cat)
        }
        "after" => SearchFilter::After(parse_date_bound(raw_val, false)?),
        "before" => SearchFilter::Before(parse_date_bound(raw_val, true)?),
        _ => return Ok(None),
    };
    Ok(Some(filter))
}

fn parse_bool(raw: &str) -> CoreResult<bool> {
    match raw.to_ascii_lowercase().as_str() {
        "true" | "1" | "yes" => Ok(true),
        "false" | "0" | "no" => Ok(false),
        other => Err(CoreError::Validation(format!(
            "invalid boolean value `{other}` in search filter"
        ))),
    }
}

fn parse_date_bound(raw: &str, end_of_day: bool) -> CoreResult<DateTime<Utc>> {
    if let Ok(dt) = DateTime::parse_from_rfc3339(raw) {
        return Ok(dt.with_timezone(&Utc));
    }
    if let Ok(date) = NaiveDate::parse_from_str(raw, "%Y-%m-%d") {
        let naive_dt = if end_of_day {
            date.and_hms_milli_opt(23, 59, 59, 999)
        } else {
            date.and_hms_milli_opt(0, 0, 0, 0)
        }
        .ok_or_else(|| CoreError::Validation(format!("invalid date `{raw}`")))?;
        return Ok(Utc.from_utc_datetime(&naive_dt));
    }
    Err(CoreError::Validation(format!(
        "invalid date `{raw}` (expected YYYY-MM-DD or RFC3339)"
    )))
}
