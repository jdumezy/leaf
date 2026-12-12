//! LaTeX source analysis for the editor, on UTF-16 text (the editor's native encoding):
//! a single-pass scanner (this file) that the syntax tokenizer and math lookup
//! (`tokens`), the document outline (`outline`) and the macro index (`macros`) build on.
//! Every pass is linear in the text, also on malformed input (unclosed groups, math
//! or environments), since it runs on every edit.

mod macros;
mod outline;
mod tokens;

pub(crate) use macros::macros;
pub(crate) use outline::outline;
#[cfg(test)]
pub(crate) use tokens::{cached_math_at, scan_math_at};
pub(crate) use tokens::{math_at, math_at_from, tokenize, tokenize_from};

use std::ops::Range;

const COMMAND: u8 = 1;
const COMMENT: u8 = 2;
const TODO: u8 = 3;
const MATH: u8 = 4;
const MATH_DELIM: u8 = 5;
const ENV_NAME: u8 = 6;
const BRACE: u8 = 7;
const SECTION: u8 = 8;
const VERBATIM: u8 = 9;

const BACKSLASH: u16 = b'\\' as u16;
const PERCENT: u16 = b'%' as u16;
const DOLLAR: u16 = b'$' as u16;
const OPEN: u16 = b'{' as u16;
const CLOSE: u16 = b'}' as u16;
const BRACKET: u16 = b'[' as u16;
const END_BRACKET: u16 = b']' as u16;
const STAR: u16 = b'*' as u16;
const CR: u16 = b'\r' as u16;
const LF: u16 = b'\n' as u16;

#[inline]
fn eq(wide: &[u16], ascii: &[u8]) -> bool {
    wide.len() == ascii.len() && wide.iter().zip(ascii).all(|(&x, &y)| x == u16::from(y))
}

/// A comment that starts with a tag as a whole word: TODO, FIX (also FIXME), COMMENT or AI.
/// Uppercase only, so `% AIM`, `% FIXED` and `% TODOs` stay plain comments. `content` starts
/// after the comment's `%`; further `%` and blanks before the tag are skipped (`%% TODO`).
fn is_tag(content: &[u16]) -> bool {
    let mut start = 0;
    while matches!(content.get(start), Some(&(PERCENT | 9 | 32))) {
        start += 1;
    }
    let content = &content[start..];
    let word = |tag: &[u8]| {
        content.get(..tag.len()).is_some_and(|s| eq(s, tag))
            && content
                .get(tag.len())
                .is_none_or(|&c| !(c < 128 && (c as u8).is_ascii_alphanumeric()))
    };
    word(b"TODO") || word(b"FIX") || word(b"FIXME") || word(b"COMMENT") || word(b"AI")
}

fn white(c: u16) -> bool {
    matches!(c, 9 | 10 | 12 | 13 | 32)
}

fn letter(c: u16) -> bool {
    matches!(c, 65..=90 | 97..=122 | 64)
}

fn scalar_len(text: &[u16], start: usize) -> usize {
    if matches!(text.get(start), Some(0xd800..=0xdbff))
        && matches!(text.get(start + 1), Some(0xdc00..=0xdfff))
    {
        2
    } else {
        1
    }
}

fn control_end(text: &[u16], start: usize) -> usize {
    let mut end = start + 1;
    if let Some(&next) = text.get(end) {
        if letter(next) {
            end += 1;
            while text.get(end).copied().is_some_and(letter) {
                end += 1;
            }
        } else {
            end += scalar_len(text, end);
        }
    }
    end
}

fn comment_end(text: &[u16], mut pos: usize) -> usize {
    while text.get(pos).is_some_and(|c| !matches!(*c, CR | LF)) {
        pos += 1;
    }
    pos
}

/// Lookup table of the ASCII characters that a scanning loop must stop at.
const fn stops(chars: &[u8]) -> [bool; 128] {
    let mut table = [false; 128];
    let mut i = 0;
    while i < chars.len() {
        table[chars[i] as usize] = true;
        i += 1;
    }
    table
}

const TEXT_STOPS: [bool; 128] = stops(b"\\%{}[]$");
const MATH_STOPS: [bool; 128] = stops(b"\\%$\r\n");
const GROUP_STOPS: [bool; 128] = stops(b"\\%{}[]\r\n");

/// First position at or after `pos` holding a character of `table`, or the end.
#[inline]
fn find_stop(text: &[u16], pos: usize, table: &[bool; 128]) -> usize {
    match text.get(pos..) {
        Some(rest) => {
            pos + rest
                .iter()
                .position(|&c| c < 128 && table[usize::from(c)])
                .unwrap_or(rest.len())
        }
        None => text.len(),
    }
}

