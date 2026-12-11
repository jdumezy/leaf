//! The document outline: sectioning commands and beamer frames, as JSON for the editor.

use std::fmt::Write;

use super::*;
use crate::json;

pub(crate) fn outline(text: &[u16]) -> String {
    let mut out = String::from("[");
    let mut scanner = Scanner::new(text);
    let mut frames = Vec::new();
    let mut line_pos = 0;
    let mut line = 0;
    while let Some(control) = scanner.next_control() {
        let name = control.name(text);
        let (level, arg_pos) = if let Some(level) = control.section {
            (
                level,
                optional_groups(text, control.end, &[BRACKET], TITLE_LIMIT),
            )
        } else if let Some(env) = control
            .environment
            .filter(|env| eq(env.name(text), b"frame"))
        {
            if eq(name, b"end") {
                frames.pop();
                continue;
            }
            frames.push(false);
            (
                6,
                optional_groups(
                    text,
                    overlay_end(text, env.end),
                    &[BRACKET, BRACKET],
                    TITLE_LIMIT,
                ),
            )
        } else if eq(name, b"frametitle") && frames.last() == Some(&false) {
            (
                6,
                optional_groups(
                    text,
                    overlay_end(text, control.end),
                    &[BRACKET],
                    TITLE_LIMIT,
                ),
            )
        } else {
            continue;
        };
        let Some(title) = arg_pos.and_then(|pos| group(text, pos, OPEN, TITLE_LIMIT)) else {
            continue;
        };
        scanner.pos = title.end + 1;
        let title = argument_text(&text[title]);
        if level == 6 && title.trim().is_empty() {
            continue;
        }
        if level == 6
            && let Some(titled) = frames.last_mut()
        {
            *titled = true;
        }
        for (i, &c) in text[line_pos..control.start].iter().enumerate() {
            if c == LF || (c == CR && text.get(line_pos + i + 1) != Some(&LF)) {
                line += 1;
            }
        }
        line_pos = control.start;
        if out.len() > 1 {
            out.push(',');
        }
        let kind = SECTIONS.get(level).copied().unwrap_or("frame");
        let _ = write!(out, "{{\"level\":{level},\"kind\":\"{kind}\",\"title\":");
        json::string(&mut out, &title);
        let _ = write!(out, ",\"offset\":{},\"line\":{line}}}", control.start);
    }
    out.push(']');
    out
}
