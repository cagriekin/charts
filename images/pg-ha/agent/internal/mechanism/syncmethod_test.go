package mechanism

import (
	"errors"
	"os"
	"path/filepath"
	"syscall"
	"testing"
)

// TestMain pins the host-dependent inputs of syncMethodArgs for the whole package, so a test
// that builds a Native by hand (scenario_test) still renders the same argv on every runner.
func TestMain(m *testing.M) {
	kernelRelease = func() (string, error) { return "6.1.0-18-amd64", nil }
	dataFSType = func(string) (int64, error) { return fsMagicExt4, nil }
	os.Exit(m.Run())
}

// pinKernelRelease makes syncMethodArgs see a fixed kernel, so the tests do not depend on
// the host running them.
func pinKernelRelease(t *testing.T, release string, err error) {
	t.Helper()
	prev := kernelRelease
	kernelRelease = func() (string, error) { return release, err }
	t.Cleanup(func() { kernelRelease = prev })
}

// pinFSType makes syncMethodArgs see a fixed data-directory filesystem.
func pinFSType(t *testing.T, magic int64, err error) {
	t.Helper()
	prev := dataFSType
	dataFSType = func(string) (int64, error) { return magic, err }
	t.Cleanup(func() { dataFSType = prev })
}

// FUSE's syncfs flushes nothing without FUSE_SYNCFS; only allow-listed local filesystems get
// syncfs, and an unreadable type keeps fsync (#402 review).
func TestSyncMethodArgsFilesystemGate(t *testing.T) {
	dir := t.TempDir()
	pinKernelRelease(t, "6.1.0", nil)
	const fsMagicFuse = 0x65735546
	for magic, want := range map[int64]bool{
		fsMagicExt4: true, fsMagicXFS: true, fsMagicBtrfs: true, fsMagicOverlay: true, fsMagicTmpfs: true,
		fsMagicFuse: false, 0x6969: false, 0: false,
	} {
		pinFSType(t, magic, nil)
		got := syncMethodArgs(dir, pg18Bindir)
		if (len(got) == 1 && got[0] == syncMethodSyncfs) != want {
			t.Errorf("fs 0x%x: got %v, want syncfs=%v", magic, got, want)
		}
	}
	pinFSType(t, 0, errors.New("statfs failed"))
	if got := syncMethodArgs(dir, pg18Bindir); len(got) != 0 {
		t.Fatalf("unreadable fs type: got %v, want fsync default (no flag)", got)
	}
}

// overlay reports its upper filesystem's writeback errors through syncfs only from Linux
// 5.15; between 5.8 and 5.14 it keeps fsync while ext4 still gets syncfs (#402 review).
func TestSyncMethodArgsOverlayNeedsKernel515(t *testing.T) {
	dir := t.TempDir()
	for rel, want := range map[string]bool{
		"5.10.0-28-amd64": false, "5.14.21": false, "5.15.0": true, "6.1.0": true, "5.15rc2": true,
	} {
		pinKernelRelease(t, rel, nil)
		pinFSType(t, fsMagicOverlay, nil)
		if got := syncMethodArgs(dir, pg18Bindir); (len(got) == 1) != want {
			t.Errorf("overlay on %s: got %v, want syncfs=%v", rel, got, want)
		}
		pinFSType(t, fsMagicExt4, nil)
		if got := syncMethodArgs(dir, pg18Bindir); len(got) != 1 {
			t.Errorf("ext4 on %s: got %v, want syncfs", rel, got)
		}
	}
}

// A dangling tablespace or pg_wal link has no filesystem to clear: statfs of the missing
// target must not fall back to the data filesystem (#402 review).
func TestSyncMethodArgsDanglingLinkKeepsFsync(t *testing.T) {
	pinKernelRelease(t, "6.1.0", nil)
	pinFSType(t, fsMagicExt4, nil)
	for _, layout := range []string{"pg_wal", "pg_tblspc/16384"} {
		dir := t.TempDir()
		if err := os.MkdirAll(filepath.Dir(filepath.Join(dir, layout)), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(filepath.Join(t.TempDir(), "gone"), filepath.Join(dir, layout)); err != nil {
			t.Fatal(err)
		}
		if got := syncMethodArgs(dir, pg18Bindir); len(got) != 0 {
			t.Errorf("dangling %s: got %v, want fsync default (no flag)", layout, got)
		}
	}
}

// syncfs also reaches a symlinked pg_wal and every tablespace link: a FUSE filesystem behind
// one of them keeps fsync even with the data directory on ext4 (#402 review).
func TestSyncMethodArgsChecksLinkedFilesystems(t *testing.T) {
	pinKernelRelease(t, "6.1.0", nil)
	const fsMagicFuse = 0x65735546
	for _, layout := range []string{"pg_wal", "pg_tblspc/16384"} {
		dir := t.TempDir()
		target := t.TempDir()
		if err := os.MkdirAll(filepath.Dir(filepath.Join(dir, layout)), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(target, filepath.Join(dir, layout)); err != nil {
			t.Fatal(err)
		}
		link := filepath.Join(dir, layout)
		prev := dataFSType
		dataFSType = func(p string) (int64, error) {
			if p == link {
				return fsMagicFuse, nil
			}
			return fsMagicExt4, nil
		}
		if got := syncMethodArgs(dir, pg18Bindir); len(got) != 0 {
			t.Errorf("%s on FUSE: got %v, want fsync default (no flag)", layout, got)
		}
		dataFSType = func(string) (int64, error) { return fsMagicExt4, nil }
		if got := syncMethodArgs(dir, pg18Bindir); len(got) != 1 {
			t.Errorf("%s on ext4: got %v, want syncfs", layout, got)
		}
		dataFSType = prev
	}
}

// dataFSType falls back to the parent while the data directory does not exist yet.
func TestDataFSTypeMissingDirUsesParent(t *testing.T) {
	parent := t.TempDir()
	var st syscall.Statfs_t
	if err := syscall.Statfs(parent, &st); err != nil {
		t.Skip("statfs unavailable:", err)
	}
	prev := dataFSType
	t.Cleanup(func() { dataFSType = prev })
	dataFSType = realDataFSType
	got, err := dataFSType(filepath.Join(parent, "pgdata"))
	if err != nil || got != int64(st.Type) {
		t.Fatalf("missing dir: got 0x%x, %v; want parent's 0x%x", got, err, int64(st.Type))
	}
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

// A pg_tblspc that cannot be listed (wrong owner after a restore, EIO) may hide a link to a
// FUSE filesystem, so it keeps fsync rather than reading as "no tablespaces" (#402 review).
func TestSyncMethodArgsUnreadableTblspc(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root reads a 0000 directory")
	}
	pinKernelRelease(t, "6.1.0", nil)
	dir := t.TempDir()
	ts := filepath.Join(dir, "pg_tblspc")
	if err := os.Mkdir(ts, 0o000); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(ts, 0o700) })
	if got := syncMethodArgs(dir, pg18Bindir); len(got) != 0 {
		t.Fatalf("unreadable pg_tblspc: got %v, want fsync default (no flag)", got)
	}
}
