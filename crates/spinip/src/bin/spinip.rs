//! `cargo install spinip` gives you the spinip CLI.
//!
//! This binary is a launcher: it finds the real executable — already on
//! `PATH`, or downloaded from the GitHub release for this platform — and
//! hands every argument over to it. Nothing about the measurement lives
//! here; the launcher only makes sure the executable exists.

use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::path::{Path, PathBuf};
use std::process::Command;

const API: &str = "https://api.github.com/repos/spinip/spinip/releases/latest";
const DOWNLOAD: &str = "https://github.com/spinip/spinip/releases/download";

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();

    if let Some(bin) = resolve_local() {
        exec(&bin, &args);
    }

    match download() {
        Ok(bin) => exec(&bin, &args),
        Err(e) => {
            eprintln!("spinip: {e}");
            eprintln!("spinip: install it manually from https://spinip.github.io/");
            std::process::exit(127);
        }
    }
}

/// The real binary, if this machine already has one.
fn resolve_local() -> Option<PathBuf> {
    if let Ok(p) = std::env::var("SPINIP_BIN") {
        let p = PathBuf::from(p);
        if p.is_file() {
            return Some(p);
        }
    }
    let self_exe = std::env::current_exe().ok();
    // Keep looking: the launcher itself may sit earlier on PATH than the
    // real executable, and using it would loop forever.
    for candidate in find_on_path("spinip") {
        if let Some(a) = &self_exe {
            if same_file(a, &candidate) {
                continue;
            }
        }
        return Some(candidate);
    }
    None
}

fn find_on_path(name: &str) -> Vec<PathBuf> {
    let mut found = Vec::new();
    let Some(path) = std::env::var_os("PATH") else {
        return found;
    };
    for dir in std::env::split_paths(&path) {
        let candidate = dir.join(name);
        if candidate.is_file() {
            found.push(candidate);
        }
        if cfg!(windows) {
            let exe = dir.join(format!("{name}.exe"));
            if exe.is_file() {
                found.push(exe);
            }
        }
    }
    found
}

fn same_file(a: &Path, b: &Path) -> bool {
    match (a.canonicalize(), b.canonicalize()) {
        (Ok(a), Ok(b)) => a == b,
        _ => a == b,
    }
}

