//! Rust client for [spinip](https://spinip.github.io/).
//!
//! spinip measures which CDN edge answers fastest *from this machine* and
//! pins that address into `/etc/hosts`. It is a CLI; this crate is a typed
//! view over its machine-readable output — the binary does the measuring,
//! this crate parses the JSON and hands back structs.
//!
//! ```no_run
//! use spinip::Client;
//!
//! let client = Client::new()?;
//! for section in client.check(&["github"])? {
//!     if section.kind == "ranking" {
//!         if let Some(best) = section.rows.first() {
//!             println!("{} → {} at {:.1} Mb/s", section.preset, best.ip, best.mbps.unwrap_or(0.0));
//!         }
//!     }
//! }
//! # Ok::<(), spinip::Error>(())
//! ```

use serde::Deserialize;
use std::fmt;
use std::path::{Path, PathBuf};
use std::process::Command;

/// What can go wrong talking to the binary.
#[derive(Debug)]
pub enum Error {
    /// The `spinip` executable was not found.
    NotFound,
    /// The binary ran but exited non-zero.
    Failed { code: i32, stderr: String },
    /// The output was not the JSON we expected.
    Parse(String),
    /// Spawning or reading the binary failed.
    Io(std::io::Error),
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::NotFound => write!(f, "spinip binary not found (set SPINIP_BIN or put it on PATH)"),
            Error::Failed { code, stderr } => {
                write!(f, "spinip exited with {code}")?;
                if !stderr.trim().is_empty() {
                    write!(f, ": {}", stderr.trim())?;
                }
                Ok(())
            }
            Error::Parse(m) => write!(f, "cannot parse spinip output: {m}"),
            Error::Io(e) => write!(f, "{e}"),
        }
    }
}

impl std::error::Error for Error {}

impl From<std::io::Error> for Error {
    fn from(e: std::io::Error) -> Self {
        Error::Io(e)
    }
}

pub type Result<T> = std::result::Result<T, Error>;

/// One ranked edge address.
#[derive(Debug, Clone, Deserialize)]
pub struct Row {
    pub rank: usize,
    pub ip: String,
    #[serde(default)]
    pub tls_ms: f64,
    #[serde(default)]
    pub ttfb_ms: f64,
    /// Throughput in megabits per second — the unit is Mb/s, not MB/s.
    /// `None` when the host answered without a body: there was nothing to
    /// measure, which is not zero.
    pub mbps: Option<f64>,
    #[serde(default)]
    pub colo: String,
    #[serde(default)]
    pub http: Option<u16>,
    /// Which CDN the address belongs to; only domain tests report it.
    #[serde(default)]
    pub cdn: Option<String>,
}

/// The address the resolver would have given you, measured the same way.
#[derive(Debug, Clone, Deserialize)]
pub struct Baseline {
    pub ip: String,
    #[serde(default)]
    pub tls_ms: f64,
    #[serde(default)]
    pub ttfb_ms: f64,
    #[serde(default)]
    /// The measured bandwidth in Mb/s. `None` when the host answered
    /// without a body — there was nothing to measure, which is not zero.
    pub mbps: Option<f64>,
    #[serde(default)]
    pub colo: String,
    #[serde(default)]
    pub http: Option<u16>,
}

/// A candidate that died, labelled with the layer that dropped it.
#[derive(Debug, Clone, Deserialize)]
pub struct Failure {
    pub ip: String,
    /// `tcp`, `tls` or `http`.
    pub stage: String,
    #[serde(default)]
    pub reason: String,
}

/// A CDN seen in the answer, with how many addresses it owns.
#[derive(Debug, Clone, Deserialize)]
pub struct CdnMatch {
    pub name: String,
    pub count: usize,
}

/// One pinned entry in `/etc/hosts`.
#[derive(Debug, Clone, Deserialize)]
pub struct Pin {
    pub owner: String,
    pub ip: String,
    pub host: String,
}

/// One output section. The CLI streams one section per target; `kind` says
/// which shape it is (`ranking`, `hosts`, `status`).
#[derive(Debug, Clone, Deserialize)]
pub struct Section {
    #[serde(default)]
    pub kind: String,
    #[serde(default)]
    pub preset: String,
    #[serde(default)]
    pub source: String,
    #[serde(default)]
    pub status: Option<String>,
    #[serde(default)]
    pub phase: String,
    #[serde(default)]
    pub outcome: String,
    #[serde(default)]
    pub scanned_at: Option<i64>,
    #[serde(default)]
    pub probed: Option<usize>,
    #[serde(default)]
    pub resolved: Option<usize>,
    /// CDNs serving this target.
    #[serde(default)]
    pub on: Option<Vec<String>>,
    #[serde(default)]
    pub baseline: Option<Baseline>,
    #[serde(default)]
    pub failures: Option<Vec<Failure>>,
    #[serde(default)]
    pub cdn: Option<Vec<CdnMatch>>,
    #[serde(default)]
    pub aliases: Option<Vec<String>>,
    #[serde(default)]
    pub note: Option<String>,
    #[serde(default)]
    pub rows: Vec<Row>,
    #[serde(default)]
    pub pins: Vec<Pin>,
}