/// Whether the line break at `pos` ends a paragraph: the next line is blank.
/// TeX ends math mode (with an error) and every non-long argument there, so
/// unclosed math or titles stop at the paragraph instead of running to the end.
fn paragraph_break(text: &[u16], pos: usize) -> bool {
    let mut next = pos + 1;
    if text[pos] == CR && text.get(next) == Some(&LF) {
        next += 1;
    }
    while matches!(text.get(next), Some(9 | 32)) {
        next += 1;
    }
    matches!(text.get(next), Some(&(CR | LF)))
}

fn skip_space(text: &[u16], mut pos: usize) -> usize {
    while text.get(pos).copied().is_some_and(white) {
        pos += 1;
    }
    pos
}

fn skip_trivia(text: &[u16], mut pos: usize) -> usize {
    loop {
        pos = skip_space(text, pos);
        if text.get(pos) != Some(&PERCENT) {
            return pos;
        }
        pos = comment_end(text, pos + 1);
    }
}

#[derive(Clone, Copy)]
struct Environment {
    name_start: usize,
    name_end: usize,
    end: usize,
}

impl Environment {
    fn name(self, text: &[u16]) -> &[u16] {
        &text[self.name_start..self.name_end]
    }
}

fn environment(text: &[u16], command_end: usize) -> Option<Environment> {
    let open = skip_space(text, command_end);
    if text.get(open) != Some(&OPEN) {
        return None;
    }
    let name_start = open + 1;
    let mut name_end = name_start;
    while text
        .get(name_end)
        .is_some_and(|&c| !white(c) && !matches!(c, OPEN | CLOSE | BACKSLASH | PERCENT))
    {
        name_end += 1;
    }
    if name_end != name_start && text.get(name_end) == Some(&CLOSE) {
        Some(Environment {
            name_start,
            name_end,
            end: name_end + 1,
        })
    } else {
        None
    }
}

#[derive(Clone, Copy)]
enum MathEnd {
    Dollar,
    DoubleDollar,
    Parenthesis,
    Bracket,
    Environment(Environment),
}

#[derive(Clone, Copy)]
struct Math {
    start: usize,
    end: MathEnd,
    display: bool,
}

impl Math {
    fn new(start: usize, end: MathEnd, display: bool) -> Self {
        Self {
            start,
            end,
            display,
        }
    }

    fn delimiter_end(self, text: &[u16], pos: usize) -> Option<usize> {
        let c = text[pos];
        let next = |byte| text.get(pos + 1) == Some(&u16::from(byte));
        match self.end {
            MathEnd::Dollar if c == DOLLAR => Some(pos + 1),
            MathEnd::DoubleDollar if c == DOLLAR && next(b'$') => Some(pos + 2),
            MathEnd::Parenthesis if c == BACKSLASH && next(b')') => Some(pos + 2),
            MathEnd::Bracket if c == BACKSLASH && next(b']') => Some(pos + 2),
            MathEnd::Environment(open) if c == BACKSLASH => {
                let end = end_environment(text, pos)?;
                (end.name(text) == open.name(text)).then_some(end.end)
            }
            _ => None,
        }
    }
}

fn end_environment(text: &[u16], start: usize) -> Option<Environment> {
    let command_end = start + 4;
    if !text
        .get(start + 1..command_end)
        .is_some_and(|s| eq(s, b"end"))
    {
        return None;
    }
    environment(text, command_end)
}

fn math_environment(name: &[u16]) -> Option<bool> {
    let name = name.strip_suffix(&[STAR]).unwrap_or(name);
    if eq(name, b"math") {
        return Some(false);
    }
    [
        b"equation".as_slice(),
        b"align",
        b"alignat",
        b"gather",
        b"multline",
        b"flalign",
        b"eqnarray",
        b"displaymath",
    ]
    .iter()
    .any(|candidate| eq(name, candidate))
    .then_some(true)
}

fn verbatim_environment(name: &[u16]) -> bool {
    [
        b"verbatim".as_slice(),
        b"verbatim*",
        b"Verbatim",
        b"Verbatim*",
        b"lstlisting",
        b"minted",
        b"comment",
    ]
    .iter()
    .any(|candidate| eq(name, candidate))
}

