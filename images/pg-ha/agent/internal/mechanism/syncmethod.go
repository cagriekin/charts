package mechanism

import (
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
)

// syncMethodSyncfs makes pg_basebackup and pg_rewind flush the data directory with one
// syncfs(2) of its filesystem instead of an fsync per file (PostgreSQL 17+, #401; this image
// publishes 17 and 18). A fraction of the time on a fresh or large data directory --
// measured on initdb, which shares the mechanism: 10.1s per-file vs 0.8s. syncfs flushes the
// WHOLE filesystem, so where the data directory shares one with other writers (local-path,
// hostPath, KinD/k3s: the node's root filesystem) it also waits for their dirty pages and can
// be slower than per-file fsync on a busy node; a dedicated block-device PVC avoids that.
//
// It is only accepted, and only as durable as fsync, under the conditions below, checked per call
// by syncMethodArgs (#402 review). Any doubt selects PostgreSQL's default per-file fsync: slower, never less
// durable, so failing towards it hides no error.
const syncMethodSyncfs = "--sync-method=syncfs"

// kernelRelease reads the running kernel's release string. A var so tests pin it.
var kernelRelease = func() (string, error) {
	b, err := os.ReadFile("/proc/sys/kernel/osrelease")
	return strings.TrimSpace(string(b)), err
}

// syncMethodArgs is the --sync-method flag for a pg_basebackup/pg_rewind of dataDir run from
// pgBindir: syncfs when it is accepted and as durable as fsync there, otherwise none
// (PostgreSQL's fsync default).
//
//   - --sync-method exists from PostgreSQL 17; a 16 binary rejects it and every clone and
//     rewind would fail. The major comes from pgBindir (/usr/lib/postgresql/<major>/bin, the
//     only layout config.PGBindir produces); any other shape counts as too old.
//
//   - Linux before 5.8 does not report writeback errors through syncfs(2), so a failed write
//     during the flush would let the tool exit 0 over a torn data directory (PostgreSQL
//     documents the same caveat for recovery_init_sync_method).
//
//   - syncfs flushes the data directory's filesystem, the tablespaces', and pg_wal's only
//     when pg_wal is a symlink. A separate filesystem mounted directly AT dataDir/pg_wal
//     (postgresql.extraVolumeMounts allows it) would be skipped; fsync walks into it.
//
//   - syncfs(2) is only as good as the filesystem's sync_fs. On FUSE (CephFS-fuse,
//     GlusterFS-fuse, JuiceFS and other FUSE CSI drivers) it flushes nothing unless the
//     server implements FUSE_SYNCFS, so the data directory's filesystem must be on a short
//     allow-list of local filesystems whose syncfs is known to flush (syncfsSafeFS). overlay
//     only counts from Linux 5.15: before that its sync_fs did not hand the upper
//     filesystem's writeback errors back to syncfs(2), so a failed write went unreported.
//
//   - Every pg_wal/tablespace link must resolve. A dangling link has no filesystem to clear,
//     and statfs of a missing path must not fall back to the parent the way a not-yet-created
//     data directory does: that parent is the data filesystem, which proves nothing about
//     where the tablespace was meant to live.
//
// Each fallback is logged with its reason, so an operator can see why a clone or rewind did
// not get the syncfs speedup (they are rare, so one line per call is not noise). An
// unexpected read error is a Warn: it is the one fallback that means something on the node is
// not as expected, though fsync stays the correct, durable choice either way.
func syncMethodArgs(dataDir, pgBindir string) []string {
	if m := bindirMajor(pgBindir); m < 17 {
		slog.Info("native: per-file fsync, not syncfs: PostgreSQL major before 17 has no --sync-method", "bindir", pgBindir, "major", m)
		return nil
	}
	rel, err := kernelRelease()
	if err != nil {
		slog.Warn("native: per-file fsync, not syncfs: kernel release unreadable", "err", err)
		return nil
	}
	if !kernelSyncfsReportsErrors(rel) {
		slog.Info("native: per-file fsync, not syncfs: kernel before 5.8 (or unparseable) does not report syncfs write errors", "release", rel)
		return nil
	}
	fsType, err := dataFSType(dataDir)
	if err != nil {
		slog.Warn("native: per-file fsync, not syncfs: data directory filesystem type unreadable", "pgdata", dataDir, "err", err)
		return nil
	}
	if !syncfsSafe(fsType, rel) {
		slog.Info("native: per-file fsync, not syncfs: data directory filesystem is not on the syncfs allow-list (ext4, xfs, btrfs, tmpfs; overlay from Linux 5.15)", "pgdata", dataDir, "fsType", fmt.Sprintf("0x%x", fsType), "release", rel)
		return nil
	}
	if walOnSeparateMount(dataDir) {
		slog.Warn("native: per-file fsync, not syncfs: pg_wal is a separate mount (or could not be checked) that syncfs would skip", "pgdata", dataDir)
		return nil
	}
	// syncfs also flushes the filesystems behind a symlinked pg_wal and each tablespace link,
	// so each of those must be on the allow-list too (statfs follows the link).
	links, err := linkedDirs(dataDir)
	if err != nil {
		slog.Warn("native: per-file fsync, not syncfs: pg_wal/pg_tblspc links could not be listed", "pgdata", dataDir, "err", err)
		return nil
	}
	for _, link := range links {
		if _, err := os.Stat(link); err != nil {
			slog.Warn("native: per-file fsync, not syncfs: a pg_wal/tablespace link does not resolve", "link", link, "err", err)
			return nil
		}
		t, err := dataFSType(link)
		if err != nil {
			slog.Warn("native: per-file fsync, not syncfs: filesystem type behind a pg_wal/tablespace link unreadable", "link", link, "err", err)
			return nil
		}
		if !syncfsSafe(t, rel) {
			slog.Info("native: per-file fsync, not syncfs: a pg_wal/tablespace link points at a filesystem not on the syncfs allow-list", "link", link, "fsType", fmt.Sprintf("0x%x", t), "release", rel)
			return nil
		}
	}
	return []string{syncMethodSyncfs}
}

