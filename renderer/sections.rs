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

#[derive(Default)]
struct Column {
    file: Option<File>,
    src: Vec<u8>,
    buf: Vec<u8>,
    pos: usize,
}
impl Column {
    fn open(path: &Path, tag: usize) -> Result<Self> {
        Ok(Self {
            file: Some(File::open(path.join(tag.to_string()))?),
            src: vec![],
            buf: vec![],
            pos: 0,
        })
    }
    fn fill(&mut self) -> Result<bool> {
        if self.pos < self.buf.len() {
            return Ok(true);
        }
        let Some(file) = &mut self.file else {
            return Ok(false);
        };
        let mut b = [0; 4];
        if file.read(&mut b[..1])? == 0 {
            return Ok(false);
        }
        file.read_exact(&mut b[1..])?;
        let bytes = u32::from_le_bytes(b) as usize;
        let n = word(file)?;
        check(n > 0 && n <= MAX && bytes > 0 && bytes <= MAX)?;
        self.src.resize(bytes, 0);
        file.read_exact(&mut self.src)?;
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
use std::io::{BufRead, BufReader, Seek, SeekFrom};

// Read the three sequential regions independently. Keep one inflated block,
// never the complete index or decompressed dictionary, in memory.
struct Installed {
    header: Vec<u8>,
    count: usize,
    rows: BufReader<File>,
    names: BufReader<File>,
    offsets: BufReader<File>,
    data: File,
    block: Vec<u8>,
    packed: Vec<u8>,
    next: (usize, usize, usize),
    blocks: usize,
    start: usize,
    names_size: usize,
}
fn field<'a>(raw: &mut &'a [u8]) -> Result<&'a [u8]> {
    let end = raw.iter().position(|&b| b == 0).ok_or(INVALID)? + 1;
    let (v, rest) = raw.split_at(end);
    *raw = rest;
    Ok(v)
}
fn index(r: &mut impl Read) -> Result<(usize, usize, usize)> {
    Ok((word(r)?, word(r)?, word(r)?))
}
impl Installed {
    fn open(path: &Path) -> Result<Self> {
        let mut rows = BufReader::new(File::open(path)?);
        let mut header = vec![0; 9];
        rows.read_exact(&mut header)?;
        check(header == b"WIKBLB09\x01")?;
        for _ in 0..2 {
            check(
                rows.by_ref().take(1 << 20).read_until(0, &mut header)? > 0
                    && header.last() == Some(&0),
            )?;
        }
        let count = word(&mut rows)?;
        let blocks = word(&mut rows)?;
        check(count > 0 && count <= 10_000_000 && blocks > 0 && blocks <= count)?;
        let mut offsets = BufReader::new(File::open(path)?);
        let table = header.len() + 8 + count * 12;
        offsets.seek(SeekFrom::Start(table as u64))?;
        let names_start = table + 4 * (blocks + 1);
        let mut names = BufReader::new(File::open(path)?);
        names.seek(SeekFrom::Start(names_start as u64))?;
        let start = word(&mut offsets)?;
        let mut data = File::open(path)?;
        check(start > names_start && (start as u64) < data.metadata()?.len())?;
        data.seek(SeekFrom::Start(start as u64))?;
        let next = index(&mut rows)?;
        check(next == (0, 0, 0))?;
        Ok(Self {
            header,
            count,
            rows,
            names,
            offsets,
            data,
            block: vec![],
            packed: vec![],
            next,
            blocks,
            start,
            names_size: start - names_start,
        })
    }
    fn read(&mut self, i: usize, title: &mut Vec<u8>) -> Result<&[u8]> {
        let (name, id, offset) = self.next;
        self.next = if i + 1 < self.count {
            index(&mut self.rows)?
        } else {
            (self.names_size, self.blocks, 0)
        };
        let (end, next_id, next_offset) = self.next;
        check(end > name + 1 && end <= self.names_size && end - name <= 1048577)?;
        title.resize(end - name, 0);
        self.names.read_exact(title)?;
        check(title.last() == Some(&0))?;
        if offset == 0 {
            let at = word(&mut self.offsets)?;
            check(at > self.start && at - self.start <= MAX + 65536)?;
            self.packed.resize(at - self.start, 0);
            self.data.read_exact(&mut self.packed)?;
            self.start = at;
            self.block.resize(65536, 0);
            loop {
                let mut n = self.block.len() as c_ulong;
                let rc = unsafe {
                    uncompress(
                        self.block.as_mut_ptr(),
                        &mut n,
                        self.packed.as_ptr(),
                        self.packed.len() as c_ulong,
                    )
                };
                if rc == 0 {
                    self.block.truncate(n as usize);
                    break;
                }
                check(rc == -5 && self.block.len() < MAX)?;
                self.block.resize(self.block.len() * 2, 0);
            }
        }
        let stop = if id == next_id {
            next_offset
        } else {
            check(next_id == id + 1 && next_offset == 0)?;
            self.block.len()
        };
        let raw = self.block.get(offset..stop).ok_or(INVALID)?;
        raw.strip_prefix(b"KAI1").ok_or_else(|| INVALID.into())
    }
}
fn scan(raw: &mut &[u8], mut put: impl FnMut(usize, &[u8])) -> Result<()> {
    while !raw.is_empty() {
        let label = field(raw)?;
        check(label.len() > 1)?;
        put(0, label);
        loop {
            let tag = *raw.first().ok_or(INVALID)? as usize;
            *raw = &raw[1..];
            if tag == 0 {
                put(0, &[0]);
                break;
            }
            put(tag, field(raw)?);
        }
    }
    Ok(())
}