fn inline_verbatim(text: &[u16], end: usize) -> Option<(Range<usize>, usize)> {
    if text.get(end).copied().is_none_or(white) {
        return None;
    }
    let start = end + scalar_len(text, end);
    let delimiter = &text[end..start];
    let mut pos = start;
    while let Some(&c) = text.get(pos) {
        if matches!(c, CR | LF) {
            break;
        }
        if c == delimiter[0] && text[pos..].starts_with(delimiter) {
            return Some((start..pos, pos + delimiter.len()));
        }
        pos += 1;
    }
    Some((start..pos, pos))
}

/// Commands whose first braced argument is read verbatim (`%`, `#`, `$` are literal there).
fn verbatim_argument_command(name: &[u16]) -> bool {
    eq(name, b"url") || eq(name, b"path") || eq(name, b"href")
}

/// The verbatim first argument of `\url`-like commands: the position of its `{`, the end of its
/// content and the position after the argument. Braces nest; an unclosed argument stops at the
/// end of the line.
fn verbatim_argument(text: &[u16], name_end: usize) -> Option<(usize, usize, usize)> {
    let mut open = name_end;
    while matches!(text.get(open), Some(9 | 32)) {
        open += 1;
    }
    if text.get(open) != Some(&OPEN) {
        return None;
    }
    let mut depth = 0usize;
    let mut pos = open + 1;
    while let Some(&c) = text.get(pos) {
        match c {
            CR | LF => break,
            OPEN => depth += 1,
            CLOSE if depth == 0 => return Some((open, pos, pos + 1)),
            CLOSE => depth -= 1,
            _ => {}
        }
        pos += 1;
    }
    Some((open, pos, pos))
}

fn argument_control_end(text: &[u16], pos: usize) -> usize {
    let end = control_end(text, pos);
    if verbatim_argument_command(&text[pos + 1..end])
        && let Some((_, _, after)) = verbatim_argument(text, end)
    {
        return after;
    }
    if eq(&text[pos + 1..end], b"verb") {
        let delimiter = end + usize::from(text.get(end) == Some(&STAR));
        if let Some((_, end)) = inline_verbatim(text, delimiter) {
            return end;
        }
    }
    end
}

const SECTIONS: [&str; 6] = [
    "part",
    "chapter",
    "section",
    "subsection",
    "subsubsection",
    "paragraph",
];

fn section(name: &[u16]) -> Option<usize> {
    match name {
        [112, ..] if eq(name, b"part") => Some(0),
        [99, ..] if eq(name, b"chapter") => Some(1),
        [115, ..] if eq(name, b"section") => Some(2),
        [115, ..] if eq(name, b"subsection") => Some(3),
        [115, ..] if eq(name, b"subsubsection") => Some(4),
        [112, ..] if eq(name, b"paragraph") => Some(5),
        _ => None,
    }
}

struct Control {
    start: usize,
    name_end: usize,
    end: usize,
    section: Option<usize>,
    environment: Option<Environment>,
}

impl Control {
    fn name<'a>(&self, text: &'a [u16]) -> &'a [u16] {
        &text[self.start + 1..self.name_end]
    }
}

enum Event {
    Control(Control),
    Token(Range<usize>, u8),
    MathClose(Range<usize>, Math),
}

struct Scanner<'a> {
    text: &'a [u16],
    pos: usize,
    math: Option<Math>,
    verbatim_env: Option<Environment>,
    verbatim_inline: Option<(Range<usize>, usize)>,
    /// The `{` of a verbatim argument (`\url{`) and the end of its content.
    verbatim_argument: Option<(usize, usize)>,
}

impl<'a> Scanner<'a> {
    fn new(text: &'a [u16]) -> Self {
        Self {
            text,
            pos: 0,
            math: None,
            verbatim_env: None,
            verbatim_inline: None,
            verbatim_argument: None,
        }
    }

    /// A scanner that starts at `pos` with no state: equivalent to a scan from the start only
    /// where that scan was neutral at `pos` (see `is_neutral`).
    fn at(text: &'a [u16], pos: usize) -> Self {
        Self {
            pos: pos.min(text.len()),
            ..Self::new(text)
        }
    }

    /// No open math, no pending verbatim: what comes next depends only on the text from `pos`.
    fn is_neutral(&self) -> bool {
        self.math.is_none()
            && self.verbatim_env.is_none()
            && self.verbatim_inline.is_none()
            && self.verbatim_argument.is_none()
    }

    fn token(&mut self, end: usize, kind: u8) -> Event {
        let start = self.pos;
        self.pos = end;
        Event::Token(start..end, kind)
    }

