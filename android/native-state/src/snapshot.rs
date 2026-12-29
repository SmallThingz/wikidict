//! Native v1 JSON, with a SHA-256 of the exact payload bytes. A valid JSON
//! prefix/field substitution must not silently become the user's new baseline.
use super::{bad, LegacyStamp, State};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    fs::File,
    io::{self, BufReader, BufWriter, Read, Write},
};

const HEAD: &[u8] = b"{\"snapshot\":";
const DIGEST: &[u8] = b",\"sha256\":\"";
const END: &[u8] = b"\"}";
const FRAME: usize = HEAD.len() + DIGEST.len() + 64 + END.len();
const MAX: u64 = 128 << 20;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Snapshot<S, L> {
    version: u32,
    legacy: L,
    state: S,
}

struct Payload<S> { stream: S, hash: Sha256, left: u64 }
impl<S> Payload<S> {
    fn new(stream: S, left: u64) -> Self { Self { stream, left, hash: Sha256::new() } }
}

impl<R: Read> Read for Payload<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let limit = self.left.min(buf.len() as u64) as usize;
        if limit == 0 { return Ok(0); }
        let n = self.stream.read(&mut buf[..limit])?;
        self.hash.update(&buf[..n]);
        self.left -= n as u64;
        Ok(n)
    }
}

impl<W: Write> Write for Payload<W> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        if buf.len() as u64 > self.left { return Err(bad("native state exceeds size limit")); }
        let n = self.stream.write(buf)?;
        self.hash.update(&buf[..n]);
        self.left -= n as u64;
        Ok(n)
    }
    fn flush(&mut self) -> io::Result<()> { self.stream.flush() }
}

pub(super) fn write(file: &mut File, state: &State, legacy: &LegacyStamp) -> io::Result<()> {
    file.write_all(HEAD)?;
    let mut body = Payload::new(&mut *file, MAX - FRAME as u64);
    {
        let mut writer = BufWriter::new(&mut body);
        serde_json::to_writer(&mut writer, &Snapshot { version: 1, legacy, state })?;
        writer.flush()?;
    }
    let hash = body.hash.finalize();
    write!(file, ",\"sha256\":\"{hash:x}\"}}")
}

pub(super) fn read(mut file: File) -> io::Result<(State, LegacyStamp)> {
    let len = file.metadata()?.len();
    if !(FRAME as u64..=MAX).contains(&len) { return Err(bad("invalid native snapshot length")); }
    let mut head = [0; HEAD.len()];
    file.read_exact(&mut head)?;
    if head.as_slice() != HEAD { return Err(bad("unknown native snapshot format")); }
    let mut body = Payload::new(&mut file, len - FRAME as u64);
    let s: Snapshot<State, LegacyStamp> = serde_json::from_reader(BufReader::new(&mut body))?;
    if body.left != 0 { return Err(bad("truncated native snapshot")); }
    let expected = format!(",\"sha256\":\"{:x}\"}}", body.hash.finalize());
    let mut tail = [0; FRAME - HEAD.len()];
    file.read_exact(&mut tail)?;
    if tail.as_slice() != expected.as_bytes() { return Err(bad("native snapshot checksum mismatch")); }
    if s.version != 1 { return Err(bad("unsupported native snapshot version")); }
    Ok((s.state, s.legacy))
}