struct Change {
    installed: Installed,
    old: u32,
    new: u32,
}
fn assemble(
    folder: &Path,
    out: &mut File,
    payload: &mut File,
    mut change: Option<Change>,
) -> Result<()> {
    let local = change.as_ref().is_some_and(|c| c.new & !c.old == 0);
    let mut core = if local {
        Column::default()
    } else {
        Column::open(folder, 0)?
    };
    let mut streams: [Option<Column>; 16] = Default::default();
    for (tag, col) in streams.iter_mut().enumerate().skip(3) {
        if let Some(c) = &change {
            if c.new & (1 << tag) == 0 {
                continue;
            }
            if c.old & (1 << tag) != 0 && (local || tag != 15) {
                *col = Some(Column::default());
                continue;
            }
        }
        match Column::open(folder, tag) {
            Ok(c) => *col = Some(c),
            Err(e) if change.is_none() && e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
    }
    let (meta, count) = if let Some(c) = change.as_ref().filter(|_| local) {
        (c.installed.header.clone(), c.installed.count)
    } else {
        let mut header = [0; 9];
        core.read_exact(&mut header)?;
        check(&header == b"WIKBLB09\x01")?;
        let mut meta = header.to_vec();
        core.field(&mut meta)?;
        core.field(&mut meta)?;
        let count = word(&mut core)?;
        check(count > 0 && count <= 10_000_000)?;
        if let Some(c) = &change {
            check(c.installed.header == meta && c.installed.count == count)?;
        }
        (meta, count)
    };
    let orphan_links = !local && streams[4].is_none() && folder.join("4").exists();
    let mut title = vec![];
    let mut writer = BufWriter::new(out);
    writer.write_all(&meta)?;
    writer.write_all(&number(count)?.to_le_bytes())?;
    writer.write_all(&[0; 4])?;
    let mut names = vec![];
    let mut row = vec![];
    let mut blocks = Blocks::default();
    for i in 0..count {
        // Keep existing columns in row-sized buffers. A new column needs the
        // published skeleton to locate its values among the original senses.
        if let Some(c) = &mut change {
            let mut raw = c.installed.read(i, &mut title)?;
            if local {
                check(!core.fill()?)?;
                core.buf.clear();
                core.pos = 0;
                core.buf.extend_from_slice(&title);
            }
            for col in streams.iter_mut().flatten().filter(|x| x.file.is_none()) {
                check(!col.fill()?)?;
                col.buf.clear();
                col.pos = 0;
            }
            scan(&mut raw, |tag, v| {
                if local {
                    if tag != 0 {
                        core.buf.push(tag as u8)
                    }
                    if !(3..16).contains(&tag) {
                        core.buf.extend_from_slice(v)
                    }
                }
                if let Some(Some(col)) = streams.get_mut(tag) {
                    if col.file.is_none() {
                        col.buf.extend_from_slice(v)
                    }
                }
            })?;
            if local {
                core.buf.push(0)
            }
        }
        let start = names.len();
        core.field(&mut names)?;
        if change.is_some() {
            check(names[start..] == title)?;
        }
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
            let mut keep = streams[4].is_some()
                || (local && change.as_ref().is_some_and(|c| c.old & (1 << 4) == 0))
                || orphan_links;
            loop {
                let tag = core.byte()? as usize;
                if tag == 0 {
                    row.push(0);
                    break;
                }
                if !(3..16).contains(&tag) {
                    keep = true;
                    row.push(tag as u8);
                    core.field(&mut row)?;
                } else {
                    if tag != 15 {
                        keep = streams[tag].is_some();
                    }
                    if let Some(Some(col)) = streams.get_mut(tag) {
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
fn build(folder: &Path, change: Option<Change>) -> Result<()> {
    let scratch = folder.join("blocks");
    let mut payload = File::options()
        .read(true)
        .write(true)
        .create_new(true)
        .open(&scratch)?;
    fs::remove_file(scratch)?;
    let dest = folder.join("out.wikblb");
    let mut out = File::create_new(&dest)?;
    let result = assemble(folder, &mut out, &mut payload, change);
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
    build(
        Path::new(std::ffi::OsStr::from_bytes(
            CStr::from_ptr(folder).to_bytes(),
        )),
        None,
    )
    .is_ok()
}
unsafe fn path<'a>(p: *const c_char) -> Result<&'a Path> {
    use std::os::unix::ffi::OsStrExt;
    check(!p.is_null())?;
    Ok(Path::new(std::ffi::OsStr::from_bytes(
        CStr::from_ptr(p).to_bytes(),
    )))
}
#[no_mangle]
pub unsafe extern "C" fn wd_reselect(
    folder: *const c_char,
    existing: *const c_char,
    old: u32,
    new: u32,
) -> bool {
    (|| -> Result<()> {
        check((old | new) & !0xfff8 == 0)?;
        build(
            path(folder)?,
            Some(Change {
                installed: Installed::open(path(existing)?)?,
                old,
                new,
            }),
        )
    })()
    .is_ok()
}
#[no_mangle]
pub unsafe extern "C" fn wd_section_mask(existing: *const c_char) -> u32 {
    (|| -> Result<u32> {
        let mut src = Installed::open(path(existing)?)?;
        let mut title = vec![];
        let mut mask = 0;
        for i in 0..src.count {
            scan(&mut src.read(i, &mut title)?, |tag, _| {
                if (3..16).contains(&tag) {
                    mask |= 1 << tag
                }
            })?;
            if mask == 0xfff8 {
                break;
            }
        }
        Ok(mask)
    })()
    .unwrap_or(u32::MAX)
}
