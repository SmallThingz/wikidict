//! Private declarations from renderer/src/ffi/dict.h. Link the
//! target's official native reader library; never build a second storage implementation.
use std::ffi::{c_char, c_int, c_void};

pub(super) type Handle = c_void;
pub(super) const ABI: u32 = 10;
pub(super) const OK: c_int = 0;
pub(super) const NOT_FOUND: c_int = 1;

#[repr(C)]
pub(super) struct Buffer {
    pub data: *mut u8,
    pub len: usize,
}

impl Buffer {
    pub(super) const EMPTY: Self = Self { data: std::ptr::null_mut(), len: 0 };
}

// Status is returned as a C integer, never transmuted to a Rust enum.
#[link(name = "dictffi", kind = "dylib")]
unsafe extern "C" {
    pub fn dict_abi_version() -> u32;
    pub fn dict_open(root: *const c_char, len: usize, out: *mut *mut Handle) -> c_int;
    pub fn dict_close(handle: *mut Handle);
    pub fn dict_select(
        handle: *mut Handle,
        language: *const c_char, language_len: usize,
        kind: *const c_char, kind_len: usize,
    ) -> c_int;
    pub fn dict_languages_json(handle: *mut Handle, out: *mut Buffer) -> c_int;
    pub fn dict_search_json(
        handle: *mut Handle,
        query: *const c_char, query_len: usize,
        limit: usize, offset: usize, out: *mut Buffer,
    ) -> c_int;
    pub fn dict_lookup_json(
        handle: *mut Handle, query: *const c_char, query_len: usize, out: *mut Buffer,
    ) -> c_int;
    pub fn dict_random_json(handle: *mut Handle, out: *mut Buffer) -> c_int;
    pub fn dict_stats_json(handle: *mut Handle, out: *mut Buffer) -> c_int;
    pub fn dict_last_error(handle: *const Handle, len: *mut usize) -> *const c_char;
    pub fn dict_buffer_free(handle: *mut Handle, buffer: *mut Buffer);
}
