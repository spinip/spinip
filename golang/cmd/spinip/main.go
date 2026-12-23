// Command spinip installs and runs the spinip CLI.
//
// `go install github.com/spinip/spinip/golang/cmd/spinip@latest` puts this
// launcher on your PATH. It finds the real executable — already installed, or
// downloaded from the GitHub release for this platform — and hands every
// argument over to it.
package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
)

const (
	api      = "https://api.github.com/repos/spinip/spinip/releases/latest"
	download = "https://github.com/spinip/spinip/releases/download"
)

func main() {
	args := os.Args[1:]

	if bin := resolveLocal(); bin != "" {
		run(bin, args)
	}

	bin, err := downloadBinary()
	if err != nil {
		fmt.Fprintf(os.Stderr, "spinip: %v\n", err)
		fmt.Fprintln(os.Stderr, "spinip: install it manually from https://spinip.github.io/")
		os.Exit(127)
	}
	run(bin, args)
}

// resolveLocal finds an executable spinip that is not this launcher.
func resolveLocal() string {
	if p := strings.TrimSpace(os.Getenv("SPINIP_BIN")); p != "" {
		if isFile(p) {
			return p
		}
	}
	self, err := os.Executable()
	if err != nil {
		self = ""
	}
	// Keep looking: the launcher itself may sit earlier on PATH than the
	// real executable, and using it would loop forever.
	for _, p := range lookPathAll("spinip") {
		if self == "" || !sameFile(p, self) {
			return p
		}
	}
	return ""
}

// lookPathAll returns every match for name on PATH, in order.
func lookPathAll(name string) []string {
	var found []string
	for _, dir := range filepath.SplitList(os.Getenv("PATH")) {
		candidate := filepath.Join(dir, name)
		if isFile(candidate) {
			found = append(found, candidate)
		}
		if runtime.GOOS == "windows" {
			exe := filepath.Join(dir, name+".exe")
			if isFile(exe) {
				found = append(found, exe)
			}
		}
	}
	return found
}

func downloadBinary() (string, error) {
	version := os.Getenv("SPINIP_VERSION")
	if version == "" {
		version = "latest"
	}

	tag := version
	assets := []string{}
	if version == "latest" {
		release, err := fetchRelease()
		if err != nil {
			return "", err
		}
		tag = release.TagName
		for _, a := range release.Assets {
			assets = append(assets, a.Name)
		}
	} else if !strings.HasPrefix(tag, "v") {
		tag = "v" + tag
	}

	targets, ok := platformTargets()
	if !ok {
		return "", fmt.Errorf("spinip has no release for %s %s", runtime.GOOS, runtime.GOARCH)
	}
	// The release assets are named after the version without the "v".
	var fileNames []string
	for _, t := range targets {
		name := fmt.Sprintf("spinip-%s-%s", strings.TrimPrefix(tag, "v"), t)
		if runtime.GOOS == "windows" {
			name += ".exe"
		}
		fileNames = append(fileNames, name)
	}
	fileName := fileNames[0]
	if len(assets) > 0 {
		fileName = ""
		for _, name := range fileNames {
			for _, a := range assets {
				if a == name {
					fileName = name
					break
				}
			}
			if fileName != "" {
				break
			}
		}
		if fileName == "" {
			return "", fmt.Errorf("release %s has none of %v yet", tag, fileNames)
		}
	}

	dir := filepath.Join(cacheDir(), strings.TrimPrefix(tag, "v"))
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return "", fmt.Errorf("cannot create %s: %w", dir, err)
	}
	bin := filepath.Join(dir, "spinip")
	if runtime.GOOS == "windows" {
		bin += ".exe"
	}
	if isFile(bin) {
		return bin, nil
	}

	url := fmt.Sprintf("%s/%s/%s", download, tag, fileName)
	data, err := fetch(url)
	if err != nil {
		return "", err
	}
	sums, err := fetch(url + ".sha256")
	if err != nil {
		return "", err
	}
	expected := strings.ToLower(strings.Fields(string(sums))[0])
	sum := sha256.Sum256(data)
	if expected == "" || expected != hex.EncodeToString(sum[:]) {
		return "", fmt.Errorf("checksum mismatch for %s", fileName)
	}
	if err := os.WriteFile(bin, data, 0o755); err != nil {
		return "", fmt.Errorf("cannot write %s: %w", bin, err)
	}
	return bin, nil
}

type release struct {
	TagName string `json:"tag_name"`
	Assets  []struct {
		Name string `json:"name"`
	} `json:"assets"`
}

func fetchRelease() (*release, error) {
	body, err := fetch(api)
	if err != nil {
		return nil, err
	}
	var r release
	if err := json.Unmarshal(body, &r); err != nil {
		return nil, fmt.Errorf("cannot parse %s: %w", api, err)
	}
	return &r, nil
}

func fetch(url string) ([]byte, error) {
	req, err := http.NewRequest(http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "spinip-launcher")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil, fmt.Errorf("GET %s failed: %w", url, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("GET %s: %s", url, resp.Status)
	}
	return io.ReadAll(resp.Body)
}

// platformTargets maps the Go target to release asset names, best first.
//
// Linux publishes two flavours: a statically linked musl build and a glibc
// one. The musl build is static, so it runs on any Linux — glibc systems
// included — and on musl systems the glibc build would not.
func platformTargets() ([]string, bool) {
	var arch string
	switch runtime.GOARCH {
	case "amd64":
		arch = "x86_64"
	case "arm64":
		arch = "aarch64"
	default:
		return nil, false
	}
	var os string
	switch runtime.GOOS {
	case "linux":
		return []string{arch + "-linux-musl", arch + "-linux-gnu"}, true
	case "darwin":
		os = "macos"
	case "windows":
		os = "windows"
	default:
		return nil, false
	}
	return []string{arch + "-" + os}, true
}

func cacheDir() string {
	if dir := strings.TrimSpace(os.Getenv("XDG_CACHE_HOME")); dir != "" {
		return filepath.Join(dir, "spinip")
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return ".spinip-cache"
	}
	if runtime.GOOS == "darwin" {
		return filepath.Join(home, "Library", "Caches", "spinip")
	}
	return filepath.Join(home, ".cache", "spinip")
}

func isFile(path string) bool {
	info, err := os.Stat(path)
	return err == nil && !info.IsDir()
}

func sameFile(a, b string) bool {
	ca, err1 := filepath.EvalSymlinks(a)
	cb, err2 := filepath.EvalSymlinks(b)
	if err1 == nil && err2 == nil {
		return ca == cb
	}
	return a == b
}

// run hands over to the real binary and leaves with its exit code. It must
// not return: the caller would otherwise fall through to the download path.
func run(bin string, args []string) {
	cmd := exec.Command(bin, args...)
	cmd.Stdin = os.Stdin
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		var exitErr *exec.ExitError
		if ok := asExitError(err, &exitErr); ok {
			os.Exit(exitErr.ExitCode())
		}
		fmt.Fprintf(os.Stderr, "spinip: cannot run %s: %v\n", bin, err)
		os.Exit(127)
	}
	os.Exit(0)
}

func asExitError(err error, target **exec.ExitError) bool {
	e, ok := err.(*exec.ExitError)
	if ok {
		*target = e
	}
	return ok
}
