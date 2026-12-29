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
    fn open(path: &Path, tag: impl ToString) -> Result<Self> {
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

const OTHER: u32 = 1 << 16;
const REGULAR: u32 = 0xfff8;

// One ordinal per part of speech, across all titles. A missing heading can
// be inserted without any original text, position map, or downloaded index.
#[derive(Default)]
struct Notes {
    source: Column,
    ordinal: usize,
    next: usize,
}
impl Notes {
    fn open(folder: &Path, include: bool) -> Result<Self> {
        if !include {
            return Ok(Self::default());
        }
        let mut source = Column::open(folder, 16)?;
        let next = word(&mut source)?;
        check(next != 0)?;
        Ok(Self {
            source,
            ordinal: 0,
            next,
        })
    }
    fn finish_section(&mut self, row: &mut Vec<u8>) -> Result<()> {
        self.ordinal += 1;
        if self.ordinal == self.next {
            let n = word(&mut self.source)?;
            check(n > 0 && n <= 1_000_000)?;
            for _ in 0..n {
                row.push(16);
                self.source.field(row)?;
                check(row.len() <= MAX)?;
            }
            self.next = word(&mut self.source)?;
            check(self.next == 0 || self.next > self.ordinal)?;
        }
        row.push(0);
        Ok(())
    }
}
fn enabled(mask: u32, tag: u8) -> bool {
    !(3..=16).contains(&tag) || mask & (1 << tag) != 0
}
fn take_value<'a>(raw: &mut &'a [u8], tag: u8) -> Result<&'a [u8]> {
    check(raw.first() == Some(&tag))?;
    *raw = &raw[1..];
    field(raw)
}
struct Merge {
    map: Option<Column>,
    links: Column,
    orphan: bool,
}
impl Merge {
    // Consume existing fields in their original order. The map supplies
    // only the tag numbers lost when optional columns were skipped.
    fn edit(
        &mut self,
        mut raw: &[u8],
        row: &mut Vec<u8>,
        streams: &mut [Option<Column>; 16],
        notes: &mut Notes,
        old: u32,
        new: u32,
    ) -> Result<()> {
        while !raw.is_empty() {
            let heading = field(&mut raw)?;
            check(heading.len() > 1)?;
            row.extend_from_slice(heading);
            let mut parent = 4;
            loop {
                let tag = match &mut self.map {
                    Some(map) => map.byte()?,
                    None => *raw.first().ok_or(INVALID)?,
                };
                if tag == 0 {
                    break;
                }
                if tag != 15 {
                    parent = tag
                }
                let attached =
                    |mask| tag != 15 || enabled(mask, parent) || (parent == 4 && self.orphan);
                let present = self.map.is_none() || enabled(old, tag) && attached(old);
                let keep = enabled(new, tag) && attached(new);
                if present {
                    let value = take_value(&mut raw, tag)?;
                    if keep {
                        row.push(tag);
                        row.extend_from_slice(value)
                    }
                } else if let Some(Some(col)) = streams.get_mut(tag as usize) {
                    let before = row.len();
                    row.push(tag);
                    col.field(row)?;
                    if !keep {
                        row.truncate(before)
                    }
                } else if keep {
                    check(tag == 15 && parent == 4)?;
                    row.push(tag);
                    self.links.field(row)?;
                }
                check(row.len() <= MAX)?;
            }
            // Other is appended separately, outside the pinned v3 map.
            while raw.first() == Some(&16) {
                let value = take_value(&mut raw, 16)?;
                if new & OTHER != 0 {
                    row.push(16);
                    row.extend_from_slice(value)
                }
            }
            check(raw.first() == Some(&0))?;
            raw = &raw[1..];
            notes.finish_section(row)?;
        }
        Ok(())
    }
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
    let added = change.as_ref().map_or(0, |c| c.new & !c.old);
    let mut core = if change.is_some() {
        Column::default()
    } else {
        Column::open(folder, 0)?
    };
    let mut notes = Notes::open(
        folder,
        if change.is_some() {
            added & OTHER != 0
        } else {
            folder.join("16").exists()
        },
    )?;
    let mut merge = Merge {
        map: if added & REGULAR != 0 {
            Some(Column::open(folder, "map")?)
        } else {
            None
        },
        links: if added & (1 << 4) != 0 && folder.join("17").exists() {
            Column::open(folder, 17)?
        } else {
            Column::default()
        },
        orphan: folder.join("4").metadata().is_ok_and(|m| m.len() == 0)
            || (added & REGULAR == 0 && change.as_ref().is_some_and(|c| !enabled(c.old, 4))),
    };
    let mut streams: [Option<Column>; 16] = Default::default();
    for (tag, col) in streams.iter_mut().enumerate().skip(3) {
        if change.is_some() && added & (1 << tag) == 0 {
            continue;
        }
        match Column::open(folder, tag) {
            Ok(c) => *col = Some(c),
            Err(e) if change.is_none() && e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
    }
    let (meta, count) = if let Some(c) = &change {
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
        (meta, count)
    };

    let mut title = vec![];
    let mut writer = BufWriter::new(out);
    writer.write_all(&meta)?;
    writer.write_all(&number(count)?.to_le_bytes())?;
    writer.write_all(&[0; 4])?;
    let mut names = vec![];
    let mut row = vec![];
    let mut blocks = Blocks::default();
    for i in 0..count {
        let start = names.len();
        row.clear();
        row.extend_from_slice(b"KAI1");
        if let Some(c) = &mut change {
            let raw = c.installed.read(i, &mut title)?;
            names.extend_from_slice(&title);
            merge.edit(raw, &mut row, &mut streams, &mut notes, c.old, c.new)?;
        } else {
            core.field(&mut names)?;
            check(names.len() > start + 1 && names.len() - start <= 1_048_577)?;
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
                        notes.finish_section(&mut row)?;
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
    check(!core.fill()? && !merge.links.fill()? && notes.next == 0 && !notes.source.fill()?)?;
    if let Some(map) = &mut merge.map {
        check(!map.fill()?)?;
    }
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
        check((old | new) & !(REGULAR | OTHER) == 0)?;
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
                if (3..=16).contains(&tag) {
                    mask |= 1 << tag
                }
            })?;
            if mask == REGULAR | OTHER {
                break;
            }
        }
        Ok(mask)
    })()
    .unwrap_or(u32::MAX)
}
