// Rebuild a seekable WIKBLB09 from the mandatory skeleton and the requested
// column streams. Each input has independent, length-prefixed zlib frames.
use std::{
    ffi::{c_char, c_ulong, CStr},
    fs::{self, File},
    io::{self, BufWriter, Read, Write},
    path::Path,
};
#[link(name = "z")]
extern "C" {
    fn uncompress(out: *mut u8, len: *mut c_ulong, src: *const u8, n: c_ulong) -> i32;
    fn compress2(out: *mut u8, len: *mut c_ulong, src: *const u8, n: c_ulong, level: i32) -> i32;
    fn compressBound(n: c_ulong) -> c_ulong;
}
type Result<T> = io::Result<T>;
const INVALID: io::ErrorKind = io::ErrorKind::InvalidData;
const MAX: usize = 64 << 20;
fn check(valid: bool) -> Result<()> {
    if valid {
        Ok(())
    } else {
        Err(INVALID.into())
    }
}
fn number(n: usize) -> Result<u32> {
    u32::try_from(n).map_err(|_| INVALID.into())
}
fn word(r: &mut impl Read) -> Result<usize> {
    let mut b = [0; 4];
    r.read_exact(&mut b)?;
    Ok(u32::from_le_bytes(b) as usize)
}

struct Column {
    file: File,
    src: Vec<u8>,
    buf: Vec<u8>,
    pos: usize,
}
impl Column {
    fn open(path: &Path, tag: usize) -> Result<Self> {
        Ok(Self {
            file: File::open(path.join(tag.to_string()))?,
            src: vec![],
            buf: vec![],
            pos: 0,
        })
    }
    fn fill(&mut self) -> Result<bool> {
        if self.pos < self.buf.len() {
            return Ok(true);
        }
        let mut b = [0; 4];
        if self.file.read(&mut b[..1])? == 0 {
            return Ok(false);
        }
        self.file.read_exact(&mut b[1..])?;
        let bytes = u32::from_le_bytes(b) as usize;
        let n = word(&mut self.file)?;
        check(n > 0 && n <= MAX && bytes > 0 && bytes <= MAX)?;
        self.src.resize(bytes, 0);
        self.file.read_exact(&mut self.src)?;
        self.buf.resize(n, 0);
        let mut size = n as c_ulong;
        check(
            unsafe {
                uncompress(
                    self.buf.as_mut_ptr(),
                    &mut size,
                    self.src.as_ptr(),
                    bytes as c_ulong,
                )
            } == 0
                && size as usize == n,
        )?;
        self.pos = 0;
        Ok(true)
    }
    fn byte(&mut self) -> Result<u8> {
        check(self.fill()?)?;
        self.pos += 1;
        Ok(self.buf[self.pos - 1])
    }
    fn field(&mut self, out: &mut Vec<u8>) -> Result<()> {
        let start = out.len();
        loop {
            check(self.fill()?)?;
            let tail = &self.buf[self.pos..];
            let end = tail.iter().position(|&b| b == 0);
            let n = end.map_or(tail.len(), |i| i + 1);
            check(out.len() - start + n <= (32 << 20) + 1)?;
            out.extend_from_slice(&tail[..n]);
            self.pos += n;
            if end.is_some() {
                return Ok(());
            }
        }
    }
}
impl Read for Column {
    fn read(&mut self, b: &mut [u8]) -> Result<usize> {
        if !self.fill()? {
            return Ok(0);
        }
        let n = (&self.buf[self.pos..]).read(b)?;
        self.pos += n;
        Ok(n)
    }
}
#[derive(Default)]
struct Blocks {
    raw: Vec<u8>,
    packed: Vec<u8>,
    starts: Vec<u32>,
    size: usize,
}
impl Blocks {
    fn flush(&mut self, file: &mut File) -> Result<()> {
        if self.raw.is_empty() {
            return Ok(());
        }
        let n = self.raw.len() as c_ulong;
        let mut len = unsafe { compressBound(n) };
        self.packed.resize(len as usize, 0);
        check(
            unsafe { compress2(self.packed.as_mut_ptr(), &mut len, self.raw.as_ptr(), n, 6) } == 0,
        )?;
        file.write_all(&self.packed[..len as usize])?;
        self.starts.push(number(self.size)?);
        self.size += len as usize;
        self.raw.clear();
        Ok(())
    }
}
fn assemble(folder: &Path, out: &mut File, payload: &mut File) -> Result<()> {
    let mut core = Column::open(folder, 0)?;
    let mut streams: [Option<Column>; 16] = Default::default();
    for (tag, col) in streams.iter_mut().enumerate().skip(3) {
        match Column::open(folder, tag) {
            Ok(c) => *col = Some(c),
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
    }
    let mut header = [0; 9];
    core.read_exact(&mut header)?;
    check(&header == b"WIKBLB09\x01")?;
    let mut meta = header.to_vec();
    core.field(&mut meta)?;
    core.field(&mut meta)?;
    let count = word(&mut core)?;
    check(count > 0 && count <= 10_000_000)?;
    let mut writer = BufWriter::new(out);
    writer.write_all(&meta)?;
    writer.write_all(&number(count)?.to_le_bytes())?;
    writer.write_all(&[0; 4])?;
    let mut names = vec![];
    let mut row = vec![];
    let mut blocks = Blocks::default();
    for _ in 0..count {
        let start = names.len();
        core.field(&mut names)?;
        check(names.len() > start + 1 && names.len() - start <= 1_048_577)?;
        row.clear();
        row.extend_from_slice(b"KAI1");
        loop {
            let before = row.len();
            core.field(&mut row)?;
            if row.len() == before + 1 {
                row.pop();
                break;
            }
            let mut keep = streams[4].is_some();
            loop {
                let tag = core.byte()? as usize;
                if tag == 0 {
                    row.push(0);
                    break;
                }
                check(tag < 16)?;
                if tag < 3 {
                    keep = true;
                    row.push(tag as u8);
                    core.field(&mut row)?;
                } else {
                    if tag != 15 {
                        keep = streams[tag].is_some();
                    }
                    if let Some(col) = &mut streams[tag] {
                        let end = row.len();
                        row.push(tag as u8);
                        col.field(&mut row)?;
                        if !keep {
                            row.truncate(end)
                        }
                    }
                }
                check(row.len() <= MAX)?;
            }
        }
        check(row.len() > 4 && row.len() <= MAX)?;
        if blocks.raw.len() + row.len() > 65536 {
            blocks.flush(payload)?
        }
        for n in [start, blocks.starts.len(), blocks.raw.len()] {
            writer.write_all(&number(n)?.to_le_bytes())?
        }
        blocks.raw.extend_from_slice(&row);
    }
    check(!core.fill()?)?;
    for col in streams.iter_mut().flatten() {
        check(!col.fill()?)?;
    }
    blocks.flush(payload)?;
    use std::io::{Seek, SeekFrom};
    writer.seek(SeekFrom::Start(meta.len() as u64 + 4))?;
    writer.write_all(&number(blocks.starts.len())?.to_le_bytes())?;
    let index = meta.len() + 8 + count * 12;
    writer.seek(SeekFrom::Start(index as u64))?;
    let base = index + 4 * (blocks.starts.len() + 1) + names.len();
    number(base + blocks.size)?;
    blocks.starts.push(number(blocks.size)?);
    for offset in blocks.starts {
        writer.write_all(&number(base + offset as usize)?.to_le_bytes())?;
    }
    writer.write_all(&names)?;
    payload.rewind()?;
    io::copy(payload, &mut writer)?;
    writer.flush()
}
fn build(folder: &Path) -> Result<()> {
    let scratch = folder.join("blocks");
    let mut payload = File::options()
        .read(true)
        .write(true)
        .create_new(true)
        .open(&scratch)?;
    fs::remove_file(scratch)?;
    let dest = folder.join("out.wikblb");
    let mut out = File::create_new(&dest)?;
    let result = assemble(folder, &mut out, &mut payload);
    if result.is_err() {
        let _ = fs::remove_file(dest);
    }
    result
}
#[no_mangle]
pub unsafe extern "C" fn wd_assemble(folder: *const c_char) -> bool {
    if folder.is_null() {
        return false;
    }
    use std::os::unix::ffi::OsStrExt;
    build(Path::new(std::ffi::OsStr::from_bytes(
        CStr::from_ptr(folder).to_bytes(),
    )))
    .is_ok()
}
