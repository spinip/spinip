//! Parsing is the whole contract of this crate: the CLI owns the
//! measurement, the client owns the shape of the answer.

use spinip::Section;

const FIXTURE: &str = r#"[
  {
    "kind": "ranking",
    "preset": "github",
    "source": "preset",
    "status": "ok",
    "scanned_at": 1766300000,
    "probed": 151,
    "resolved": 4,
    "on": ["github"],
    "baseline": {
      "ip": "20.27.163.208",
      "tls_ms": 118.4,
      "ttfb_ms": 131.0,
      "mbps": 8.0,
      "colo": "SIN",
      "http": 200
    },
    "failures": [
      { "ip": "20.27.163.209", "stage": "tls", "reason": "certificate does not cover the SNI" }
    ],
    "cdn": null,
    "aliases": null,
    "note": null,
    "rows": [
      { "rank": 1, "ip": "20.247.166.65", "tls_ms": 96.2, "ttfb_ms": 104.0, "mbps": 11.2, "colo": "SIN", "http": 200, "cdn": null },
      { "rank": 2, "ip": "20.27.163.210", "tls_ms": 110.0, "ttfb_ms": 118.0, "mbps": 9.4, "colo": "SIN", "http": 200, "cdn": null }
    ]
  },
  {
    "kind": "status",
    "phase": "check",
    "outcome": "untouched",
    "note": null
  },
  {
    "kind": "hosts",
    "phase": "hosts",
    "outcome": "written",
    "note": "resolver cache flushed",
    "pins": [ { "owner": "github", "ip": "20.247.166.65", "host": "github.com" } ]
  }
]"#;

#[test]
fn sections_parse_into_their_kinds() {
    let sections: Vec<Section> = serde_json::from_str(FIXTURE).expect("fixture parses");
    assert_eq!(sections.len(), 3);
    assert_eq!(sections[0].kind, "ranking");
    assert_eq!(sections[1].kind, "status");
    assert_eq!(sections[2].kind, "hosts");
}

#[test]
fn the_fastest_row_comes_first_with_its_baseline() {
    let sections: Vec<Section> = serde_json::from_str(FIXTURE).expect("fixture parses");
    let ranking = &sections[0];
    let best = ranking.best().expect("a best row");
    assert_eq!(best.ip, "20.247.166.65");
    assert_eq!(best.rank, 1);
    assert_eq!(best.mbps, Some(11.2));
    let baseline = ranking.baseline.as_ref().expect("a baseline");
    assert_eq!(baseline.mbps, Some(8.0));
}

#[test]
fn gain_is_the_pinned_address_over_the_resolvers_own() {
    let sections: Vec<Section> = serde_json::from_str(FIXTURE).expect("fixture parses");
    let gain = sections[0].gain().expect("a gain");
    assert!((gain - 1.4).abs() < 0.001, "gain was {gain}");
}

#[test]
fn a_dead_candidate_carries_the_layer_that_dropped_it() {
    let sections: Vec<Section> = serde_json::from_str(FIXTURE).expect("fixture parses");
    let failures = sections[0].failures.as_ref().expect("failures");
    assert_eq!(failures.len(), 1);
    assert_eq!(failures[0].stage, "tls");
    assert!(failures[0].reason.contains("certificate"));
}

#[test]
fn pins_say_what_is_written_into_the_hosts_file() {
    let sections: Vec<Section> = serde_json::from_str(FIXTURE).expect("fixture parses");
    assert_eq!(sections[2].pins.len(), 1);
    assert_eq!(sections[2].pins[0].host, "github.com");
    assert_eq!(sections[2].pins[0].ip, "20.247.166.65");
}

#[test]
fn an_untagged_section_is_recognised_by_its_shape() {
    // CLI 0.1.x did not tag sections; the shape still says which kind it
    // is, so the client keeps working against an older binary.
    let mut sections: Vec<Section> = serde_json::from_str(
        r#"[{"preset":"github","rows":[{"rank":1,"ip":"1.2.3.4","mbps":10.0}]},
            {"phase":"hosts","outcome":"untouched"},
            {"phase":"hosts","pins":[{"owner":"github","ip":"1.2.3.4","host":"github.com"}]}]"#,
    )
    .expect("fixture parses");
    spinip::infer_kinds(&mut sections);
    assert_eq!(sections[0].kind, "ranking");
    assert_eq!(sections[1].kind, "status");
    assert_eq!(sections[2].kind, "hosts");
}
