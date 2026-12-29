//! Local worker-owned ABI10 record validator. No selection, lookup, alias resolution
//! or reusable cross-thread handle. dict_open stores the diagnostic root string;
//! the operation below, unlike selecting a dictionary, does not use the filesystem.
use std::{ffi::{c_char, c_int, c_void}, io, ptr::NonNull};

#[link(name = "dictffi", kind = "dylib")]
unsafe extern "C" {
    fn dict_abi_version() -> u32;
    fn dict_open(root: *const c_char, len: usize, out: *mut *mut c_void) -> c_int;
    fn dict_close(handle: *mut c_void);
    fn dict_validate_record(handle: *mut c_void, header: *const u8, hlen: usize,
        title: *const c_char, tlen: usize, payload: *const u8, plen: usize) -> c_int;
    fn dict_last_error(handle: *const c_void, len: *mut usize) -> *const c_char;
}

pub(super) struct Validator(NonNull<c_void>);
impl Validator {
    pub(super) fn open() -> io::Result<Self> {
        if unsafe { dict_abi_version() } != 10 {
            return Err(io::Error::new(io::ErrorKind::Unsupported, "dictffi ABI10 required"));
        }
        let mut out = std::ptr::null_mut();
        let status = unsafe { dict_open(b".".as_ptr().cast(), 1, &mut out) };
        match status {
            0 => NonNull::new(out).map(Self).ok_or_else(|| io::Error::other("dict_open returned null")),
            4 => Err(io::ErrorKind::OutOfMemory.into()),
            _ => Err(io::Error::other(format!("dict_open status {status}"))),
        }
    }

    pub(super) fn record(&mut self, header: &[u8], title: &str, payload: &[u8]) -> io::Result<()> {
        // All three slices are within their ABI limits and live until the call returns.
        let h = self.0.as_ptr();
        let status = unsafe { dict_validate_record(h, header.as_ptr(), header.len(),
            title.as_ptr().cast(), title.len(), payload.as_ptr(), payload.len()) };
        if status == 0 { return Ok(()); }
        let mut n = 0;
        let ptr = unsafe { dict_last_error(h, &mut n) };
        let msg = if ptr.is_null() || !(1..=511).contains(&n) { "no ABI diagnostic".into() } else {
            // Borrow only for formatting, before any further handle operation.
            String::from_utf8_lossy(unsafe { std::slice::from_raw_parts(ptr.cast::<u8>(), n) })
        };
        let kind = match status {
            4 => io::ErrorKind::OutOfMemory,
            2 => io::ErrorKind::InvalidData,
            5 if msg.ends_with(": InvalidPresentation") => io::ErrorKind::InvalidData,
            _ => io::ErrorKind::Other,
        };
        Err(io::Error::new(kind, format!("dict_validate_record status {status}: {msg}")))
    }
}
impl Drop for Validator {
    fn drop(&mut self) { unsafe { dict_close(self.0.as_ptr()) }; }
}
