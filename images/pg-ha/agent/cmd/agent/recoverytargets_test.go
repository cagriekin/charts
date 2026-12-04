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
	"github.com/cagriekin/pg-ha-agent/internal/process"
	"github.com/cagriekin/pg-ha-agent/internal/reconcile"
)

const restoredAutoConf = "restore_command = 'pgbackrest --stanza=db archive-get %f \"%p\"'\n" +
	"recovery_target_time = '2026-12-04 09:34:25+00'\n" +
	"recovery_target_action = 'promote'\n"

func newRecoveryTargetAgent(t *testing.T, pm *fakePostmaster, leader bool, signals ...string) (*agent, string) {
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
		dcs: &fakeDCS{leader: leader},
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
		name        string
		leader      bool
		signals     []string
		wantKeep    bool
		wantStandby bool
	}{
		{"restore's own start on the holder: recovery.signal only", true, []string{"recovery.signal"}, true, false},
		{"lease lost before the start: read-only, no target", false, []string{"recovery.signal"}, false, true},
		{"standby mode: standby.signal", true, []string{"standby.signal"}, false, true},
		{"standby mode wins over recovery.signal", true, []string{"recovery.signal", "standby.signal"}, false, true},
		{"primary: no signal", true, nil, false, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			pm := &fakePostmaster{}
			a, pgdata := newRecoveryTargetAgent(t, pm, tc.leader, tc.signals...)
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
					t.Errorf("%s must not be removed: %v", s, err)
				}
			}
			_, serr := os.Stat(filepath.Join(pgdata, "standby.signal"))
			if got := serr == nil; got != tc.wantStandby {
				t.Errorf("standby.signal present = %v, want %v", got, tc.wantStandby)
			}
			// Only the holder's restore start promotes itself, so only it arms the fence.
			if got := a.servingRW.Load(); got != tc.wantKeep {
				t.Errorf("servingRW = %v, want %v", got, tc.wantKeep)
			}
		})
	}
}

// ALTER SYSTEM rewrites postgresql.auto.conf wholesale, so a running postmaster's file is never
// edited; Start is a no-op there anyway.
func TestStartPostgresLeavesARunningServersAutoConf(t *testing.T) {
	a, pgdata := newRecoveryTargetAgent(t, &fakePostmaster{running: true}, true, "standby.signal")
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
	a, pgdata := newRecoveryTargetAgent(t, pm, true)
	a.cfg.PGDATA = filepath.Join(pgdata, "postgresql.auto.conf")
	if err := a.startPostgres(context.Background()); err == nil {
		t.Fatal("startPostgres must fail when the signal files cannot be read")
	}
	if pm.started {
		t.Error("the postmaster must not start")
	}
}

// #406 review: a PITR whose replay was cut short on the lease holder (pg_control reads in
// archive recovery, recovery.signal without standby.signal) resumes as that restore's own start.
// StartLocal must not add standby.signal there, or the next start clears the target and the
// holder replays past it and promotes. A non-holder still gets standby.signal and no target.
func TestActStartLocalResumesAnInterruptedRestoreOnlyOnTheHolder(t *testing.T) {
	for _, tc := range []struct {
		name        string
		leader      bool
		wantStandby bool
		wantTarget  bool
	}{
		{"lease holder resumes the restore", true, false, true},
		{"non-holder starts as a standby without the target", false, true, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			pm := &fakePostmaster{}
			a := newTestAgent(t, pm, &fakeDCS{leader: tc.leader})
			if err := os.WriteFile(filepath.Join(a.cfg.PGDATA, "postgresql.auto.conf"), []byte(restoredAutoConf), 0o600); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(a.cfg.PGDATA, "recovery.signal"), nil, 0o600); err != nil {
				t.Fatal(err)
			}
			obs := reconcile.Observation{Local: reconcile.LocalState{HasData: true, InRecovery: true}}
			if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
				t.Fatalf("act: %v", err)
			}
			if !pm.started {
				t.Fatal("the postmaster was not started")
			}
			_, serr := os.Stat(filepath.Join(a.cfg.PGDATA, "standby.signal"))
			if got := serr == nil; got != tc.wantStandby {
				t.Errorf("standby.signal present = %v, want %v", got, tc.wantStandby)
			}
			if got := strings.Contains(readAutoConf(t, a.cfg.PGDATA), "recovery_target_time"); got != tc.wantTarget {
				t.Errorf("target kept = %v, want %v", got, tc.wantTarget)
			}
			if _, err := os.Stat(filepath.Join(a.cfg.PGDATA, "recovery.signal")); err != nil {
				t.Errorf("recovery.signal must not be touched: %v", err)
			}
		})
	}
}
