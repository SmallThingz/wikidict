// Each row is "key milliseconds value". Word IDs encode title and language,
// never a local installation path, dictionary hash or file offset.
use std::collections::{BTreeMap, HashMap};
type Rows = BTreeMap<String, (u64, String)>;
fn read(rows: &mut Rows, text: &str) -> Option<()> {
    for line in text.lines() {
        let (key, rest) = line.split_once(' ')?;
        let (time, value) = rest.split_once(' ')?;
        if key.is_empty() || value.is_empty() || !line.is_ascii() {
            return None;
        }
        let item = (time.parse::<u64>().ok()?, value.to_owned());
        if item.0 > i64::MAX as u64 || !key.starts_with(['H', 'B', 'P', 'S', 'X']) {
            return None;
        }
        let old = rows.entry(key.into()).or_default();
        if item.0 > old.0
            || (item.0 == old.0 && (item.1 == "-" || (old.1 != "-" && item.1 > old.1)))
        {
            *old = item;
        }
    }
    Some(())
}
fn counts(v: &str) -> Option<(u32, u32)> {
    let (r, w) = v.split_once(':')?;
    Some((r.parse().ok()?, w.parse().ok()?))
}
fn merge(text: &str) -> Option<String> {
    let (meta, text) = text.split_once('\n')?;
    let (device, changed) = meta.split_once(' ')?;
    let changed: u64 = changed.parse().ok()?;
    let mut parts = text.splitn(3, '\0');
    let mut state = Rows::new();
    let mut current = Rows::new();
    read(&mut state, parts.next()?)?;
    read(&mut current, parts.next()?)?;
    let peers = parts.next()?;
    let cleared = current.get("XH").map_or(0, |x| x.0);
    let reset = current.get("XS").map_or(0, |x| x.0);
    let mut totals = HashMap::new();
    for (k, (time, v)) in &mut state {
        if let Some((key, _)) = k.split_once('@') {
            if *time <= reset {
                continue;
            }
            let (r, w) = counts(v)?;
            let sum = totals.entry(key.to_string()).or_insert((0u32, 0u32));
            sum.0 = sum.0.checked_add(r)?;
            sum.1 = sum.1.checked_add(w)?;
        } else if k.starts_with(['H', 'B']) && !current.contains_key(k) && v != "-" {
            if k.starts_with('H') && *time <= cleared {
                continue;
            }
            *time = changed.max(*time);
            *v = "-".into();
        }
    }
    // Add only locally earned answers since the last applied snapshot.
    // Merging the same device twice must never double a score.
    for (k, (time, v)) in current {
        if k.starts_with('S') {
            let (r, w) = counts(&v)?;
            let (a, b) = totals.get(&k).copied().unwrap_or_default();
            let id = format!("{k}@{device}");
            let old = state
                .get(&id)
                .filter(|x| x.0 > reset)
                .map_or(Some((0, 0)), |x| counts(&x.1))?;
            let delta = (r.saturating_sub(a), w.saturating_sub(b));
            if delta != (0, 0) {
                state.insert(
                    id,
                    (
                        time,
                        format!(
                            "{}:{}",
                            old.0.checked_add(delta.0)?,
                            old.1.checked_add(delta.1)?
                        ),
                    ),
                );
            }
            continue;
        }
        if k.starts_with('P') {
            if let Some((t, old)) = state.get(&k) {
                if old == &v {
                    continue;
                }
                state.insert(k, (changed.max(t + 1), v));
                continue;
            }
        }
        state.insert(k, (time, v));
    }
    read(&mut state, peers)?;
    let cleared = state.get("XH").map_or(0, |v| v.0);
    let reset = state.get("XS").map_or(0, |v| v.0);
    state.retain(|k, (t, _)| {
        (!k.starts_with('H') || *t > cleared) && (!k.starts_with('S') || *t > reset)
    });
    let limit = state
        .get("PhistoryLimit")
        .map_or(Some(100000), |v| v.1.parse::<usize>().ok())?
        .clamp(100, 100000);
    let mut history: Vec<_> = state
        .iter_mut()
        .filter(|(k, (_, v))| k.starts_with('H') && v != "-")
        .collect();
    history.sort_unstable_by_key(|(_, v)| std::cmp::Reverse(v.0));
    for (_, v) in history.into_iter().skip(limit) {
        v.1 = "-".into();
    }
    use std::fmt::Write;
    let mut result = String::new();
    for (k, (t, v)) in state {
        writeln!(result, "{k} {t} {v}").ok()?;
    }
    Some(result)
}
#[no_mangle]
pub unsafe extern "C" fn wd_merge(data: *const u8, n: usize, len: *mut usize) -> *mut u8 {
    if data.is_null() || len.is_null() || n > 256 << 20 {
        return std::ptr::null_mut();
    }
    let raw = std::slice::from_raw_parts(data, n);
    let Some(out) = std::str::from_utf8(raw).ok().and_then(merge) else {
        return std::ptr::null_mut();
    };
    *len = out.len();
    Box::into_raw(out.into_bytes().into_boxed_slice()) as *mut u8
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn concurrent_answers_and_removals() {
        let local = "Ha.b 4 1:Yw==\nSa.b 5 1:0\nPdarkMode 1 light\n";
        let remote = "Hb.c 6 1:Zg==\nSa.b@phone 7 0:2\nPdarkMode 8 dark\n";
        let first = merge(&format!("pc 9\n\0{local}\0{remote}")).unwrap();
        assert_eq!(
            first,
            "Ha.b 4 1:Yw==\nHb.c 6 1:Zg==\nPdarkMode 8 dark\nSa.b@pc 5 1:0\nSa.b@phone 7 0:2\n"
        );
        let next = merge(&format!(
            "pc 10\n{first}\0Hb.c 6 1:Zg==\nSa.b 9 2:2\nPdarkMode 1 dark\n\0{first}"
        ))
        .unwrap();
        assert!(next.contains("Ha.b 10 -\n") && next.contains("Sa.b@pc 9 2:0\n"));
        let clear = merge(&format!("phone 13\n{next}\0XS 12 1\nXH 12 1\n\0{first}")).unwrap();
        assert_eq!(clear, "PdarkMode 8 dark\nXH 12 1\nXS 12 1\n");
    }
    #[test]
    fn repeated_and_reordered_snapshots_converge() {
        let a = "Hk.l 123 1:a\nBk.l 56 1:b\nSk.l@pc 15 1:2\nPquizLength 20 5\n";
        let b = "Hk.l 124 2:c\nBk.l 58 -\nSk.l@phone 16 3:4\nPdarkMode 33 light\n";
        let merged = merge(&format!("pc 55\n\0\0{a}{b}")).unwrap();
        let local = "Hk.l 124 2:c\nSk.l 16 4:6\nPquizLength 1 5\nPdarkMode 1 light\n";
        let again = merge(&format!("phone 66\n{merged}\0{local}\0{b}{a}{a}")).unwrap();
        assert_eq!(merged, again);
        assert!(merged.contains("Bk.l 58 -\n"));
    }
    #[test]
    fn history_limit_keeps_newest() {
        let mut a = "pc 20\n\0PhistoryLimit 1 100000\n\0".to_string();
        for n in 1..=100001 {
            a.push_str(&format!("H{n}.x {n} 1:YQ==\n"));
        }
        let result = merge(&a).unwrap();
        assert!(result.contains("H1.x 1 -\n"));
        assert_eq!(result.matches(" 1:YQ==\n").count(), 100000);
    }
}
