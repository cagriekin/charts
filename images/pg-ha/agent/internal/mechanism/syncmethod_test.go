package mechanism

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

// pinKernelRelease makes syncMethodArgs see a fixed kernel, so the tests do not depend on
// the host running them.
func pinKernelRelease(t *testing.T, release string, err error) {
	t.Helper()
	prev := kernelRelease
	kernelRelease = func() (string, error) { return release, err }
	t.Cleanup(func() { kernelRelease = prev })
}

// syncfs reports writeback errors only from Linux 5.8; anything older or unparseable keeps
// the fsync default (#402 review).
func TestKernelSyncfsReportsErrors(t *testing.T) {
	for rel, want := range map[string]bool{
		"5.8.0":                    true,
		"5.8":                      true,
		"5.10.0-28-amd64":          true,
		"6.1.0-18-amd64":           true,
		"7.1.8-arch1-3":            true,
		"10.0.1":                   true,
		"5.8rc1":                   true,
		"5.7.19":                   false,
		"5.7rc1":                   false,
		"4.18.0-553.el8_10.x86_64": false,
		"3.10.0-1160.el7.x86_64":   false,
		"":                         false,
		"5":                        false,
		"x.y.z":                    false,
		"5.x":                      false,
	} {
		if got := kernelSyncfsReportsErrors(rel); got != want {
			t.Errorf("kernelSyncfsReportsErrors(%q) = %v, want %v", rel, got, want)
		}
	}
}

func TestSyncMethodArgsKernelGate(t *testing.T) {
	dir := t.TempDir()
	pinKernelRelease(t, "6.1.0", nil)
	if got := syncMethodArgs(dir, pg18Bindir); len(got) != 1 || got[0] != syncMethodSyncfs {
		t.Fatalf("6.1 kernel: got %v, want [%s]", got, syncMethodSyncfs)
	}
	pinKernelRelease(t, "4.18.0-553.el8_10.x86_64", nil)
	if got := syncMethodArgs(dir, pg18Bindir); len(got) != 0 {
		t.Fatalf("4.18 kernel: got %v, want fsync default (no flag)", got)
	}
	pinKernelRelease(t, "", errors.New("no /proc"))
	if got := syncMethodArgs(dir, pg18Bindir); len(got) != 0 {
		t.Fatalf("unreadable kernel release: got %v, want fsync default (no flag)", got)
	}
}

// pg_wal as a plain directory or a symlink is on a filesystem syncfs flushes; an absent
// pg_wal (a clone target) is not a mount. A real separate mount needs privileges a unit
// test lacks, so the device comparison is covered only by the same-device cases.
func TestWalOnSeparateMount(t *testing.T) {
	dir := t.TempDir()
	if walOnSeparateMount(dir) {
		t.Fatal("absent pg_wal reported as a separate mount")
	}
	if err := os.Mkdir(filepath.Join(dir, "pg_wal"), 0o700); err != nil {
		t.Fatal(err)
	}
	if walOnSeparateMount(dir) {
		t.Fatal("pg_wal directory on the same device reported as a separate mount")
	}
	link := t.TempDir()
	if err := os.Symlink(t.TempDir(), filepath.Join(link, "pg_wal")); err != nil {
		t.Fatal(err)
	}
	if walOnSeparateMount(link) {
		t.Fatal("pg_wal symlink reported as a separate mount")
	}
}

const pg18Bindir = "/usr/lib/postgresql/18/bin"

// --sync-method exists from PostgreSQL 17; a 16 binary rejects it (#402 review).
func TestSyncMethodArgsMajorGate(t *testing.T) {
	dir := t.TempDir()
	pinKernelRelease(t, "6.1.0", nil)
	for bindir, want := range map[string]bool{
		"/usr/lib/postgresql/18/bin":  true,
		"/usr/lib/postgresql/17/bin/": true,
		"/usr/lib/postgresql/16/bin":  false,
		"/usr/lib/postgresql/x/bin":   false,
		"/usr/bin":                    false,
		"":                            false,
	} {
		got := syncMethodArgs(dir, bindir)
		if (len(got) == 1 && got[0] == syncMethodSyncfs) != want {
			t.Errorf("syncMethodArgs(%q) = %v, want syncfs=%v", bindir, got, want)
		}
	}
}
