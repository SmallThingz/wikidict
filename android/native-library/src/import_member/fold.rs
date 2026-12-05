//! Search keys only. Original record identities are always taken from raw storage.
use super::{grow, oom, unsupported, MAX_BYTES};
use std::io;

const MAX_CHANGED: usize = MAX_BYTES;

#[derive(Default)]
pub(super) struct Folder {
    #[cfg(all(target_os = "android", feature = "android-icu-fold"))]
    icu: android::Scratch,
}

pub(super) fn check_title(title: &str, ascii: bool) -> io::Result<()> {
    // Reject C0/C1 and DEL, including in mixed titles. Do not reject format
    // characters wholesale: BOM, combining marks and joiners are not controls here.
    let control = if ascii { title.bytes().any(|b| b.is_ascii_control()) } else { title.chars().any(char::is_control) };
    if control {
        return Err(unsupported("non-printing control in title"));
    }
    #[cfg(not(all(target_os = "android", feature = "android-icu-fold")))]
    if !ascii { return Err(unsupported("non-ASCII titles require Android API 31+ ICU folding")); }
    Ok(())
}

fn reserve(out: &mut String, n: usize) -> io::Result<()> {
    if let Some(extra) = grow(out.len(), out.capacity(), n, MAX_CHANGED)? {
        out.try_reserve_exact(extra).map_err(oom)?;
    }
    Ok(())
}

impl Folder {
    // Called once after validation of each original record. No append means the
    // original key itself is the normalized key. Errors discard the whole index.
    pub(super) fn append(&mut self, out: &mut String, title: &str, ascii: bool) -> io::Result<()> {
        if ascii {
            if title.bytes().any(|b| b.is_ascii_uppercase()) {
                reserve(out, title.len())?;
                let start = out.len();
                out.push_str(title);
                out[start..].make_ascii_lowercase();
            }
            return Ok(());
        }
        #[cfg(all(target_os = "android", feature = "android-icu-fold"))]
        { self.icu.append(out, title) }
        #[cfg(not(all(target_os = "android", feature = "android-icu-fold")))]
        { Err(unsupported("non-ASCII titles require Android API 31+ ICU folding")) }
    }
}

#[cfg(all(target_os = "android", feature = "android-icu-fold"))]
mod android {
    use super::{grow, io, oom, reserve, unsupported};
    use super::super::MAX_LOOKUP_TITLE;

    // Explicitly bounded compatibility profile, not an assumption about future
    // Unicode mappings. One ICU call, no sizing pass or truncating retry.
    const MAX_UNITS: usize = MAX_LOOKUP_TITLE * 3;
    const DEFAULT_FOLD: u32 = 0; // U_FOLD_CASE_DEFAULT: UCharacter.foldCase(value, true)
    const NO_TERMINATOR: i32 = -124;
    const OUT_OF_MEMORY: i32 = 7;
    const OVERFLOW: i32 = 15;

    #[link(name = "icu")]
    unsafe extern "C" {
        fn u_strFoldCase(dest: *mut u16, capacity: i32, src: *const u16, length: i32,
            options: u32, status: *mut i32) -> i32;
    }

    #[derive(Default)]
    pub(super) struct Scratch { src: Vec<u16>, dst: Vec<u16> }

    fn room(v: &mut Vec<u16>, wanted: usize, cap: usize) -> io::Result<()> {
        if let Some(extra) = grow(v.len(), v.capacity(), wanted.saturating_sub(v.len()), cap)? {
            v.try_reserve_exact(extra).map_err(oom)?;
        }
        Ok(())
    }

    impl Scratch {
        pub(super) fn append(&mut self, out: &mut String, title: &str) -> io::Result<()> {
            self.src.clear();
            // UTF-16 unit count <= original UTF-8 byte count.
            room(&mut self.src, title.len(), MAX_LOOKUP_TITLE)?;
            self.src.extend(title.encode_utf16());
            let capacity = self.src.len() * 3; // <= MAX_UNITS, both lengths fit i32
            room(&mut self.dst, capacity, MAX_UNITS)?;
            if self.dst.len() < capacity { self.dst.resize(capacity, 0); }
            let mut status = 0i32;
            // SAFETY: separate initialized UTF-16 buffers with explicit lengths
            // in code units, live for this call. No NUL scan or returned owner.
            let n = unsafe { u_strFoldCase(self.dst.as_mut_ptr(), capacity as i32,
                self.src.as_ptr(), self.src.len() as i32, DEFAULT_FOLD, &mut status) };
            if status == OUT_OF_MEMORY { return Err(io::ErrorKind::OutOfMemory.into()); }
            if status == OVERFLOW { return Err(unsupported("fold exceeds UTF-16 expansion profile")); }
            if status > 0 || n <= 0 || n as usize > capacity
                || (status == NO_TERMINATOR && n as usize != capacity) {
                return Err(io::Error::other(format!("ICU folding failed (status {status}, length {n})")));
            }
            let folded = &self.dst[..n as usize];
            if folded != self.src.as_slice() {
                for c in char::decode_utf16(folded.iter().copied()) {
                    let c = c.map_err(|_| io::Error::other("ICU returned malformed UTF-16"))?;
                    reserve(out, c.len_utf8())?;
                    out.push(c);
                }
            }
            Ok(())
        }
    }
}
