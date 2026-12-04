package main

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/cagriekin/pg-ha-agent/internal/reconcile"
)

const restoreAutoConf = "restore_command = 'pgbackrest --stanza=consent archive-get %f \"%p\"'\n" +
	"recovery_target_time = '2026-12-04 09:34:25+00'\n" +
	"recovery_target_action = 'promote'\n"

func writePGDATAFiles(t *testing.T, a *agent, names ...string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(a.cfg.PGDATA, "postgresql.auto.conf"), []byte(restoreAutoConf), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, n := range names {
		if err := os.WriteFile(filepath.Join(a.cfg.PGDATA, n), nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
}

func fakeControlData(t *testing.T, a *agent, state string) {
	t.Helper()
	bin := filepath.Join(t.TempDir(), "pg_controldata")
	script := "#!/bin/sh\necho \"Database cluster state:               " + state + "\"\n"
	if err := os.WriteFile(bin, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}
	a.pgControlDataBin = bin
}

func exists(t *testing.T, a *agent, name string) bool {
	t.Helper()
	_, err := os.Stat(filepath.Join(a.cfg.PGDATA, name))
	if err != nil && !os.IsNotExist(err) {
		t.Fatal(err)
	}
	return err == nil
}

func writeLabel(t *testing.T, a *agent, body string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(a.cfg.PGDATA, "backup_label"), []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
}

func autoConfHasTargets(t *testing.T, a *agent) bool {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(a.cfg.PGDATA, "postgresql.auto.conf"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(b), "restore_command = ") {
		t.Fatal("restore_command must be kept")
	}
	return strings.Contains(string(b), "\nrecovery_target")
}

// VIBEC-969: a standby cloned from a restored primary inherits the restore's recovery target
// in postgresql.auto.conf. In standby mode PostgreSQL still stops at it and, with
// recovery_target_action = 'promote', comes up as a second writer.
func TestStandbyStartClearsInheritedRecoveryTargets(t *testing.T) {
	pm := &fakePostmaster{}
	a := newTestAgent(t, pm, &fakeDCS{})
	writePGDATAFiles(t, a, "standby.signal")
	obs := reconcile.Observation{Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: true}}
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
		t.Fatalf("act: %v", err)
	}
	if !pm.started {
		t.Fatal("the standby must start")
	}
	if autoConfHasTargets(t, a) {
		t.Fatal("a standby must not start with a recovery target")
	}
}

// An interrupted restore start: pg_control already says in recovery, so StartLocal adds
// standby.signal beside the restore's recovery.signal. The restore is still in flight and must
// stop at its target, not replay the whole archive.
func TestInterruptedRestoreStartKeepsRecoveryTargets(t *testing.T) {
	pm := &fakePostmaster{}
	a := newTestAgent(t, pm, &fakeDCS{leader: true})
	writePGDATAFiles(t, a, "recovery.signal", "backup_label.old")
	fakeControlData(t, a, "in archive recovery")
	obs := reconcile.Observation{HoldLease: true, Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: true}}
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
		t.Fatalf("act: %v", err)
	}
	if !pm.started {
		t.Fatal("the restore must resume")
	}
	if _, err := os.Stat(filepath.Join(a.cfg.PGDATA, "standby.signal")); err != nil {
		t.Fatal("precondition: StartLocal's standby-state arm adds standby.signal")
	}
	if !autoConfHasTargets(t, a) || !exists(t, a, "recovery.signal") {
		t.Fatal("an interrupted restore must keep its target and recovery.signal")
	}
}

// The restore's own first start: recovery.signal, no standby.signal, on the lease holder. The
// target is what makes it stop and promote at the requested point, so it must survive.
func TestTargetedRestoreStartKeepsRecoveryTargets(t *testing.T) {
	pm := &fakePostmaster{}
	a := newTestAgent(t, pm, &fakeDCS{leader: true})
	writePGDATAFiles(t, a, "recovery.signal")
	writeLabel(t, a, "START WAL LOCATION: 0/2000028 (file 000000010000000000000002)\nLABEL: pgBackRest backup started at 2026-12-04 09:00:00.000+00\n")
	obs := reconcile.Observation{HoldLease: true, Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: false}}
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
		t.Fatalf("act: %v", err)
	}
	if !pm.started {
		t.Fatal("the restored node must start")
	}
	if !autoConfHasTargets(t, a) {
		t.Fatal("the restore's own start needs its recovery target")
	}
}

