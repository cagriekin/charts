package main

import (
	"context"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/cagriekin/pg-ha-agent/internal/config"
	"github.com/cagriekin/pg-ha-agent/internal/pgbackrest"
	"github.com/cagriekin/pg-ha-agent/internal/process"
)

const restoredAutoConf = "restore_command = 'pgbackrest --stanza=db archive-get %f \"%p\"'\n" +
	"recovery_target_time = '2026-12-04 09:34:25+00'\n" +
	"recovery_target_action = 'promote'\n"

func newRecoveryTargetAgent(t *testing.T, pm *fakePostmaster, signals ...string) (*agent, string) {
	t.Helper()
	pgdata := t.TempDir()
	if err := os.WriteFile(filepath.Join(pgdata, "postgresql.auto.conf"), []byte(restoredAutoConf), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, s := range signals {
		if err := os.WriteFile(filepath.Join(pgdata, s), nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	return &agent{
		cfg: &config.Config{PodName: "pg-0", PGDATA: pgdata},
		log: slog.New(slog.NewTextHandler(io.Discard, nil)),
		sup: process.NewSupervisor(pm),
	}, pgdata
}

func readAutoConf(t *testing.T, pgdata string) string {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(pgdata, "postgresql.auto.conf"))
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

// #406: the target applies only to the targeted restore's own start (recovery.signal without
// standby.signal). Every other start, standby or primary, runs without it, and the signal files
// themselves are never touched.
func TestStartPostgresKeepsTargetsOnlyForTheRestoreStart(t *testing.T) {
	for _, tc := range []struct {
		name     string
		signals  []string
		wantKeep bool
	}{
		{"restore's own start: recovery.signal only", []string{"recovery.signal"}, true},
		{"standby mode: standby.signal", []string{"standby.signal"}, false},
		{"standby mode wins over recovery.signal", []string{"recovery.signal", "standby.signal"}, false},
		{"primary: no signal", nil, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			pm := &fakePostmaster{}
			a, pgdata := newRecoveryTargetAgent(t, pm, tc.signals...)
			if err := a.startPostgres(context.Background()); err != nil {
				t.Fatalf("startPostgres: %v", err)
			}
			if !pm.started {
				t.Fatal("the postmaster was not started")
			}
			got := readAutoConf(t, pgdata)
			hasTarget := strings.Contains(got, "recovery_target_time") || strings.Contains(got, "recovery_target_action")
			if hasTarget != tc.wantKeep {
				t.Errorf("targets kept = %v, want %v; auto.conf:\n%s", hasTarget, tc.wantKeep, got)
			}
			if !strings.Contains(got, "restore_command = ") {
				t.Errorf("restore_command must be kept; auto.conf:\n%s", got)
			}
			for _, s := range tc.signals {
				if _, err := os.Stat(filepath.Join(pgdata, s)); err != nil {
					t.Errorf("%s must not be touched: %v", s, err)
				}
			}
		})
	}
}

// #406 review: a restore that has not promoted (recovery.signal still present) on a volume whose
// restore record is unadopted keeps its target even in standby mode -- a PITR landing on a pod
// that is not the lease holder, or one interrupted mid-replay. An adopted record, or none (a
// clone drops it), strips as usual.
func TestStartPostgresKeepsTargetsForAnUnfinishedRestore(t *testing.T) {
	for _, tc := range []struct {
		name     string
		record   string
		signals  []string
		wantKeep bool
	}{
		{"unadopted record, both signals", "exitCode=0\nrestoredAt=2026-12-04T09:00:00Z\n", []string{"recovery.signal", "standby.signal"}, true},
		{"adopted record, both signals", "exitCode=0\nrestoredAt=2026-12-04T09:00:00Z\nadoptedAt=2026-12-04T10:00:00Z\n", []string{"recovery.signal", "standby.signal"}, false},
		{"unadopted record, promoted (standby.signal only)", "exitCode=0\nrestoredAt=2026-12-04T09:00:00Z\n", []string{"standby.signal"}, false},
		{"no record, both signals", "", []string{"recovery.signal", "standby.signal"}, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			pm := &fakePostmaster{}
			a, pgdata := newRecoveryTargetAgent(t, pm, tc.signals...)
			a.pgbr = pgbackrest.Client{StatusPath: a.cfg.RestoreStatusPath()}
			if tc.record != "" {
				if err := os.WriteFile(a.cfg.RestoreStatusPath(), []byte(tc.record), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			if err := a.startPostgres(context.Background()); err != nil {
				t.Fatalf("startPostgres: %v", err)
			}
			got := readAutoConf(t, pgdata)
			if kept := strings.Contains(got, "recovery_target_time"); kept != tc.wantKeep {
				t.Errorf("targets kept = %v, want %v; auto.conf:\n%s", kept, tc.wantKeep, got)
			}
		})
	}
}

// An unreadable restore record must not read as "no claim" here: that would strip an unfinished
// restore's target. Refuse the start instead.
func TestStartPostgresRefusesOnAnUnreadableRestoreRecord(t *testing.T) {
	pm := &fakePostmaster{}
	a, pgdata := newRecoveryTargetAgent(t, pm, "recovery.signal", "standby.signal")
	a.pgbr = pgbackrest.Client{StatusPath: a.cfg.RestoreStatusPath()}
	if err := os.Mkdir(a.cfg.RestoreStatusPath(), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := a.startPostgres(context.Background()); err == nil {
		t.Fatal("startPostgres must fail when the restore record cannot be read")
	}
	if pm.started {
		t.Error("the postmaster must not start")
	}
	if !strings.Contains(readAutoConf(t, pgdata), "recovery_target_time") {
		t.Error("the target must be kept when the record cannot be read")
	}
}

// A clone or rewind is never a restore's own start: a recovery.signal copied from the source goes.
func TestDropCopiedRecoverySignal(t *testing.T) {
	a, pgdata := newRecoveryTargetAgent(t, &fakePostmaster{}, "recovery.signal", "standby.signal")
	if err := a.dropCopiedRecoverySignal(); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(pgdata, "recovery.signal")); !os.IsNotExist(err) {
		t.Errorf("recovery.signal must be removed: %v", err)
	}
	if _, err := os.Stat(filepath.Join(pgdata, "standby.signal")); err != nil {
		t.Errorf("standby.signal must stay: %v", err)
	}
	if err := a.dropCopiedRecoverySignal(); err != nil {
		t.Errorf("a missing recovery.signal is not an error: %v", err)
	}
}

// A record that cannot be removed does not block the copy: once the copied recovery.signal is
// gone the target is stripped whatever the record says (#406 review).
func TestScrubCopiedRestoreStateRecordIsBestEffort(t *testing.T) {
	pm := &fakePostmaster{}
	a, pgdata := newRecoveryTargetAgent(t, pm, "recovery.signal", "standby.signal")
	// A non-empty directory at the record path makes os.Remove fail.
	if err := os.MkdirAll(filepath.Join(a.cfg.RestoreStatusPath(), "x"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := a.scrubCopiedRestoreState("cloned from pg-1"); err != nil {
		t.Fatalf("a failed record removal must not fail the scrub: %v", err)
	}
	if _, err := os.Stat(filepath.Join(pgdata, "recovery.signal")); !os.IsNotExist(err) {
		t.Errorf("the copied recovery.signal must be removed: %v", err)
	}
	if err := a.startPostgres(context.Background()); err != nil {
		t.Fatalf("startPostgres: %v", err)
	}
	if strings.Contains(readAutoConf(t, pgdata), "recovery_target_time") {
		t.Error("the copied target must be stripped")
	}
}

// A copied recovery.signal that cannot be removed does not fail the scrub: the copy's targets are
// stripped directly, so the signal cannot bring one back (#406 review).
func TestScrubStripsTargetsEvenWhenTheSignalStays(t *testing.T) {
	pm := &fakePostmaster{}
	a, pgdata := newRecoveryTargetAgent(t, pm, "standby.signal")
	sig := filepath.Join(pgdata, "recovery.signal")
	// A non-empty directory at the signal path makes os.Remove fail.
	if err := os.MkdirAll(filepath.Join(sig, "x"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := a.scrubCopiedRestoreState("cloned from pg-1"); err != nil {
		t.Fatalf("a signal that cannot be removed must not fail the scrub: %v", err)
	}
	if strings.Contains(readAutoConf(t, pgdata), "recovery_target") {
		t.Error("the copied targets must be stripped")
	}
}

// A copy whose targets cannot be stripped fails the scrub, and the clone paths drop it so the
// next tick clones again. No state survives to a later start.
func TestUnscrubbableCopyIsDropped(t *testing.T) {
	pm := &fakePostmaster{}
	a, pgdata := newRecoveryTargetAgent(t, pm, "standby.signal")
	autoConf := filepath.Join(pgdata, "postgresql.auto.conf")
	if err := os.Remove(autoConf); err != nil {
		t.Fatal(err)
	}
	// A directory at the auto.conf path makes the read fail.
	if err := os.MkdirAll(filepath.Join(autoConf, "x"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(pgdata, "PG_VERSION"), []byte("18\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	a.beginClone()
	if err := a.scrubCopiedRestoreState("cloned from pg-1"); err == nil {
		t.Fatal("scrub must fail when the copied targets cannot be stripped")
	}
	a.dropUnscrubbedCopy()
	entries, err := os.ReadDir(pgdata)
	if err != nil {
		t.Fatalf("read PGDATA: %v", err)
	}
	if len(entries) != 0 {
		t.Errorf("the unscrubbed copy must be wiped, PGDATA still holds %d entries", len(entries))
	}
	if _, err := os.Stat(a.cloneMarkerPath()); !os.IsNotExist(err) {
		t.Errorf("the clone marker must be cleared once the copy is dropped: %v", err)
	}
	if pm.started {
		t.Error("the postmaster must not start")
	}
}

// The target clear runs only when a fresh postmaster is launched, inside the same step (#406
// review): a failing clear refuses the launch.
func TestStartPostgresClearFailureRefusesTheLaunch(t *testing.T) {
	pm := &fakePostmaster{}
	a, pgdata := newRecoveryTargetAgent(t, pm, "standby.signal")
	autoConf := filepath.Join(pgdata, "postgresql.auto.conf")
	if err := os.Remove(autoConf); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(autoConf, "x"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := a.startPostgres(context.Background()); err == nil {
		t.Fatal("startPostgres must fail when the targets cannot be cleared")
	}
	if pm.started {
		t.Error("the postmaster must not start with an uncleared target")
	}
}

// ALTER SYSTEM rewrites postgresql.auto.conf wholesale, so a running postmaster's file is never
// edited; Start is a no-op there anyway.
func TestStartPostgresLeavesARunningServersAutoConf(t *testing.T) {
	a, pgdata := newRecoveryTargetAgent(t, &fakePostmaster{running: true}, "standby.signal")
	if err := a.startPostgres(context.Background()); err != nil {
		t.Fatalf("startPostgres: %v", err)
	}
	if got := readAutoConf(t, pgdata); got != restoredAutoConf {
		t.Errorf("auto.conf changed under a running postmaster:\n%s", got)
	}
}

// A signal file that cannot be stat'ed is not a missing one: refuse the start rather than guess
// which kind of start this is.
func TestStartPostgresRefusesOnAnUnreadableSignal(t *testing.T) {
	pm := &fakePostmaster{}
	a, pgdata := newRecoveryTargetAgent(t, pm)
	a.cfg.PGDATA = filepath.Join(pgdata, "postgresql.auto.conf")
	if err := a.startPostgres(context.Background()); err == nil {
		t.Fatal("startPostgres must fail when the signal files cannot be read")
	}
	if pm.started {
		t.Error("the postmaster must not start")
	}
}
