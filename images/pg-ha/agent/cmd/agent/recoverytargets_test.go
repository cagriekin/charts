package main

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/cagriekin/pg-ha-agent/internal/config"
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

// Both signals with a stop target: a restore that did not finish (PostgreSQL removes
// recovery.signal when it promotes), about to be started in standby mode -- boot after the pod was
// killed mid-replay. Neither stripping the target (replays past it) nor keeping it (standby promotes
// itself at it) is safe, so the start is refused and nothing is edited.
func TestStartPostgresRefusesAnUnfinishedRestoreInStandbyMode(t *testing.T) {
	pm := &fakePostmaster{}
	a, pgdata := newRecoveryTargetAgent(t, pm, "recovery.signal", "standby.signal")
	err := a.startPostgres(context.Background())
	if !errors.Is(err, errUnfinishedRestore) {
		t.Fatalf("startPostgres err = %v, want errUnfinishedRestore", err)
	}
	if pm.started {
		t.Error("the postmaster must not start")
	}
	if got := readAutoConf(t, pgdata); got != restoredAutoConf {
		t.Errorf("auto.conf must be left as is:\n%s", got)
	}
}

// Both signals but no stop target (only the action and timeline left): nothing to stop at, so the
// leftovers are removed and the standby starts.
func TestStartPostgresStartsBothSignalsWithoutAStopTarget(t *testing.T) {
	pm := &fakePostmaster{}
	a, pgdata := newRecoveryTargetAgent(t, pm, "recovery.signal", "standby.signal")
	conf := "recovery_target_action = 'promote'\nrecovery_target_timeline = '3'\n"
	if err := os.WriteFile(filepath.Join(pgdata, "postgresql.auto.conf"), []byte(conf), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := a.startPostgres(context.Background()); err != nil {
		t.Fatalf("startPostgres: %v", err)
	}
	if !pm.started {
		t.Fatal("the postmaster was not started")
	}
	if got := readAutoConf(t, pgdata); strings.Contains(got, "recovery_target") {
		t.Errorf("leftover settings must be removed:\n%s", got)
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