// After the restore promoted (recovery.signal gone) the target is dead weight that a later
// demotion or a clone would act on.
func TestPrimaryStartClearsDeadRecoveryTargets(t *testing.T) {
	pm := &fakePostmaster{}
	a := newTestAgent(t, pm, &fakeDCS{leader: true})
	writePGDATAFiles(t, a)
	obs := reconcile.Observation{HoldLease: true, Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: false}}
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
		t.Fatalf("act: %v", err)
	}
	if autoConfHasTargets(t, a) {
		t.Fatal("a promoted restore's target must be cleared")
	}
}

// A restore started in standby mode (standby.signal beside recovery.signal) promotes with only
// standby.signal unlinked. Demoted later, the node restarts as a standby carrying recovery.signal
// and the target; pg_control says the data was a primary, so neither is a restore in flight.
func TestDemotedPromotedRestoreClearsLeftoverRecoverySignal(t *testing.T) {
	pm := &fakePostmaster{}
	a := newTestAgent(t, pm, &fakeDCS{})
	writePGDATAFiles(t, a, "recovery.signal", "standby.signal")
	fakeControlData(t, a, "shut down")
	obs := reconcile.Observation{Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: true}}
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
		t.Fatalf("act: %v", err)
	}
	if !pm.started {
		t.Fatal("the standby must start")
	}
	if exists(t, a, "recovery.signal") || autoConfHasTargets(t, a) {
		t.Fatal("a leftover recovery.signal and its target must be removed")
	}
}

// The same leftover on the holder restarting read-write would re-enter targeted recovery.
func TestPrimaryStartClearsLeftoverRecoverySignal(t *testing.T) {
	pm := &fakePostmaster{}
	a := newTestAgent(t, pm, &fakeDCS{leader: true})
	writePGDATAFiles(t, a, "recovery.signal")
	fakeControlData(t, a, "in production")
	obs := reconcile.Observation{HoldLease: true, Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: false}}
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
		t.Fatalf("act: %v", err)
	}
	if exists(t, a, "recovery.signal") || autoConfHasTargets(t, a) {
		t.Fatal("a leftover recovery.signal and its target must be removed")
	}
}

// pg_rewind (no LABEL line) and pg_basebackup copy recovery.signal from a source that promoted
// out of a standby-mode restore and write their own backup_label. Killed before Follow removes
// the copy, the next start must not read it as a restore in flight.
func TestRewoundOrClonedCopyIsNotARestoreInFlight(t *testing.T) {
	for name, label := range map[string]string{
		"pg_rewind":     "START WAL LOCATION: 0/5000028 (file 000000030000000000000005)\nCHECKPOINT LOCATION: 0/5000060\nBACKUP METHOD: pg_rewind\n",
		"pg_basebackup": "START WAL LOCATION: 0/2000028 (file 000000010000000000000002)\nLABEL: pg_basebackup base backup\n",
	} {
		t.Run(name, func(t *testing.T) {
			pm := &fakePostmaster{}
			a := newTestAgent(t, pm, &fakeDCS{})
			writePGDATAFiles(t, a, "recovery.signal", "standby.signal")
			writeLabel(t, a, label)
			fakeControlData(t, a, "in archive recovery")
			obs := reconcile.Observation{Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: true}}
			if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
				t.Fatalf("act: %v", err)
			}
			if exists(t, a, "recovery.signal") || autoConfHasTargets(t, a) {
				t.Fatal("a copied recovery.signal and its target must be removed")
			}
		})
	}
}

func TestStartRefusedWhenRecoverySignalCannotBeClassified(t *testing.T) {
	pm := &fakePostmaster{}
	a := newTestAgent(t, pm, &fakeDCS{})
	writePGDATAFiles(t, a, "recovery.signal", "standby.signal")
	a.pgControlDataBin = "/nonexistent/pg_controldata"
	obs := reconcile.Observation{Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: true}}
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err == nil {
		t.Fatal("an unclassifiable recovery.signal must refuse the start")
	}
	if pm.started || !autoConfHasTargets(t, a) {
		t.Fatal("nothing may start or change")
	}
}

func TestStartRefusedWhenRecoveryTargetsCannotBeCleared(t *testing.T) {
	pm := &fakePostmaster{}
	a := newTestAgent(t, pm, &fakeDCS{})
	if err := os.Mkdir(filepath.Join(a.cfg.PGDATA, "postgresql.auto.conf"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(a.cfg.PGDATA, "standby.signal"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	obs := reconcile.Observation{Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: true}}
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err == nil {
		t.Fatal("a start that could carry an unchecked recovery target must fail")
	}
	if pm.started {
		t.Fatal("postgres must not start")
	}
}