    fn open_math(&mut self, end: usize, delimiter: MathEnd, display: bool) -> Event {
        self.math = Some(Math::new(end, delimiter, display));
        self.token(end, MATH_DELIM)
    }

    fn comment(&mut self) -> Event {
        let start = self.pos + 1;
        let end = comment_end(self.text, start);
        let mut title = start;
        while matches!(self.text.get(title), Some(9 | 32)) {
            title += 1;
        }
        let content = &self.text[title..end];
        self.token(end, if is_tag(content) { TODO } else { COMMENT })
    }

    fn math_event(&mut self, math: Math) -> Event {
        let mut pos = find_stop(self.text, self.pos, &MATH_STOPS);
        while let Some(&c) = self.text.get(pos) {
            if c == PERCENT {
                if pos != self.pos {
                    return self.token(pos, MATH);
                }
                return self.comment();
            }
            if matches!(c, CR | LF) {
                if paragraph_break(self.text, pos) {
                    if pos != self.pos {
                        return self.token(pos, MATH);
                    }
                    // Unclosed: the region ends here, without a delimiter.
                    self.math = None;
                    return Event::MathClose(pos..pos, math);
                }
            } else if let Some(end) = math.delimiter_end(self.text, pos) {
                if pos != self.pos {
                    return self.token(pos, MATH);
                }
                self.math = None;
                self.pos = end;
                return Event::MathClose(pos..end, math);
            } else if c == BACKSLASH {
                pos = find_stop(self.text, control_end(self.text, pos), &MATH_STOPS);
                continue;
            }
            pos = find_stop(self.text, pos + 1, &MATH_STOPS);
        }
        self.token(pos, MATH)
    }

    fn next_control(&mut self) -> Option<Control> {
        for event in self.by_ref() {
            if let Event::Control(control) = event {
                return Some(control);
            }
        }
        None
    }
}

impl Iterator for Scanner<'_> {
    type Item = Event;

    fn next(&mut self) -> Option<Event> {
        let text = self.text;
        if let Some((open, content_end)) = self.verbatim_argument.take() {
            self.verbatim_inline = Some((open + 1..content_end, content_end));
            self.pos = open + 1;
            return Some(Event::Token(open..open + 1, BRACE));
        }
        if let Some((range, end)) = self.verbatim_inline.take() {
            self.pos = end;
            if !range.is_empty() {
                return Some(Event::Token(range, VERBATIM));
            }
        }
        if let Some(open) = self.verbatim_env.take() {
            let start = self.pos;
            let mut end = start;
            while let Some(&c) = text.get(end) {
                if c == BACKSLASH
                    && end_environment(text, end)
                        .is_some_and(|env| env.name(text) == open.name(text))
                {
                    break;
                }
                end += 1;
            }
            if end != start {
                return Some(self.token(end, VERBATIM));
            }
        }
        if let Some(math) = self.math {
            return (self.pos < text.len()).then(|| self.math_event(math));
        }
        while let Some(&c) = text.get(self.pos) {
            let start = self.pos;
            match c {
                PERCENT => return Some(self.comment()),
                OPEN | CLOSE | BRACKET | END_BRACKET => return Some(self.token(start + 1, BRACE)),
                DOLLAR => {
                    let display = text.get(start + 1) == Some(&DOLLAR);
                    let delimiter = if display {
                        MathEnd::DoubleDollar
                    } else {
                        MathEnd::Dollar
                    };
                    return Some(self.open_math(
                        start + 1 + usize::from(display),
                        delimiter,
                        display,
                    ));
                }
                BACKSLASH => {
                    match text.get(start + 1) {
                        Some(40) => {
                            return Some(self.open_math(start + 2, MathEnd::Parenthesis, false));
                        }
                        Some(&BRACKET) => {
                            return Some(self.open_math(start + 2, MathEnd::Bracket, true));
                        }
                        Some(41) | Some(&END_BRACKET) => {
                            return Some(self.token(start + 2, MATH_DELIM));
                        }
                        _ => {}
                    }
                    let name_end = control_end(text, start);
                    let name = &text[start + 1..name_end];
                    let section = section(name);
                    let mut end = name_end;
                    let mut env = None;
                    if section.is_some() || eq(name, b"verb") {
                        end += usize::from(text.get(end) == Some(&STAR));
                        if section.is_none() {
                            self.verbatim_inline = inline_verbatim(text, end);
                        }
                    } else if verbatim_argument_command(name) {
                        if let Some((open, content_end, _)) = verbatim_argument(text, end) {
                            self.verbatim_argument = Some((open, content_end));
                        }
                    } else if eq(name, b"begin") || eq(name, b"end") {
                        env = environment(text, name_end);
                        if let Some(env) = env {
                            end = env.end;
                            let begin = eq(name, b"begin");
                            if let Some(display) = math_environment(env.name(text)) {
                                if begin {
                                    return Some(self.open_math(
                                        end,
                                        MathEnd::Environment(env),
                                        display,
                                    ));
                                }
                                return Some(self.token(end, MATH_DELIM));
                            }
                            if begin && verbatim_environment(env.name(text)) {
                                self.verbatim_env = Some(env);
                            }
                        }
                    }
                    self.pos = end;
                    return Some(Event::Control(Control {
                        start,
                        name_end,
                        end,
                        section,
                        environment: env,
                    }));
                }
                _ => self.pos = find_stop(text, start + 1, &TEXT_STOPS),
            }
        }
        None
    }
}