impl Section {
    /// Older CLI releases (0.1.x) did not tag sections; the shape still
    /// says which kind it is.
    fn infer_kind(&mut self) {
        if !self.kind.is_empty() {
            return;
        }
        self.kind = if !self.rows.is_empty() || !self.preset.is_empty() {
            "ranking".to_string()
        } else if !self.pins.is_empty() {
            "hosts".to_string()
        } else {
            "status".to_string()
        };
    }

    /// The fastest address in this ranking, if there is one.
    pub fn best(&self) -> Option<&Row> {
        self.rows.first()
    }

    /// How much faster the winner is than the resolver's own answer.
    pub fn gain(&self) -> Option<f64> {
        let base = self.baseline.as_ref()?;
        let best = self.best()?;
        let base_mbps = base.mbps?;
        let best_mbps = best.mbps?;
        if (base_mbps <= 0.0) {
            return None;
        }
        Some(best_mbps / base_mbps)
    }
}

/// A handle on the spinip binary.
#[derive(Debug, Clone)]
pub struct Client {
    bin: PathBuf,
}

impl Client {
    /// Find the binary: `SPINIP_BIN` first, then `PATH`.
    pub fn new() -> Result<Self> {
        if let Ok(p) = std::env::var("SPINIP_BIN") {
            if !p.trim().is_empty() {
                return Ok(Client { bin: PathBuf::from(p) });
            }
        }
        if let Some(p) = which("spinip") {
            return Ok(Client { bin: p });
        }
        Err(Error::NotFound)
    }

    /// Use a specific binary.
    pub fn with_binary(bin: impl Into<PathBuf>) -> Self {
        Client { bin: bin.into() }
    }

    /// The binary this client talks to.
    pub fn binary(&self) -> &Path {
        &self.bin
    }

    /// Run the binary with `--json` and parse what comes back.
    pub fn sections(&self, args: &[&str]) -> Result<Vec<Section>> {
        let mut cmd = Command::new(&self.bin);
        cmd.args(args);
        cmd.arg("--json");
        cmd.stdin(std::process::Stdio::null());
        let out = cmd.output()?;
        if !out.status.success() {
            return Err(Error::Failed {
                code: out.status.code().unwrap_or(-1),
                stderr: String::from_utf8_lossy(&out.stderr).into_owned(),
            });
        }
        let text = String::from_utf8_lossy(&out.stdout);
        let mut sections: Vec<Section> = serde_json::from_str(&text).map_err(|e| {
            let head: String = text.chars().take(200).collect();
            Error::Parse(format!("{e} (got: {head})"))
        })?;
        infer_kinds(&mut sections);
        Ok(sections)
    }

    /// The default verb: replay the cache, probe nothing.
    pub fn info(&self) -> Result<Vec<Section>> {
        self.sections(&["info"])
    }

    /// Measure the given presets or groups (`github`, `cdn`, `code`, …).
    pub fn check(&self, targets: &[&str]) -> Result<Vec<Section>> {
        let mut args = vec!["check"];
        args.extend_from_slice(targets);
        self.sections(&args)
    }

    /// Measure a domain or a URL with a path.
    pub fn test(&self, targets: &[&str]) -> Result<Vec<Section>> {
        let mut args = vec!["test"];
        args.extend_from_slice(targets);
        self.sections(&args)
    }

    /// Pin a hostname to its fastest edge in `/etc/hosts` — the one step
    /// that needs sudo. The targets are hostnames (`github.com`), not
    /// providers: a hosts entry speaks about one name.
    pub fn apply(&self, targets: &[&str]) -> Result<Vec<Section>> {
        let mut args = vec!["apply"];
        args.extend_from_slice(targets);
        self.sections(&args)
    }

    /// What is currently pinned.
    pub fn host(&self) -> Result<Vec<Section>> {
        self.sections(&["host"])
    }
}

/// Fill in the section kind for CLI releases that predate the `kind` tag.
pub fn infer_kinds(sections: &mut [Section]) {
    for section in sections {
        section.infer_kind();
    }
}

/// Find `name` on `PATH`.
pub fn which(name: &str) -> Option<PathBuf> {
    let path = std::env::var_os("PATH")?;
    for dir in std::env::split_paths(&path) {
        let candidate = dir.join(name);
        if candidate.is_file() {
            return Some(candidate);
        }
        if cfg!(windows) {
            let exe = dir.join(format!("{name}.exe"));
            if exe.is_file() {
                return Some(exe);
            }
        }
    }
    None
}
