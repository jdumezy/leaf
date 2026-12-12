mod bib;
mod json;
mod latex;

pub use bib::LeafBibIndex;

use std::borrow::Cow;
use std::ffi::{CStr, CString, c_char, c_int};
use std::{mem, ptr, slice};

#[repr(C)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct LeafToken {
    pub start: u32,
    pub len: u32,
    pub kind: u8,
}

// C callers supply initialized, live input buffers and valid output storage
// for the duration of a call. Null pointers and unrepresentable ranges are
// treated as absent buffers. The ABI cannot validate arbitrary foreign memory.
unsafe fn buffer<'a, T>(data: *const T, len: usize) -> Option<&'a [T]> {
    if len == 0 {
        Some(&[])
    } else if data.is_null()
        || !data.is_aligned()
        || len > isize::MAX as usize / mem::size_of::<T>()
    {
        None
    } else {
        Some(unsafe { slice::from_raw_parts(data, len) })
    }
}

unsafe fn utf16<'a>(data: *const u16, len: usize) -> &'a [u16] {
    if len > u32::MAX as usize {
        return &[];
    }
    unsafe { buffer(data, len) }.unwrap_or(&[])
}

unsafe fn c_string<'a>(data: *const c_char) -> Option<Cow<'a, str>> {
    if data.is_null() {
        None
    } else {
        Some(unsafe { CStr::from_ptr(data) }.to_string_lossy())
    }
}

fn owned_string(s: String) -> *mut c_char {
    // JSON has already escaped NUL. Raw bibliography source may contain one
    // in malformed input, which cannot be represented in a C string.
    match CString::new(s) {
        Ok(result) => result.into_raw(),
        Err(err) => {
            let mut bytes = err.into_vec();
            bytes.retain(|&b| b != 0);
            CString::new(bytes).map_or(ptr::null_mut(), CString::into_raw)
        }
    }
}

/// # Safety
/// `text` and `out` must designate valid buffers of the indicated lengths when present.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn leaf_tokenize(
    text: *const u16,
    len: usize,
    out: *mut LeafToken,
    cap: usize,
) -> usize {
    let text = unsafe { utf16(text, len) };
    let cap = if out.is_null() || !out.is_aligned() {
        0
    } else {
        cap.min(isize::MAX as usize / mem::size_of::<LeafToken>())
    };
    let mut count = 0;
    latex::tokenize(text, |token| {
        if count < cap {
            unsafe { out.add(count).write(token) };
        }
        count += 1;
    });
    count
}

/// Counts from `leaf_tokenize_from`: totals (may exceed the capacities) and where it stopped.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct LeafTokenizeResult {
    pub tokens: usize,
    pub checkpoints: usize,
    pub end: usize,
}

/// # Safety
/// `text` and `stops` must designate valid buffers of the indicated lengths when present; `out`
/// and `checkpoints` must be writable for their capacities, and `result` writable, when non-null.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn leaf_tokenize_from(
    text: *const u16,
    len: usize,
    start: usize,
    min_end: usize,
    stops: *const u32,
    stop_count: usize,
    spacing: usize,
    out: *mut LeafToken,
    cap: usize,
    checkpoints: *mut u32,
    checkpoint_cap: usize,
    result: *mut LeafTokenizeResult,
) {
    let text = unsafe { utf16(text, len) };
    let stops = unsafe { buffer(stops, stop_count) }.unwrap_or(&[]);
    let cap = if out.is_null() || !out.is_aligned() {
        0
    } else {
        cap.min(isize::MAX as usize / mem::size_of::<LeafToken>())
    };
    let checkpoint_cap = if checkpoints.is_null() || !checkpoints.is_aligned() {
        0
    } else {
        checkpoint_cap.min(isize::MAX as usize / mem::size_of::<u32>())
    };
    let (mut count, mut marks) = (0, 0);
    let end = latex::tokenize_from(
        text,
        start.min(text.len()),
        min_end,
        stops,
        spacing,
        |token| {
            if count < cap {
                unsafe { out.add(count).write(token) };
            }
            count += 1;
        },
        |position| {
            if marks < checkpoint_cap {
                unsafe { checkpoints.add(marks).write(position) };
            }
            marks += 1;
        },
    );
    if !result.is_null() && result.is_aligned() {
        unsafe {
            result.write(LeafTokenizeResult {
                tokens: count,
                checkpoints: marks,
                end,
            })
        };
    }
}

