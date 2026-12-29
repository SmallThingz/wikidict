use std::{ffi::OsString, path::PathBuf, process::ExitCode};

#[cfg(target_os = "linux")]
mod window;

const USAGE: &str = "Usage: wikidict-native-desktop [--] EDITION_DIRECTORY";

fn edition(args: impl IntoIterator<Item = OsString>) -> Result<Option<PathBuf>, &'static str> {
    let mut args = args.into_iter();
    let first = args.next().ok_or("an installed edition directory is required")?;
    let path = if first == "--" {
        args.next().ok_or("expected an edition directory after --")?
    } else if first == "--help" || first == "-h" {
        return if args.next().is_none() { Ok(None) } else { Err("unexpected arguments after help") };
    } else {
        first
    };
    if args.next().is_some() {
        return Err("expected exactly one edition directory");
    }
    if path.to_str().is_none_or(str::is_empty) {
        return Err("the dictionary reader requires a nonempty UTF-8 edition path");
    }
    Ok(Some(path.into()))
}

fn main() -> ExitCode {
    let path = match edition(std::env::args_os().skip(1)) {
        Ok(Some(path)) => path,
        Ok(None) => {
            println!("{USAGE}");
            return ExitCode::SUCCESS;
        }
        Err(err) => {
            eprintln!("{err}\n{USAGE}");
            return ExitCode::from(2);
        }
    };
    #[cfg(target_os = "linux")]
    match window::run(path) {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("wikidict-native-desktop: {err}");
            ExitCode::FAILURE
        }
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = path;
        eprintln!("This native-ui desktop host requires Linux and GTK 4.10 or newer.");
        ExitCode::FAILURE
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn edition_argument_is_not_an_edition_code_or_a_guessed_parent_directory() {
        let parse = |items: &[&str]| edition(items.iter().map(OsString::from));
        assert_eq!(parse(&["./日本 語"]), Ok(Some("./日本 語".into())));
        assert_eq!(parse(&["--", "--help"]), Ok(Some("--help".into())));
        assert_eq!(parse(&["--help"]), Ok(None));
        for bad in [&[][..], &[""], &["--"], &["a", "b"], &["--help", "extra"]] {
            assert!(parse(bad).is_err());
        }
    }
}
