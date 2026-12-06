package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"testing"
)

// kubeletConfigMap models how the kubelet projects a ConfigMap volume (atomic_writer.go): each
// key is a symlink <key> -> ..data/<key>, ..data is a symlink to a hidden timestamped directory,
// and an update writes a new timestamped directory and swaps ..data in one rename. The test
// depends on that property: the visible file names never change across an update, only the
// bytes behind them, and the hidden entries sit beside them in the same directory.
type kubeletConfigMap struct {
	t   *testing.T
	dir string
	gen int
}

func newKubeletConfigMap(t *testing.T, files map[string]string) *kubeletConfigMap {
	t.Helper()
	k := &kubeletConfigMap{t: t, dir: t.TempDir()}
	k.update(files)
	for name := range files {
		if err := os.Symlink(filepath.Join("..data", name), filepath.Join(k.dir, name)); err != nil {
			t.Fatal(err)
		}
	}
	return k
}

func (k *kubeletConfigMap) update(files map[string]string) {
	k.t.Helper()
	k.gen++
	ts := fmt.Sprintf("..2026_12_06_10_00_%02d.%d", k.gen, k.gen)
	if err := os.Mkdir(filepath.Join(k.dir, ts), 0o755); err != nil {
		k.t.Fatal(err)
	}
	for name, body := range files {
		if err := os.WriteFile(filepath.Join(k.dir, ts, name), []byte(body), 0o644); err != nil {
			k.t.Fatal(err)
		}
	}
	tmp := filepath.Join(k.dir, "..data_tmp")
	if err := os.Symlink(ts, tmp); err != nil {
		k.t.Fatal(err)
	}
	if err := os.Rename(tmp, filepath.Join(k.dir, "..data")); err != nil {
		k.t.Fatal(err)
	}
}

func confdAgent(t *testing.T, dir string) (*agent, *fakePostmaster) {
	t.Helper()
	pm := &fakePostmaster{running: true}
	a := newTestAgent(t, pm, &fakeDCS{})
	a.confdDir = dir
	return a, pm
}

// A changed conf.d reaches the running postmaster without a pod restart: the chart keeps
// sighup-level files (pgbackrest-archive.conf) out of the pod-template checksum, so this reload
// is the only thing that applies them.
func TestConfdChangeReloadsPostgres(t *testing.T) {
	cm := newKubeletConfigMap(t, map[string]string{
		"pgbackrest-archive.conf":   "archive_command = 'old'\n",
		"reserved-connections.conf": "reserved_connections = 3\n",
	})
	a, pm := confdAgent(t, cm.dir)
	ctx := context.Background()

	a.reloadOnConfdChange(ctx, true)
	if !pm.reloaded {
		t.Fatal("the first look must reload: the mount may have changed between postmaster start and this tick")
	}

	pm.reloaded = false
	a.reloadOnConfdChange(ctx, true)
	if pm.reloaded {
		t.Fatal("an unchanged conf.d must not reload on every tick")
	}

	cm.update(map[string]string{
		"pgbackrest-archive.conf":   "archive_command = 'new'\n",
		"reserved-connections.conf": "reserved_connections = 3\n",
	})
	a.reloadOnConfdChange(ctx, true)
	if !pm.reloaded {
		t.Fatal("a kubelet ConfigMap update must reload postgres")
	}
	if !a.tlsCheckedAt.IsZero() {
		t.Fatal("the reload must go through reloadPostgres, which re-arms the TLS check (#395)")
	}

	pm.reloaded = false
	a.reloadOnConfdChange(ctx, true)
	if pm.reloaded {
		t.Fatal("an applied change must not reload again")
	}
}

// Only what include_dir reads counts: a new hidden or non-.conf entry is not a config change.
func TestConfdIgnoresWhatIncludeDirSkips(t *testing.T) {
	cm := newKubeletConfigMap(t, map[string]string{"a.conf": "x = 1\n"})
	a, pm := confdAgent(t, cm.dir)
	ctx := context.Background()
	a.reloadOnConfdChange(ctx, true)
	pm.reloaded = false
	if err := os.WriteFile(filepath.Join(cm.dir, "README"), []byte("hi"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(cm.dir, ".hidden.conf"), []byte("y = 2"), 0o644); err != nil {
		t.Fatal(err)
	}
	a.reloadOnConfdChange(ctx, true)
	if pm.reloaded {
		t.Fatal("files include_dir does not read must not trigger a reload")
	}
}

// A postmaster that is not answering is not reloaded; the change is applied once it is.
func TestConfdChangeWaitsForRunningPostmaster(t *testing.T) {
	cm := newKubeletConfigMap(t, map[string]string{"a.conf": "x = 1\n"})
	a, pm := confdAgent(t, cm.dir)
	ctx := context.Background()
	a.reloadOnConfdChange(ctx, false)
	if pm.reloaded {
		t.Fatal("must not signal a postmaster that is not running")
	}
	a.reloadOnConfdChange(ctx, true)
	if !pm.reloaded {
		t.Fatal("the pending change must apply once the postmaster runs")
	}
}

// A failed reload is retried on the next tick, not recorded as applied.
func TestConfdReloadFailureRetries(t *testing.T) {
	cm := newKubeletConfigMap(t, map[string]string{"a.conf": "x = 1\n"})
	a, pm := confdAgent(t, cm.dir)
	ctx := context.Background()
	pm.reloadErr = errors.New("signal: no such process")
	a.reloadOnConfdChange(ctx, true)
	pm.reloadErr, pm.reloaded = nil, false
	a.reloadOnConfdChange(ctx, true)
	if !pm.reloaded {
		t.Fatal("a reload that failed must be retried")
	}
}

// An unreadable conf.d is not a change: no reload, and the last applied state is kept.
func TestConfdUnreadableDoesNotReload(t *testing.T) {
	a, pm := confdAgent(t, filepath.Join(t.TempDir(), "missing"))
	a.reloadOnConfdChange(context.Background(), true)
	if pm.reloaded {
		t.Fatal("an unreadable conf.d must not reload")
	}
}
