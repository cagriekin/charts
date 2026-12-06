package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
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
// The first look after start reloads even when nothing changed, because the mount can change
// between the postmaster reading it and this tick. Every reload, the first included, waits for
// podAtUpdateRevision. A failed read or reload leaves the last applied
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
	if !a.podAtUpdateRevision(ctx) {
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

// podAtUpdateRevision gates the conf.d reload on this pod running the StatefulSet's current
// template. The kubelet updates the conf.d mount of every pod within its sync period, before the
// roll reaches it, and a conf.d change that comes with a template change may only work with the
// new template: a new pgbackrest.stanza in archive_command against the old subPath-mounted
// pgbackrest.conf stalls archiving on the not-yet-rolled primary, and tls.conf vanishing turns
// ssl off on a pod whose TLS_ENABLED still says on (NotReady, #335). Such a change is the
// roll's to apply. Anything that cannot prove the pod is current (no POD_REVISION, the
// StatefulSet unreadable, the controller not caught up with the spec) skips the reload with a
// warning and retries next tick; it never reloads ungated.
func (a *agent) podAtUpdateRevision(ctx context.Context) bool {
	if a.cfg.PodRevision == "" {
		a.warnConfdOnce("conf.d changed but POD_REVISION is unset, so this pod cannot tell whether it runs the StatefulSet's current template; not reloading (the change applies at the next restart)", errors.New("POD_REVISION unset"))
		return false
	}
	if a.kube == nil {
		a.warnConfdOnce("conf.d changed but there is no Kubernetes client to read the StatefulSet's update revision; not reloading", errors.New("no kube client"))
		return false
	}
	rev, settled, err := a.kube.StatefulSetUpdateRevision(ctx, a.base)
	if err != nil {
		a.warnConfdOnce("conf.d changed but the StatefulSet's update revision is unreadable; not reloading, retrying next tick", err)
		return false
	}
	if !settled || rev != a.cfg.PodRevision {
		a.warnConfdOnce("conf.d changed while this pod is not on the StatefulSet's update revision; not reloading, the roll applies it",
			fmt.Errorf("pod revision %q, update revision %q, controller caught up: %t", a.cfg.PodRevision, rev, settled))
		return false
	}
	return true
}

func (a *agent) warnConfdOnce(msg string, err error) {
	if s := err.Error(); s != a.confdLastErr {
		a.confdLastErr = s
		a.log.Warn(msg, "dir", a.confdDir, "err", err)
	}
}
