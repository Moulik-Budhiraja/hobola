//! Note bodies as people read them: `@S2` as the person's name and links to
//! other notes as their titles. Hand-written scanners, matching the app's
//! regular expressions, because they run over every note when the index is built.

/// `@S12` or `@U-3f2a` at `i`, as the handle's length after the `@`.
fn handle_at(b: &[u8], i: usize) -> Option<usize> {
    if b.get(i) != Some(&b'@') {
        return None;
    }
    match b.get(i + 1) {
        Some(b'S') => {
            let digits = b[i + 2..].iter().take_while(|c| c.is_ascii_digit()).count();
            (digits > 0).then_some(1 + digits)
        }
        Some(b'U') if b.get(i + 2) == Some(&b'-') => {
            let hex = b.get(i + 3..i + 7)?;
            hex.iter().all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(c)).then_some(6)
        }
        _ => None,
    }
}

/// Replaces every `@S2` and `@U-3f2a` with what `name` gives for the handle.
pub fn replace_handles(text: &str, mut name: impl FnMut(&str) -> String) -> String {
    let b = text.as_bytes();
    let mut out = String::with_capacity(text.len());
    let mut copied = 0;
    let mut i = 0;
    while let Some(offset) = memchr(b'@', &b[i..]) {
        i += offset;
        if let Some(len) = handle_at(b, i) {
            out.push_str(&text[copied..i]);
            out.push_str(&name(&text[i + 1..i + 1 + len]));
            i += 1 + len;
            copied = i;
        } else {
            i += 1;
        }
    }
    out.push_str(&text[copied..]);
    out
}

/// A note body on this Mac: `[[T42]]` as `"Title" (T42)`, then handles as names.
pub fn resolve_local(
    body: &str,
    title: impl Fn(i64) -> Option<String>,
    mut speaker: impl FnMut(&str) -> String,
) -> String {
    let b = body.as_bytes();
    let mut linked = String::with_capacity(body.len());
    let mut copied = 0;
    let mut i = 0;
    while let Some(offset) = find(&b[i..], b"[[T") {
        i += offset;
        let digits = b[i + 3..].iter().take_while(|c| c.is_ascii_digit()).count();
        let end = i + 3 + digits;
        if digits > 0 && b[end..].starts_with(b"]]") {
            if let Some((id, title)) = body[i + 3..end].parse::<i64>().ok().and_then(|id| Some((id, title(id)?))) {
                linked.push_str(&body[copied..i]);
                linked.push_str(&format!("\"{}\" (T{})", title, id));
                copied = end + 2;
            }
            i = end + 2;
        } else {
            i += 1;
        }
    }
    linked.push_str(&body[copied..]);
    trim(&replace_handles(&linked, |handle| speaker(handle))).to_string()
}

/// A workspace note's body: handles as its people's names, then
/// `[Title](/notes/<id>)` as `"Title"` with the linked note's ID.
pub fn resolve_shared(body: &str, mut person: impl FnMut(&str) -> String, link: impl Fn(&str) -> String) -> String {
    let named = replace_handles(body, |handle| person(handle));
    let b = named.as_bytes();
    let mut out = String::with_capacity(named.len());
    let mut copied = 0;
    let mut i = 0;
    while let Some(offset) = memchr(b'[', &b[i..]) {
        i += offset;
        let replaced = (|| {
            let close = i + 1 + memchr(b']', &b[i + 1..])?;
            let rest = &b[close + 1..];
            if !rest.starts_with(b"(/notes/") {
                return None;
            }
            let id_start = close + 1 + 8;
            let id_len = b[id_start..]
                .iter()
                .take_while(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(*c) || **c == b'-')
                .count();
            if id_len == 0 || b.get(id_start + id_len) != Some(&b')') {
                return None;
            }
            let label = &named[i + 1..close];
            let target = &named[id_start..id_start + id_len];
            Some((format!("\"{}\"{}", label, link(target)), id_start + id_len + 1))
        })();
        if let Some((text, next)) = replaced {
            out.push_str(&named[copied..i]);
            out.push_str(&text);
            i = next;
            copied = next;
        } else {
            i += 1;
        }
    }
    out.push_str(&named[copied..]);
    trim(&out).to_string()
}

/// A snippet on one line, without Markdown headings and bullets.
pub fn flatten(text: &str) -> String {
    let mut parts: Vec<&str> = Vec::new();
    for line in text.split(is_newline) {
        let line = line.trim_matches(is_space);
        let line = strip_marker(line);
        if !line.is_empty() {
            parts.push(line);
        }
    }
    parts.join(" / ")
}

/// `# `, `### ` or `- ` at the start, with the whitespace after it.
fn strip_marker(line: &str) -> &str {
    let marker = if line.starts_with('#') {
        line.bytes().take_while(|&c| c == b'#').count()
    } else if line.starts_with('-') {
        1
    } else {
        return line;
    };
    let rest = &line[marker..];
    let trimmed = rest.trim_start_matches(char::is_whitespace);
    if trimmed.len() == rest.len() {
        line
    } else {
        trimmed
    }
}

fn is_newline(c: char) -> bool {
    matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// Spaces and tabs, as `CharacterSet.whitespaces` has them.
fn is_space(c: char) -> bool {
    c == '\t' || (c.is_whitespace() && !is_newline(c))
}

pub fn trim(text: &str) -> &str {
    text.trim_matches(|c: char| c.is_whitespace())
}

/// The first `count` characters.
pub fn prefix(text: &str, count: usize) -> &str {
    match text.char_indices().nth(count) {
        Some((index, _)) => &text[..index],
        None => text,
    }
}

fn memchr(needle: u8, haystack: &[u8]) -> Option<usize> {
    haystack.iter().position(|&c| c == needle)
}

fn find(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|w| w == needle)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn local_bodies() {
        let body = "  ### Plan\n- @S2 and @U-3f2a talked about [[T4]] and [[T9]] with @S99x\n";
        let out = resolve_local(
            body,
            |id| (id == 4).then(|| "Deck".to_string()),
            |h| if h == "S2" { "Jeffrey".into() } else { "Unknown voice".into() },
        );
        assert_eq!(
            out,
            "### Plan\n- Jeffrey and Unknown voice talked about \"Deck\" (T4) and [[T9]] with Unknown voicex"
        );
    }

    #[test]
    fn shared_bodies() {
        let body = "See [Deck plan](/notes/ab-12) and [x](/notes/zz) with @S1.";
        let out = resolve_shared(
            body,
            |_| "Moulik".into(),
            |id| if id == "ab-12" { " (W-ab12)".into() } else { String::new() },
        );
        assert_eq!(out, "See \"Deck plan\" (W-ab12) and [x](/notes/zz) with Moulik.");
    }

    #[test]
    fn flattens() {
        assert_eq!(flatten("### Plan\n\n- one\n  -two\n#tag"), "Plan / one / -two / #tag");
    }
}
