//! Syntax tokens for highlighting, and the math region at an offset.

use std::ops::Range;
use std::sync::Mutex;

use super::*;
use crate::LeafToken;

/// Math regions found by the last `tokenize` call, with a copy of its text.
/// The editor tokenizes on every edit and asks for the math region on every
/// caret move, mostly with the same text: comparing the text (a memcmp) is
/// several times cheaper than scanning it again.
struct MathCache {
    text: Vec<u16>,
    /// Sorted and disjoint: content start, content end, display.
    regions: Vec<(u32, u32, bool)>,
}

static MATH_CACHE: Mutex<MathCache> = Mutex::new(MathCache {
    text: Vec::new(),
    regions: Vec::new(),
});

pub(crate) fn tokenize(text: &[u16], mut emit: impl FnMut(LeafToken)) {
    let mut token = |start, end, kind| {
        emit(LeafToken {
            start: start as u32,
            len: (end - start) as u32,
            kind,
        });
    };
    let mut regions = Vec::new();
    let mut scanner = Scanner::new(text);
    for event in scanner.by_ref() {
        match event {
            Event::Token(range, kind) => token(range.start, range.end, kind),
            Event::MathClose(range, math) => {
                regions.push((math.start as u32, range.start as u32, math.display));
                if !range.is_empty() {
                    token(range.start, range.end, MATH_DELIM);
                }
            }
            Event::Control(control) => {
                let kind = if control.section.is_some() {
                    SECTION
                } else {
                    COMMAND
                };
                if let Some(env) = control.environment {
                    token(control.start, control.name_end, kind);
                    token(env.name_start - 1, env.name_start, BRACE);
                    token(env.name_start, env.name_end, ENV_NAME);
                    token(env.name_end, env.end, BRACE);
                } else {
                    token(control.start, control.end, kind);
                }
            }
        }
    }
    if let Some(math) = scanner.math {
        regions.push((math.start as u32, text.len() as u32, math.display));
    }
    // Never wait: a concurrent caller only loses the cache.
    if let Ok(mut cache) = MATH_CACHE.try_lock() {
        cache.text.clear();
        cache.text.extend_from_slice(text);
        cache.regions = regions;
    }
}

/// Tokenizes from `start`, a checkpoint of an earlier scan of the same text before `start`
/// (or 0), and reports checkpoints: positions after an event where the scanner holds no state,
/// at least `spacing` apart. A scan restarted at a checkpoint gives exactly the events a full
/// scan gives after it. Stops at the first checkpoint at or after `min_end` that is in `stops`
/// (sorted): there the text ahead and the state are those of the earlier scan, so its tokens
/// from there on still hold. Returns where it stopped (the text length if it never synced).
pub(crate) fn tokenize_from(
    text: &[u16],
    start: usize,
    min_end: usize,
    stops: &[u32],
    spacing: usize,
    mut emit: impl FnMut(LeafToken),
    mut checkpoint: impl FnMut(u32),
) -> usize {
    let mut token = |start: usize, end: usize, kind| {
        emit(LeafToken {
            start: start as u32,
            len: (end - start) as u32,
            kind,
        });
    };
    let mut scanner = Scanner::at(text, start);
    let mut last = scanner.pos;
    while let Some(event) = scanner.next() {
        match event {
            Event::Token(range, kind) => token(range.start, range.end, kind),
            Event::MathClose(range, _) => {
                if !range.is_empty() {
                    token(range.start, range.end, MATH_DELIM);
                }
            }
            Event::Control(control) => {
                let kind = if control.section.is_some() {
                    SECTION
                } else {
                    COMMAND
                };
                if let Some(env) = control.environment {
                    token(control.start, control.name_end, kind);
                    token(env.name_start - 1, env.name_start, BRACE);
                    token(env.name_start, env.name_end, ENV_NAME);
                    token(env.name_end, env.end, BRACE);
                } else {
                    token(control.start, control.end, kind);
                }
            }
        }
        if scanner.is_neutral() {
            let pos = scanner.pos;
            if pos >= min_end && u32::try_from(pos).is_ok_and(|p| stops.binary_search(&p).is_ok()) {
                return pos;
            }
            if pos >= last + spacing.max(1) {
                checkpoint(pos as u32);
                last = pos;
            }
        }
    }
    text.len()
}

/// The math region containing `offset`, scanning from `start`: 0 or a checkpoint before `offset`
/// (strictly: a caret at the end of a math run counts as inside it).
pub(crate) fn math_at_from(text: &[u16], start: usize, offset: usize) -> Option<(Range<usize>, bool)> {
    if offset > text.len() || start > offset {
        return None;
    }
    let mut scanner = Scanner::at(text, start);
    while let Some(event) = scanner.next() {
        if let Event::MathClose(delimiter, math) = event
            && (math.start..=delimiter.start).contains(&offset)
        {
            return Some((math.start..delimiter.start, math.display));
        }
        if scanner.pos > offset && scanner.math.is_none_or(|math| math.start > offset) {
            return None;
        }
    }
    scanner
        .math
        .filter(|math| math.start <= offset)
        .map(|math| (math.start..text.len(), math.display))
}

pub(crate) fn cached_math_at(text: &[u16], offset: usize) -> Option<Option<(Range<usize>, bool)>> {
    let cache = MATH_CACHE.try_lock().ok()?;
    if cache.text.as_slice() != text {
        return None;
    }
    let i = cache
        .regions
        .partition_point(|&(_, end, _)| (end as usize) < offset);
    Some(
        cache
            .regions
            .get(i)
            .filter(|&&(start, _, _)| start as usize <= offset)
            .map(|&(start, end, display)| (start as usize..end as usize, display)),
    )
}

pub(crate) fn math_at(text: &[u16], offset: usize) -> Option<(Range<usize>, bool)> {
    if offset > text.len() {
        return None;
    }
    if let Some(found) = cached_math_at(text, offset) {
        return found;
    }
    scan_math_at(text, offset)
}

pub(crate) fn scan_math_at(text: &[u16], offset: usize) -> Option<(Range<usize>, bool)> {
    let mut scanner = Scanner::new(text);
    while let Some(event) = scanner.next() {
        if let Event::MathClose(delimiter, math) = event
            && (math.start..=delimiter.start).contains(&offset)
        {
            return Some((math.start..delimiter.start, math.display));
        }
        if scanner.pos > offset && scanner.math.is_none_or(|math| math.start > offset) {
            return None;
        }
    }
    scanner
        .math
        .filter(|math| math.start <= offset)
        .map(|math| (math.start..text.len(), math.display))
}