/// # Safety
/// `text` must designate a valid UTF-16 buffer when present. Each non-null output must be writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn leaf_math_region_from(
    text: *const u16,
    len: usize,
    start: usize,
    offset: usize,
    content_start: *mut u32,
    content_len: *mut u32,
    is_display: *mut c_int,
) -> c_int {
    let text = unsafe { utf16(text, len) };
    let Some((range, display)) = latex::math_at_from(text, start, offset) else {
        return 0;
    };
    if !content_start.is_null() && content_start.is_aligned() {
        unsafe { content_start.write(range.start as u32) };
    }
    if !content_len.is_null() && content_len.is_aligned() {
        unsafe { content_len.write(range.len() as u32) };
    }
    if !is_display.is_null() && is_display.is_aligned() {
        unsafe { is_display.write(c_int::from(display)) };
    }
    1
}

/// # Safety
/// `text` must designate a valid UTF-16 buffer when present. Each non-null output must be writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn leaf_math_region_at(
    text: *const u16,
    len: usize,
    offset: usize,
    content_start: *mut u32,
    content_len: *mut u32,
    is_display: *mut c_int,
) -> c_int {
    let text = unsafe { utf16(text, len) };
    let Some((range, display)) = latex::math_at(text, offset) else {
        return 0;
    };
    if !content_start.is_null() && content_start.is_aligned() {
        unsafe { content_start.write(range.start as u32) };
    }
    if !content_len.is_null() && content_len.is_aligned() {
        unsafe { content_len.write(range.len() as u32) };
    }
    if !is_display.is_null() && is_display.is_aligned() {
        unsafe { is_display.write(c_int::from(display)) };
    }
    1
}

/// # Safety
/// `text` must designate a valid UTF-16 buffer when present.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn leaf_outline_json(text: *const u16, len: usize) -> *mut c_char {
    owned_string(latex::outline(unsafe { utf16(text, len) }))
}

/// # Safety
/// `text` must designate a valid UTF-16 buffer when present.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn leaf_macros_json(text: *const u16, len: usize) -> *mut c_char {
    owned_string(latex::macros(unsafe { utf16(text, len) }))
}

#[unsafe(no_mangle)]
pub extern "C" fn leaf_bib_new() -> *mut LeafBibIndex {
    Box::into_raw(Box::new(LeafBibIndex::new()))
}

/// # Safety
/// Pass null or an index returned by `leaf_bib_new` that has no other active users.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn leaf_bib_free(index: *mut LeafBibIndex) {
    if !index.is_null() {
        drop(unsafe { Box::from_raw(index) });
    }
}

/// # Safety
/// `index`, `path` and `contents` must be valid for reads when present.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn leaf_bib_set_file(
    index: *mut LeafBibIndex,
    path: *const c_char,
    contents: *const u8,
    len: usize,
) {
    if let (Some(index), Some(path), Some(contents)) =
        unsafe { (index.as_ref(), c_string(path), buffer(contents, len)) }
    {
        index.set_file(path.into_owned(), contents);
    }
}

/// Load directly into the allocation kept by the parser. A failed read leaves the index intact.
/// # Safety
/// `index` and the NUL-terminated UTF-8 `path` must be valid when present.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn leaf_bib_load_file(index: *mut LeafBibIndex, path: *const c_char) {
    if let (Some(index), Some(path)) = unsafe { (index.as_ref(), c_string(path)) } {
        index.load_file(path.into_owned());
    }
}

/// # Safety
/// `index` and `path` must be valid for reads when present.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn leaf_bib_remove_file(index: *mut LeafBibIndex, path: *const c_char) {
    if let (Some(index), Some(path)) = unsafe { (index.as_ref(), c_string(path)) } {
        index.remove_file(&path);
    }
}

/// # Safety
/// `index` must be valid for reads when present.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn leaf_bib_count(index: *const LeafBibIndex) -> usize {
    unsafe { index.as_ref() }.map_or(0, LeafBibIndex::count)
}

/// # Safety
/// `index` and `query` must be valid for reads when present.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn leaf_bib_search_json(
    index: *const LeafBibIndex,
    query: *const c_char,
    limit: u32,
) -> *mut c_char {
    let result = if let (Some(index), Some(query)) = unsafe { (index.as_ref(), c_string(query)) } {
        index.search(&query, limit)
    } else {
        "[]".into()
    };
    owned_string(result)
}

/// # Safety
/// `index` and `key` must be valid for reads when present.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn leaf_bib_entry_source(
    index: *const LeafBibIndex,
    key: *const c_char,
) -> *mut c_char {
    if let (Some(index), Some(key)) = unsafe { (index.as_ref(), c_string(key)) } {
        index
            .entry_source(&key)
            .map_or(ptr::null_mut(), owned_string)
    } else {
        ptr::null_mut()
    }
}

/// # Safety
/// Pass null or a string returned by this library that has not already been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn leaf_free_string(s: *mut c_char) {
    if !s.is_null() {
        drop(unsafe { CString::from_raw(s) });
    }
}

#[cfg(test)]
mod tests;

#[cfg(test)]
mod fuzz_tests;
