//! Linux qualification only. A normal portable test need not name its loader.
//! When a host receipt is requested, attest the actual symbol providers in this
//! test process, not the directory supplied at link time or a sibling Qt run.
use std::{
    env, ffi::{c_char, c_void}, fs, os::unix::fs::MetadataExt, path::PathBuf, sync::Once,
};

#[link(name = "dl")]
unsafe extern "C" {
    fn dlsym(handle: *mut c_void, name: *const c_char) -> *mut c_void;
}

pub(super) fn verify() {
    static CHECK: Once = Once::new();
    CHECK.call_once(|| {
        let Some(path) = env::var_os("WIKIDICT_TEST_DICTFFI") else {
            assert!(env::var_os("WIKIDICT_READER_INPUT_ID").is_none()
                && env::var_os("WIKIDICT_TEST_DICTFFI_DEVICE").is_none(),
                "partial reader qualification environment");
            return;
        };
        let file = PathBuf::from(path).canonicalize().expect("resolve pinned dictffi");
        let meta = fs::metadata(&file).unwrap();
        let device = env::var("WIKIDICT_TEST_DICTFFI_DEVICE").unwrap();
        let path_suffix = format!(" {}", file.display());
        let path = file.to_str().unwrap();
        let maps = fs::read_to_string("/proc/self/maps").unwrap();
        let corpus = env::var("WIKIDICT_READER_INPUT_ID").unwrap();
        assert_eq!(option_env!("WIKIDICT_READER_INPUT_ID"), Some(corpus.as_str()),
            "test binary not built with this reader/lock/fixture identity");
        for symbol in [c"dict_abi_version", c"dict_open", c"dict_close", c"dict_select",
            c"dict_lookup_json", c"dict_search_json", c"dict_random_json", c"dict_languages_json",
            c"dict_stats_json", c"dict_buffer_free", c"dict_last_error"]
        {
            // SAFETY: on Linux/glibc NULL is RTLD_DEFAULT. Inspect the function
            // address only, without calling it or opening another shared object.
            let addr = unsafe { dlsym(std::ptr::null_mut(), symbol.as_ptr()) } as usize;
            let found = maps.lines().filter(|l| l.ends_with(path_suffix.as_str())).any(|l| {
                let mut cols = l.split_whitespace();
                let (lo, hi) = cols.next().unwrap().split_once('-').unwrap();
                let perm = cols.next().unwrap();
                let map_dev = cols.nth(1).unwrap();
                let inode: u64 = cols.next().unwrap().parse().unwrap();
                map_dev == device.as_str() && inode == meta.ino() && perm.contains('x')
                    && (usize::from_str_radix(lo, 16).unwrap()..usize::from_str_radix(hi, 16).unwrap()).contains(&addr)
            });
            assert!(found, "{symbol:?} is not in the executable mapping of {path}");
        }
        eprintln!("READER_MAPPED_DICTFFI path={path} inode={} inputs={corpus} dev={device} pid={}", meta.ino(), std::process::id());
    });
}
