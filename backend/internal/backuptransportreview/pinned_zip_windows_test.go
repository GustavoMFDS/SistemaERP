//go:build windows

package backuptransportreview

import (
	"archive/zip"
	"crypto/sha256"
	"encoding/hex"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const pinnedEDBZipSHA256 = "43bb45f173a6f08cf1d29a97a6d8deb119e8e8093a24c00d2d1001a0ccaa8281"

// The archive is verified before any executable is materialized. Only the
// direct children of pgsql/bin are copied, to a test-owned temporary directory.
// Never reuse an extracted directory or the installed PostgreSQL runtime.
func stagePinnedNativeClient(t *testing.T, archive string) string {
	t.Helper()
	f, err := os.Open(archive)
	if err != nil {
		t.Fatal("pinned archive unavailable")
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil || !st.Mode().IsRegular() {
		t.Fatal("invalid archive")
	}
	h := sha256.New()
	if _, err = io.Copy(h, f); err != nil || hex.EncodeToString(h.Sum(nil)) != pinnedEDBZipSHA256 {
		t.Fatal("archive digest mismatch")
	}
	z, err := zip.NewReader(f, st.Size())
	if err != nil {
		t.Fatal("archive parser failed")
	}
	dir := t.TempDir()
	seen := map[string]bool{}
	for _, entry := range z.File {
		name, ok := strings.CutPrefix(entry.Name, "pgsql/bin/")
		if !ok || name == "" || strings.Contains(name, "/") {
			continue
		}
		if !entry.Mode().IsRegular() || strings.ContainsAny(name, "\\:") || name == "." || name == ".." || filepath.Base(name) != name {
			t.Fatal("invalid binary entry")
		}
		key := strings.ToLower(name)
		if seen[key] {
			t.Fatal("duplicate binary entry")
		}
		seen[key] = true
		r, err := entry.Open()
		if err != nil {
			t.Fatal("cannot read binary entry")
		}
		out, err := os.OpenFile(filepath.Join(dir, name), os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
		if err != nil {
			r.Close()
			t.Fatal("cannot stage binary entry")
		}
		n, copyErr := io.Copy(out, io.LimitReader(r, int64(entry.UncompressedSize64)+1))
		closeErr := out.Close()
		readCloseErr := r.Close()
		if copyErr != nil || closeErr != nil || readCloseErr != nil || uint64(n) != entry.UncompressedSize64 {
			t.Fatal("incomplete staged binary entry")
		}
	}
	for _, name := range []string{"psql.exe", "libpq.dll", "libcrypto-3-x64.dll", "libssl-3-x64.dll"} {
		if !seen[name] {
			t.Fatal("required binary missing")
		}
	}
	t.Logf("pinned ZIP verified; %d direct binary entries staged", len(seen))
	return filepath.Join(dir, "psql.exe")
}
