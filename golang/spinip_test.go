package spinip

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

const fixture = `[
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
      "ip": "20.27.163.208", "tls_ms": 118.4, "ttfb_ms": 131.0,
      "mbps": 8.0, "colo": "SIN", "http": 200
    },
    "failures": [
      { "ip": "20.27.163.209", "stage": "tls", "reason": "certificate does not cover the SNI" }
    ],
    "rows": [
      { "rank": 1, "ip": "20.247.166.65", "tls_ms": 96.2, "ttfb_ms": 104.0, "mbps": 11.2, "colo": "SIN", "http": 200 },
      { "rank": 2, "ip": "20.27.163.210", "tls_ms": 110.0, "ttfb_ms": 118.0, "mbps": 9.4, "colo": "SIN", "http": 200 }
    ]
  },
  { "kind": "status", "phase": "check", "outcome": "untouched" },
  { "kind": "hosts", "phase": "hosts", "outcome": "written", "note": "resolver cache flushed",
    "pins": [ { "owner": "github", "ip": "20.247.166.65", "host": "github.com" } ] }
]`

func TestSectionsParseIntoTheirKinds(t *testing.T) {
	var sections []Section
	if err := json.Unmarshal([]byte(fixture), &sections); err != nil {
		t.Fatalf("fixture parses: %v", err)
	}
	if len(sections) != 3 {
		t.Fatalf("want 3 sections, got %d", len(sections))
	}
	if sections[0].Kind != "ranking" || sections[1].Kind != "status" || sections[2].Kind != "hosts" {
		t.Fatalf("unexpected kinds: %v %v %v", sections[0].Kind, sections[1].Kind, sections[2].Kind)
	}
}

func TestBestAndGain(t *testing.T) {
	var sections []Section
	if err := json.Unmarshal([]byte(fixture), &sections); err != nil {
		t.Fatalf("fixture parses: %v", err)
	}
	best := sections[0].Best()
	if best == nil || best.IP != "20.247.166.65" {
		t.Fatalf("unexpected best: %+v", best)
	}
	gain, ok := sections[0].Gain()
	if !ok {
		t.Fatal("want a gain")
	}
	if gain < 1.39 || gain > 1.41 {
		t.Fatalf("gain was %v, want ~1.4", gain)
	}
}

func TestARankingWithoutABaselineHasNoGain(t *testing.T) {
	// cachefly's resolver answer is not in its published pool, so there is
	// nothing to compare against — say so instead of dividing by zero.
	var sections []Section
	raw := `[{"kind":"ranking","preset":"cachefly","rows":[{"rank":1,"ip":"1.2.3.4","mbps":10.0}]}]`
	if err := json.Unmarshal([]byte(raw), &sections); err != nil {
		t.Fatalf("fixture parses: %v", err)
	}
	if _, ok := sections[0].Gain(); ok {
		t.Fatal("want no gain without a baseline")
	}
}

func TestTheRealBinaryAnswersWithParsableJSON(t *testing.T) {
	bin := findBinary(t)
	if bin == "" {
		t.Log("no spinip binary on this machine — skipping")
		return
	}
	client := NewWithBinary(bin)
	sections, err := client.Info()
	if err != nil {
		t.Fatalf("spinip info --json: %v", err)
	}
	for _, s := range sections {
		switch s.Kind {
		case "ranking", "hosts", "status":
		default:
			t.Fatalf("unexpected section kind: %q", s.Kind)
		}
	}
}

func findBinary(t *testing.T) string {
	t.Helper()
	if p := os.Getenv("SPINIP_BIN"); p != "" {
		if _, err := os.Stat(p); err == nil {
			return p
		}
	}
	if p, err := exec.LookPath("spinip"); err == nil {
		return p
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return ""
	}
	candidate := filepath.Join(home, ".local", "bin", "spinip")
	if _, err := os.Stat(candidate); err == nil {
		return candidate
	}
	return ""
}