/// Fetch the release asset for this platform and verify its checksum.
fn download() -> Result<PathBuf, String> {
    let version = std::env::var("SPINIP_VERSION").unwrap_or_else(|_| "latest".to_string());

    let (tag, assets) = if version == "latest" {
        let release: Release = get_json(API)?;
        let names: Vec<String> = release.assets.into_iter().map(|a| a.name).collect();
        (release.tag_name, names)
    } else {
        let tag = if version.starts_with('v') {
            version.clone()
        } else {
            format!("v{version}")
        };
        // A pinned version skips the asset listing: the download itself
        // reports a missing asset.
        (tag, Vec::new())
    };

    let targets = platform_targets().ok_or_else(|| {
        format!("spinip has no release for {} {}", std::env::consts::OS, std::env::consts::ARCH)
    })?;
    // The release assets are named after the version without the "v".
    let version = tag.trim_start_matches('v');
    let file_names: Vec<String> = targets
        .iter()
        .map(|t| {
            if cfg!(windows) {
                format!("spinip-{}-{}.exe", version, t)
            } else {
                format!("spinip-{}-{}", version, t)
            }
        })
        .collect();

    // With the release in hand, pick the asset that exists; with a pinned
    // version there is no list, so the download itself decides.
    let file_name = if assets.is_empty() {
        file_names[0].clone()
    } else {
        file_names
            .iter()
            .find(|f| assets.iter().any(|a| a == *f))
            .cloned()
            .ok_or_else(|| {
                format!(
                    "release {tag} has none of {} yet (assets: {})",
                    file_names.join(", "),
                    assets.join(", ")
                )
            })?
    };

    let dir = cache_dir().join(tag.trim_start_matches('v'));
    std::fs::create_dir_all(&dir).map_err(|e| format!("cannot create {}: {e}", dir.display()))?;
    let bin = dir.join(if cfg!(windows) { "spinip.exe" } else { "spinip" });

    if bin.is_file() {
        return Ok(bin);
    }

    let url = format!("{DOWNLOAD}/{tag}/{file_name}");
    let bytes = get_bytes(&url)?;
    let sum_url = format!("{url}.sha256");
    let sums = get_bytes(&sum_url)?;
    let sums = String::from_utf8_lossy(&sums);
    let expected = sums.split_whitespace().next().unwrap_or("").to_ascii_lowercase();
    let actual = hex(&Sha256::digest(&bytes));
    if expected.is_empty() {
        return Err(format!("no checksum in {sum_url}"));
    }
    if expected != actual {
        return Err(format!("checksum mismatch for {file_name}"));
    }

    std::fs::write(&bin, &bytes).map_err(|e| format!("cannot write {}: {e}", bin.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mut perms = std::fs::metadata(&bin).map_err(|e| e.to_string())?.permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(&bin, perms).map_err(|e| e.to_string())?;
    }
    Ok(bin)
}

/// The release asset names for this platform, best first.
///
/// Linux publishes two flavours: a statically linked musl build and a glibc
/// one. The musl build is static, so it runs on any Linux — glibc systems
/// included — and on musl systems the glibc build would not.
fn platform_targets() -> Option<Vec<String>> {
    let arch = match std::env::consts::ARCH {
        "x86_64" => "x86_64",
        "aarch64" => "aarch64",
        _ => return None,
    };
    let os = match std::env::consts::OS {
        "linux" => return Some(vec![format!("{arch}-linux-musl"), format!("{arch}-linux-gnu")]),
        "macos" => "macos",
        "windows" => "windows",
        _ => return None,
    };
    Some(vec![format!("{arch}-{os}")])
}

fn cache_dir() -> PathBuf {
    if let Ok(dir) = std::env::var("XDG_CACHE_HOME") {
        if !dir.trim().is_empty() {
            return PathBuf::from(dir).join("spinip");
        }
    }
    let home = std::env::var("HOME").unwrap_or_else(|_| ".".to_string());
    if cfg!(target_os = "macos") {
        PathBuf::from(home).join("Library/Caches/spinip")
    } else {
        PathBuf::from(home).join(".cache/spinip")
    }
}

#[derive(Deserialize)]
struct Release {
    tag_name: String,
    #[serde(default)]
    assets: Vec<Asset>,
}

#[derive(Deserialize)]
struct Asset {
    name: String,
}

fn get_json<T: for<'de> Deserialize<'de>>(url: &str) -> Result<T, String> {
    let bytes = get_bytes(url)?;
    serde_json::from_slice(&bytes).map_err(|e| format!("cannot parse {url}: {e}"))
}

fn get_bytes(url: &str) -> Result<Vec<u8>, String> {
    let mut resp = ureq::get(url)
        .header("User-Agent", "spinip-launcher")
        .call()
        .map_err(|e| format!("GET {url} failed: {e}"))?;
    resp.body_mut()
        .read_to_vec()
        .map_err(|e| format!("cannot read {url}: {e}"))
}

fn hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

/// Replace this process with the real binary so signals and exit codes
/// pass straight through.
fn exec(bin: &Path, args: &[String]) -> ! {
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        let err = Command::new(bin).args(args).exec();
        eprintln!("spinip: cannot run {}: {err}", bin.display());
        std::process::exit(127);
    }
    #[cfg(not(unix))]
    {
        match Command::new(bin).args(args).status() {
            Ok(status) => std::process::exit(status.code().unwrap_or(1)),
            Err(e) => {
                eprintln!("spinip: cannot run {}: {e}", bin.display());
                std::process::exit(127);
            }
        }
    }
}
