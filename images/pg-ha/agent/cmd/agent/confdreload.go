package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
)

// confdFingerprint hashes what PostgreSQL's include_dir reads from conf.d: every non-hidden
// *.conf entry, in name order, by content. The kubelet's ..data/..<timestamp> entries are hidden
// and skipped; the per-key symlinks are followed, so an atomic ConfigMap swap shows up as new
// bytes behind unchanged names.
func confdFingerprint(dir string) (string, error) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return "", fmt.Errorf("read %s: %w", dir, err)
	}
	names := make([]string, 0, len(entries))
	for _, e := range entries {
		n := e.Name()
		if strings.HasPrefix(n, ".") || !strings.HasSuffix(n, ".conf") {
			continue
		}
		names = append(names, n)
	}
	sort.Strings(names)
	h := sha256.New()
	for _, n := range names {
		b, err := os.ReadFile(filepath.Join(dir, n))
		if err != nil {
			return "", fmt.Errorf("read %s: %w", filepath.Join(dir, n), err)
		}
		fmt.Fprintf(h, "%s\x00%d\x00", n, len(b))
		h.Write(b)
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// reloadOnConfdChange applies a changed conf.d mount to the running postmaster. The chart keeps
// sighup-level files (pgbackrest-archive.conf) out of the pod-template checksum so that changing
// them does not roll the pods: a roll terminates the primary, and a primary whose archiving is
// stalled loses its unarchived backlog to the repository when a standby promotes in its place.
// The first look after start reloads unconditionally, because the mount can change between the
// postmaster reading it and this tick. A failed read or reload leaves the last applied
// fingerprint, so the next tick retries; each distinct error is logged once.
func (a *agent) reloadOnConfdChange(ctx context.Context, running bool) {
	fp, err := confdFingerprint(a.confdDir)
	if err != nil {
		a.warnConfdOnce("conf.d unreadable; postgres keeps its current configuration", err)
		return
	}
	if !running || fp == a.confdApplied {
		a.confdLastErr = ""
		return
	}
	if err := a.reloadPostgres(ctx); err != nil {
		a.warnConfdOnce("reload after a conf.d change failed; retrying next tick", err)
		return
	}
	first := a.confdApplied == ""
	a.confdApplied, a.confdLastErr = fp, ""
	if !first {
		a.log.Info("conf.d changed; reloaded postgres", "dir", a.confdDir)
	}
}

func (a *agent) warnConfdOnce(msg string, err error) {
	if s := err.Error(); s != a.confdLastErr {
		a.confdLastErr = s
		a.log.Warn(msg, "dir", a.confdDir, "err", err)
	}
}