// Arguments of commands (outline and macros) --------------------------------------------------

/// Titles and options of sectioning commands and frames are short: bounding
/// their scan keeps the outline linear even with many unclosed braces in one
/// paragraph (each would otherwise rescan the rest of it).
const TITLE_LIMIT: usize = 4096;
/// Macro bodies can be long, but not unbounded.
const BODY_LIMIT: usize = 1 << 16;

/// The argument delimited by `open` at `pos`, if it closes within `limit`
/// code units and before the end of the paragraph.
fn group(text: &[u16], pos: usize, open: u16, limit: usize) -> Option<Range<usize>> {
    if text.get(pos) != Some(&open) {
        return None;
    }
    let text = &text[..text.len().min(pos.saturating_add(limit))];
    let mut braces = usize::from(open == OPEN);
    let mut brackets = usize::from(open == BRACKET);
    let start = pos + 1;
    let mut pos = start;
    // An argument never spans a paragraph: stopping there keeps one unclosed
    // brace from making every later title rescan the rest of the document.
    while let Some(&c) = text.get(pos) {
        match c {
            BACKSLASH => {
                pos = argument_control_end(text, pos);
                continue;
            }
            PERCENT => {
                pos = comment_end(text, pos + 1);
                continue;
            }
            CR | LF if paragraph_break(text, pos) => return None,
            OPEN => braces += 1,
            CLOSE if braces > 0 => {
                braces -= 1;
                if braces == 0 && open == OPEN {
                    return Some(start..pos);
                }
            }
            BRACKET if braces == 0 => brackets += 1,
            END_BRACKET if braces == 0 => {
                brackets -= 1;
                if brackets == 0 {
                    return Some(start..pos);
                }
            }
            _ => {}
        }
        pos = find_stop(text, pos + 1, &GROUP_STOPS);
    }
    None
}

fn optional_groups(
    text: &[u16],
    mut pos: usize,
    delimiters: &[u16],
    limit: usize,
) -> Option<usize> {
    for &open in delimiters {
        pos = skip_trivia(text, pos);
        if text.get(pos) == Some(&open) {
            pos = group(text, pos, open, limit)?.end + 1;
        }
    }
    Some(skip_trivia(text, pos))
}

/// After a beamer overlay specification (`<1->`, `<presentation>`) at `pos`, if there is one
/// on the same line; otherwise `pos`.
fn overlay_end(text: &[u16], pos: usize) -> usize {
    let open = skip_trivia(text, pos);
    if text.get(open) != Some(&(b'<' as u16)) {
        return pos;
    }
    let mut end = open + 1;
    while let Some(&c) = text.get(end) {
        match c {
            CR | LF | OPEN | CLOSE => return pos,
            _ if c == b'>' as u16 => return end + 1,
            _ => end += 1,
        }
    }
    pos
}

fn argument_text(text: &[u16]) -> String {
    if !text.contains(&PERCENT) {
        return String::from_utf16_lossy(text);
    }
    let mut clean = Vec::new();
    let mut pos = 0;
    let mut start = 0;
    while let Some(&c) = text.get(pos) {
        match c {
            BACKSLASH => pos = argument_control_end(text, pos),
            PERCENT => {
                clean.extend_from_slice(&text[start..pos]);
                pos = skip_trivia(text, comment_end(text, pos + 1));
                start = pos;
            }
            _ => pos += 1,
        }
    }
    clean.extend_from_slice(&text[start..]);
    String::from_utf16_lossy(&clean)
}
