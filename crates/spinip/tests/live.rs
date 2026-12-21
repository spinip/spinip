//! Live checks against a real spinip binary, when there is one on this
//! machine. Skipped otherwise — a crate checkout should not need the CLI.

use spinip::{Client, Section};
use std::path::PathBuf;

fn binary() -> Option<PathBuf> {
    if let Ok(p) = std::env::var("SPINIP_BIN") {
        let p = PathBuf::from(p);
        if p.is_file() {
            return Some(p);
        }
    }
    for dir in std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default()) {
        let candidate = dir.join("spinip");
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}

#[test]
fn the_real_binary_answers_with_parsable_json() {
    let Some(bin) = binary() else {
        eprintln!("no spinip binary on this machine — skipping");
        return;
    };
    let client = Client::with_binary(bin);
    let sections = client.info().expect("spinip info --json parses");
    for section in &sections {
        assert!(
            matches!(section.kind.as_str(), "ranking" | "hosts" | "status"),
            "unexpected section kind: {}",
            section.kind
        );
    }
}

#[test]
fn a_ranking_that_has_no_baseline_says_so_instead_of_guessing() {
    // Not every ranking carries a dns baseline: cachefly's resolver answer
    // is not in its published pool, so there is nothing to compare against.
    // The client must report "no comparison", not divide by zero.
    let json = r#"[{"kind":"ranking","preset":"cachefly","rows":[{"rank":1,"ip":"1.2.3.4","mbps":10.0}]}]"#;
    let sections: Vec<Section> = serde_json::from_str(json).expect("fixture parses");
    assert!(sections[0].baseline.is_none());
    assert!(sections[0].gain().is_none());
}
