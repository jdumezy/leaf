//! Macros the document defines (\newcommand, \def, \DeclareMathOperator, ...), as JSON.

use std::collections::BTreeMap;
use std::ops::Range;

use super::*;
use crate::json;

fn macro_name(text: &[u16], pos: usize) -> Option<(Range<usize>, usize)> {
    let pos = skip_trivia(text, pos);
    if text.get(pos) == Some(&OPEN) {
        let arg = group(text, pos, OPEN, TITLE_LIMIT)?;
        let start = skip_trivia(text, arg.start);
        if start >= arg.end || text.get(start) != Some(&BACKSLASH) {
            return None;
        }
        let end = control_end(text, start);
        (end > start + 1 && skip_trivia(text, end) == arg.end).then_some((start..end, arg.end + 1))
    } else if text.get(pos) == Some(&BACKSLASH) {
        let end = control_end(text, pos);
        (end > pos + 1).then_some((pos..end, end))
    } else {
        None
    }
}

enum MacroKind {
    Command,
    Provide,
    Operator { starred: bool },
}

struct MacroDefinition {
    key: Range<usize>,
    value: Range<usize>,
    kind: MacroKind,
    arity: u8,
}

fn macro_definition(text: &[u16], control: Control) -> Option<MacroDefinition> {
    let name = control.name(text);
    let define = eq(name, b"def");
    let operator = eq(name, b"DeclareMathOperator");
    let provide = eq(name, b"providecommand");
    if !define && !operator && !provide && !eq(name, b"newcommand") && !eq(name, b"renewcommand") {
        return None;
    }
    let starred = !define && text.get(control.end) == Some(&STAR);
    let (key, pos) = macro_name(text, control.end + usize::from(starred))?;
    let mut pos = skip_trivia(text, pos);
    let mut arity = 0;
    if define {
        for number in b'1'..=b'9' {
            if text.get(pos) != Some(&(b'#' as u16)) {
                break;
            }
            if text.get(pos + 1) != Some(&u16::from(number)) {
                return None;
            }
            pos = skip_trivia(text, pos + 2);
            arity += 1;
        }
    } else if !operator && text.get(pos) == Some(&BRACKET) {
        let count = group(text, pos, BRACKET, TITLE_LIMIT)?;
        pos = optional_groups(text, count.end + 1, &[BRACKET], TITLE_LIMIT)?;
        arity = argument_text(&text[count])
            .trim()
            .parse::<u8>()
            .ok()
            .filter(|&n| n <= 9)?;
    }
    let kind = if operator {
        MacroKind::Operator { starred }
    } else if provide {
        MacroKind::Provide
    } else {
        MacroKind::Command
    };
    Some(MacroDefinition {
        key,
        value: group(text, pos, OPEN, BODY_LIMIT)?,
        kind,
        arity,
    })
}

fn with_arity(value: String, arity: u8) -> String {
    if arity == 0 {
        return value;
    }
    let bytes = value.as_bytes();
    let mut used = [false; 10];
    let mut index = 0;
    while let Some(&next) = bytes.get(index) {
        if next == b'#'
            && let Some(&b) = bytes.get(index + 1)
        {
            if matches!(b, b'1'..=b'9') {
                used[usize::from(b - b'0')] = true;
            }
            index += 2;
        } else {
            index += 1;
        }
    }
    let missing = (1..=arity).filter(|&n| !used[usize::from(n)]);
    let mut missing = missing.peekable();
    if missing.peek().is_none() {
        return value;
    }
    // KaTeX infers string macro arity from contiguous #1, #2, ... markers.
    // Consume arguments TeX expects even when the replacement ignores them.
    let mut expansion = String::from(r"\@firstoftwo{}{");
    for n in missing {
        expansion.push('#');
        expansion.push(char::from(b'0' + n));
    }
    expansion.push('}');
    expansion.push_str(&value);
    expansion
}

pub(crate) fn macros(text: &[u16]) -> String {
    let mut definitions = BTreeMap::new();
    let mut scanner = Scanner::new(text);
    while let Some(control) = scanner.next_control() {
        if control
            .environment
            .is_some_and(|env| eq(env.name(text), b"document"))
            && eq(control.name(text), b"begin")
        {
            break;
        }
        if let Some(definition) = macro_definition(text, control) {
            scanner.pos = definition.value.end + 1;
            let key = String::from_utf16_lossy(&text[definition.key]);
            if matches!(definition.kind, MacroKind::Provide) && definitions.contains_key(&key) {
                continue;
            }
            let value = argument_text(&text[definition.value]);
            let value = match definition.kind {
                MacroKind::Operator { starred: true } => format!("\\operatorname*{{{value}}}"),
                MacroKind::Operator { starred: false } => format!("\\operatorname{{{value}}}"),
                _ => with_arity(value, definition.arity),
            };
            definitions.insert(key, value);
        }
    }
    let mut out = String::from("{");
    for (key, value) in definitions {
        if out.len() > 1 {
            out.push(',');
        }
        json::string(&mut out, &key);
        out.push(':');
        json::string(&mut out, &value);
    }
    out.push('}');
    out
}