// linkedDirs is dataDir's symlinked pg_wal (when it is one) and every pg_tblspc entry: the
// directories syncfs reaches on other filesystems. Only a missing pg_wal or pg_tblspc is
// "nothing to check"; any other read error (EACCES after a restore with the wrong owner, EIO)
// is returned, because a tablespace link that cannot be listed cannot be cleared for syncfs
// (#402 review).
func linkedDirs(dataDir string) ([]string, error) {
	var out []string
	wal := filepath.Join(dataDir, "pg_wal")
	li, err := os.Lstat(wal)
	switch {
	case err == nil:
		if li.Mode()&os.ModeSymlink != 0 {
			out = append(out, wal)
		}
	case !os.IsNotExist(err):
		return nil, err
	}
	ents, err := os.ReadDir(filepath.Join(dataDir, "pg_tblspc"))
	if err != nil && !os.IsNotExist(err) {
		return nil, err
	}
	for _, e := range ents {
		out = append(out, filepath.Join(dataDir, "pg_tblspc", e.Name()))
	}
	return out, nil
}

// Filesystem magic numbers (statfs f_type, linux/magic.h) whose sync_fs flushes the whole
// filesystem. ext2/3/4 share one magic. Overlay passes syncfs to its upper filesystem, but
// reports the upper filesystem's writeback errors only from Linux 5.15 (syncfsSafe).
const (
	fsMagicExt4    = 0xEF53
	fsMagicXFS     = 0x58465342
	fsMagicBtrfs   = 0x9123683E
	fsMagicOverlay = 0x794C7630
	fsMagicTmpfs   = 0x01021994
)

var syncfsSafeFS = map[int64]bool{
	fsMagicExt4: true, fsMagicXFS: true, fsMagicBtrfs: true, fsMagicOverlay: true, fsMagicTmpfs: true,
}

// syncfsSafe reports whether syncfs on fsType flushes and reports errors on kernel release.
func syncfsSafe(fsType int64, release string) bool {
	if !syncfsSafeFS[fsType] {
		return false
	}
	if fsType == fsMagicOverlay {
		return kernelAtLeast(release, 5, 15)
	}
	return true
}

// dataFSType is the statfs f_type of dataDir's filesystem, or of its parent while dataDir
// does not exist yet (a clone into a fresh volume). A var so tests pin it.
var dataFSType = realDataFSType

func realDataFSType(dataDir string) (int64, error) {
	var st syscall.Statfs_t
	err := syscall.Statfs(dataDir, &st)
	if os.IsNotExist(err) {
		err = syscall.Statfs(filepath.Dir(filepath.Clean(dataDir)), &st)
	}
	if err != nil {
		return 0, err
	}
	return int64(st.Type), nil
}

// bindirMajor is the PostgreSQL major in a /usr/lib/postgresql/<major>/bin path, 0 for any
// other shape.
func bindirMajor(pgBindir string) int {
	clean := filepath.Clean(pgBindir)
	if filepath.Base(clean) != "bin" {
		return 0
	}
	major, err := strconv.Atoi(filepath.Base(filepath.Dir(clean)))
	if err != nil {
		return 0
	}
	return major
}

// kernelSyncfsReportsErrors reports whether a kernel release string ("6.1.0-18-amd64",
// "5.8.0") is 5.8 or later. Unparseable is false.
func kernelSyncfsReportsErrors(release string) bool {
	return kernelAtLeast(release, 5, 8)
}

// kernelAtLeast reports whether a kernel release string is wantMajor.wantMinor or later.
// Unparseable is false.
func kernelAtLeast(release string, wantMajor, wantMinor int) bool {
	parts := strings.SplitN(release, ".", 3)
	if len(parts) < 2 {
		return false
	}
	major, err := strconv.Atoi(parts[0])
	if err != nil {
		return false
	}
	minorDigits := parts[1]
	for i, r := range minorDigits {
		if r < '0' || r > '9' {
			minorDigits = minorDigits[:i]
			break
		}
	}
	minor, err := strconv.Atoi(minorDigits)
	if err != nil {
		return false
	}
	return major > wantMajor || (major == wantMajor && minor >= wantMinor)
}

// walOnSeparateMount reports whether dataDir/pg_wal is a real directory on a different
// device from dataDir. A symlink is fine (syncfs follows it); an absent pg_wal (a clone
// target before pg_basebackup creates it) is not a mount. A stat error other than absence
// counts as separate, the fsync side.
func walOnSeparateMount(dataDir string) bool {
	wal := filepath.Join(dataDir, "pg_wal")
	li, err := os.Lstat(wal)
	if os.IsNotExist(err) {
		return false
	}
	if err != nil {
		return true
	}
	if li.Mode()&os.ModeSymlink != 0 {
		return false
	}
	di, err := os.Stat(dataDir)
	if err != nil {
		return true
	}
	ws, ok1 := li.Sys().(*syscall.Stat_t)
	ds, ok2 := di.Sys().(*syscall.Stat_t)
	if !ok1 || !ok2 {
		return true
	}
	return ws.Dev != ds.Dev
}
