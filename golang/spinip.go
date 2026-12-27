// Package spinip is a Go client for spinip — it ranks CDN edge IPs by real
// throughput and pins the fastest one into /etc/hosts.
//
// The CLI does the measuring; this package runs `spinip … --json` and parses
// the answer. There is one implementation of the measurement and one source
// of truth for the numbers.
//
//	client := spinip.New()
//	sections, err := client.Check("github")
//	for _, s := range sections {
//		if s.Kind != "ranking" {
//			continue
//		}
//		if best := s.Best(); best != nil {
//			fmt.Printf("%s → %s %.1f Mb/s\n", s.Preset, best.IP, best.Mbps)
//		}
//	}
package spinip

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

// Section is one output section. The CLI streams one section per target and
// Kind says which shape it is: "ranking", "hosts" or "status".
type Section struct {
	Kind      string     `json:"kind"`
	Preset    string     `json:"preset"`
	Source    string     `json:"source"`
	Status    string     `json:"status"`
	Phase     string     `json:"phase"`
	Outcome   string     `json:"outcome"`
	ScannedAt int64      `json:"scanned_at"`
	Probed    int        `json:"probed"`
	Resolved  int        `json:"resolved"`
	On        []string   `json:"on"`
	Baseline  *Baseline  `json:"baseline"`
	Failures  []Failure  `json:"failures"`
	CDN       []CDNMatch `json:"cdn"`
	Aliases   []string   `json:"aliases"`
	Note      string     `json:"note"`
	Rows      []Row      `json:"rows"`
	Pins      []Pin      `json:"pins"`
}

// Row is one ranked edge address.
type Row struct {
	Rank   int     `json:"rank"`
	IP     string  `json:"ip"`
	TLSms  float64 `json:"tls_ms"`
	TTFBms float64 `json:"ttfb_ms"`
	// Mbits is throughput in megabits per second — Mb/s, not MB/s.
	// Mbits is nil when the host answered without a body: there was
	// nothing to measure, which is not zero.
	Mbits *float64 `json:"mbps"`
	Colo  string  `json:"colo"`
	HTTP  int     `json:"http"`
	CDN   string  `json:"cdn"`
}

// Baseline is the address the resolver would have given you, measured the
// same way, so pinned-vs-default reads as one comparison.
type Baseline struct {
	IP     string  `json:"ip"`
	TLSms  float64 `json:"tls_ms"`
	TTFBms float64 `json:"ttfb_ms"`
	Mbits  *float64 `json:"mbps"`
	Colo   string  `json:"colo"`
	HTTP   int     `json:"http"`
	// CDN is which provider's published range the resolver's answer falls in.
	CDN string `json:"cdn"`
}

// Failure is a candidate that died, labelled with the layer that dropped it.
type Failure struct {
	IP     string `json:"ip"`
	Stage  string `json:"stage"`
	Reason string `json:"reason"`
}

// CDNMatch is a CDN seen in the answer, with how many addresses it owns.
type CDNMatch struct {
	Name  string `json:"name"`
	Count int    `json:"count"`
}

// Pin is one pinned entry in /etc/hosts.
type Pin struct {
	Owner string `json:"owner"`
	IP    string `json:"ip"`
	Host  string `json:"host"`
}

// inferKind fills in the section kind for CLI releases that predate the
// "kind" tag: the shape still says which kind it is.
func (s *Section) inferKind() {
	if s.Kind != "" {
		return
	}
	switch {
	case len(s.Rows) > 0 || s.Preset != "":
		s.Kind = "ranking"
	case len(s.Pins) > 0:
		s.Kind = "hosts"
	default:
		s.Kind = "status"
	}
}

// Best returns the fastest address in a ranking, or nil.
func (s Section) Best() *Row {
	if len(s.Rows) == 0 {
		return nil
	}
	return &s.Rows[0]
}

// Gain reports how much faster the winner is than the resolver's own answer.
// The second value is false when there is no baseline to compare against.
func (s Section) Gain() (float64, bool) {
	best := s.Best()
	if best == nil || s.Baseline == nil || s.Baseline.Mbits == nil || *s.Baseline.Mbits <= 0 ||
		best.Mbits == nil {
		return 0, false
	}
	return *best.Mbits / *s.Baseline.Mbits, true
}

// Client talks to one spinip binary.
type Client struct {
	Bin string
}

// New finds the binary: SPINIP_BIN first, then PATH.
func New() (*Client, error) {
	if p := strings.TrimSpace(os.Getenv("SPINIP_BIN")); p != "" {
		return &Client{Bin: p}, nil
	}
	p, err := exec.LookPath("spinip")
	if err != nil {
		return nil, fmt.Errorf("spinip binary not found (set SPINIP_BIN or put it on PATH): %w", err)
	}
	return &Client{Bin: p}, nil
}

// NewWithBinary uses a specific binary.
func NewWithBinary(path string) *Client { return &Client{Bin: path} }

// Sections runs the binary with --json and parses what comes back.
func (c *Client) Sections(args ...string) ([]Section, error) {
	cmd := exec.Command(c.Bin, append(args, "--json")...)
	cmd.Stdin = nil
	out, err := cmd.Output()
	if err != nil {
		var exitErr *exec.ExitError
		if ok := asExitError(err, &exitErr); ok {
			return nil, fmt.Errorf("spinip exited with %d: %s",
				exitErr.ExitCode(), strings.TrimSpace(string(exitErr.Stderr)))
		}
		return nil, err
	}
	var sections []Section
	if err := json.Unmarshal(out, &sections); err != nil {
		head := string(out)
		if len(head) > 200 {
			head = head[:200]
		}
		return nil, fmt.Errorf("cannot parse spinip output: %w (got: %s)", err, head)
	}
	for i := range sections {
		sections[i].inferKind()
	}
	return sections, nil
}

// Info replays the cache; it probes nothing.
func (c *Client) Info() ([]Section, error) { return c.Sections("info") }

// Check measures the given presets or groups (github, cdn, code, …).
func (c *Client) Check(targets ...string) ([]Section, error) {
	return c.Sections(append([]string{"check"}, targets...)...)
}

// Test measures a domain, or a URL with a path.
func (c *Client) Test(targets ...string) ([]Section, error) {
	return c.Sections(append([]string{"test"}, targets...)...)
}

// Apply pins a hostname to its fastest edge in /etc/hosts — the one step
// that needs sudo. The targets are hostnames, not providers: a hosts entry
// speaks about one name.
func (c *Client) Apply(targets ...string) ([]Section, error) {
	return c.Sections(append([]string{"apply"}, targets...)...)
}

// Host lists what is currently pinned.
func (c *Client) Host() ([]Section, error) { return c.Sections("host") }

func asExitError(err error, target **exec.ExitError) bool {
	e, ok := err.(*exec.ExitError)
	if ok {
		*target = e
	}
	return ok
}

// LookPathIn is a small helper for callers that want to check a specific
// directory before falling back to PATH.
func LookPathIn(dir, name string) (string, bool) {
	candidate := filepath.Join(dir, name)
	if info, err := os.Stat(candidate); err == nil && !info.IsDir() {
		return candidate, true
	}
	return "", false
}
