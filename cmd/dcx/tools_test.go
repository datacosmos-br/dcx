package main

import (
	"archive/tar"
	"archive/zip"
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
)

const oversized = 256<<20 + 1

type zeros struct{}

func (zeros) Read(p []byte) (int, error) {
	clear(p)
	return len(p), nil
}

func check(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func tarGz(t *testing.T, name string, content io.Reader, size int64) []byte {
	t.Helper()
	var buf bytes.Buffer
	gz := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gz)
	check(t, tw.WriteHeader(&tar.Header{Name: name, Typeflag: tar.TypeReg, Mode: 0o755, Size: size}))
	_, err := io.CopyN(tw, content, size)
	check(t, err)
	check(t, tw.Close())
	check(t, gz.Close())
	return buf.Bytes()
}

func zipped(t *testing.T, name string, content io.Reader, size int64) []byte {
	t.Helper()
	var buf bytes.Buffer
	zw := zip.NewWriter(&buf)
	w, err := zw.Create(name)
	check(t, err)
	_, err = io.CopyN(w, content, size)
	check(t, err)
	check(t, zw.Close())
	return buf.Bytes()
}

// installHome serves archive and writes a tools.yaml that expects checksum for
// it. It returns the path the tool installs to.
func installHome(t *testing.T, archive []byte, checksum string) string {
	t.Helper()
	return installHomeFrom(t, detectPlatform(), checksum, func(w http.ResponseWriter, _ *http.Request) {
		w.Write(archive)
	})
}

// installHomeFrom is installHome for a given platform and download handler.
func installHomeFrom(t *testing.T, platform, checksum string, handler http.HandlerFunc) string {
	t.Helper()
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)

	home := t.TempDir()
	t.Setenv("DCX_HOME", home)
	check(t, os.Mkdir(filepath.Join(home, "etc"), 0o755))
	config := fmt.Sprintf(`settings:
  verify_checksum: true
  retry_count: 2
  timeout: 1
tools:
  demo:
    version: "1.0.0"
    extract: tar.gz
    urls:
      %s: "%s/demo.tar.gz"
    sha256:
      %s: "%s"
`, platform, server.URL, platform, checksum)
	check(t, os.WriteFile(filepath.Join(home, "etc", "tools.yaml"), []byte(config), 0o644))
	return filepath.Join(home, "bin", "demo")
}

func TestToolsInstallVerifiesChecksum(t *testing.T) {
	archive := tarGz(t, "demo", strings.NewReader("tool"), 4)
	sum := sha256.Sum256(archive)

	for name, tc := range map[string]struct {
		checksum string
		wantErr  string
	}{
		"match":    {hex.EncodeToString(sum[:]), ""},
		"mismatch": {strings.Repeat("0", 64), "checksum mismatch"},
		"missing":  {"", "no sha256"},
	} {
		t.Run(name, func(t *testing.T) {
			dest := installHome(t, archive, tc.checksum)
			err := toolsInstall("demo", false)
			if tc.wantErr == "" {
				check(t, err)
				if !isExecutable(dest) {
					t.Fatalf("%s is not executable", dest)
				}
				return
			}
			if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
				t.Fatalf("got error %v, want %q", err, tc.wantErr)
			}
			if _, err := os.Stat(dest); !os.IsNotExist(err) {
				t.Fatalf("%s was installed", dest)
			}
		})
	}
}

func TestToolsInstallRejectsUnknownTool(t *testing.T) {
	bin := filepath.Dir(installHome(t, nil, ""))
	check(t, os.Mkdir(bin, 0o755))
	check(t, os.WriteFile(filepath.Join(bin, "other"), nil, 0o755))

	if err := toolsInstall("other", false); err == nil || !strings.Contains(err.Error(), "unknown tool") {
		t.Fatalf("got error %v, want unknown tool", err)
	}
}

func TestExtractRejectsOversizedBinary(t *testing.T) {
	for name, tc := range map[string]struct {
		archive []byte
		extract func(archive, binaryName, dest string) error
	}{
		"tar.gz": {tarGz(t, "demo", zeros{}, oversized), extractFromTarGz},
		"zip":    {zipped(t, "demo", zeros{}, oversized), extractFromZip},
	} {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			archive := filepath.Join(dir, "archive")
			dest := filepath.Join(dir, "demo")
			check(t, os.WriteFile(archive, tc.archive, 0o644))
			check(t, os.WriteFile(dest, []byte("installed"), 0o755))

			if err := tc.extract(archive, "demo", dest); err == nil {
				t.Error("oversized binary was accepted")
			}
			if got, err := os.Stat(dest); err != nil || got.Size() != int64(len("installed")) {
				t.Errorf("existing binary was not preserved: %v %v", got, err)
			}
			if entries, _ := os.ReadDir(dir); len(entries) != 2 {
				t.Errorf("temporary files left behind: %v", entries)
			}
		})
	}
}

func TestToolsFetchVerifiesOtherPlatforms(t *testing.T) {
	const platform = "windows-amd64"
	archive := tarGz(t, "demo.exe", strings.NewReader("tool"), 4)
	sum := sha256.Sum256(archive)

	for name, tc := range map[string]struct {
		platform, checksum, wantErr string
	}{
		"match":       {platform, hex.EncodeToString(sum[:]), ""},
		"mismatch":    {platform, strings.Repeat("0", 64), "checksum mismatch"},
		"no releases": {"plan9-386", hex.EncodeToString(sum[:]), "no tools"},
	} {
		t.Run(name, func(t *testing.T) {
			installHomeFrom(t, platform, tc.checksum, func(w http.ResponseWriter, _ *http.Request) {
				w.Write(archive)
			})
			dir := filepath.Join(t.TempDir(), "out")
			err := toolsFetch(tc.platform, dir, nil)
			entries, readErr := os.ReadDir(dir)
			if tc.wantErr == "" {
				check(t, err)
				check(t, readErr)
				if len(entries) != 1 || entries[0].Name() != "demo.exe" {
					t.Fatalf("got %v, want only demo.exe", entries)
				}
				return
			}
			if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
				t.Fatalf("got error %v, want %q", err, tc.wantErr)
			}
			if len(entries) != 0 || (readErr != nil && !os.IsNotExist(readErr)) {
				t.Fatalf("files left behind: %v %v", entries, readErr)
			}
		})
	}
}

func TestDownloadUsesRetryCountAndTimeout(t *testing.T) {
	archive := tarGz(t, "demo", strings.NewReader("tool"), 4)
	sum := sha256.Sum256(archive)

	var requests atomic.Int32
	installHomeFrom(t, detectPlatform(), hex.EncodeToString(sum[:]), func(w http.ResponseWriter, r *http.Request) {
		if requests.Add(1) == 1 {
			<-r.Context().Done()
			return
		}
		w.Write(archive)
	})

	check(t, toolsInstall("demo", false))
	if got := requests.Load(); got != 2 {
		t.Fatalf("got %d requests, want 2", got)
	}
}
