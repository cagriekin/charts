package main

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"github.com/cagriekin/pg-ha-agent/internal/config"
	"github.com/cagriekin/pg-ha-agent/internal/mechanism"
	"github.com/cagriekin/pg-ha-agent/internal/pgbackrest"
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
	fakeControlDataTL(t, a, state, 1)
}

// fakeControlDataTL also reports a checkpoint timeline when tl > 0.
func fakeControlDataTL(t *testing.T, a *agent, state string, tl int) {
	t.Helper()
	bin := filepath.Join(t.TempDir(), "pg_controldata")
	script := "#!/bin/sh\necho \"Database cluster state:               " + state + "\"\n"
	if tl > 0 {
		script += "echo \"Latest checkpoint's TimeLineID:       " + strconv.Itoa(tl) + "\"\n"
	}
	if err := os.WriteFile(bin, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}
	a.pgControlDataBin = bin
}

// fakePostgresC installs a postgres binary whose -C answers value for setting and "" for every
// other one; fail makes every call exit non-zero.
func fakePostgresC(t *testing.T, a *agent, setting, value string, fail bool) {
	t.Helper()
	dir := t.TempDir()
	script := "#!/bin/sh\n"
	if fail {
		script += "exit 1\n"
	} else {
		script += "for x in \"$@\"; do last=\"$x\"; done\n" +
			"if [ \"$last\" = \"" + setting + "\" ]; then echo \"" + value + "\"; else echo; fi\n"
	}
	if err := os.WriteFile(filepath.Join(dir, "postgres"), []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}
	a.pgBindir = dir
}

// recoveryRequested reports whether the next start runs recovery: recovery.signal, or
// standby.signal, beside which a standby-mode start removes recovery.signal (#406 review).
func recoveryRequested(t *testing.T, a *agent) bool {
	t.Helper()
	return exists(t, a, "recovery.signal") || exists(t, a, "standby.signal")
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

// writeRestoreRecord puts restore.sh's status file beside PGDATA and points the agent at it.
func writeRestoreRecord(t *testing.T, a *agent, body string) {
	t.Helper()
	a.pgbr = pgbackrest.Client{StatusPath: a.cfg.RestoreStatusPath()}
	if err := os.WriteFile(a.cfg.RestoreStatusPath(), []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
}

const unadoptedRestore = "exitCode=0\nrestoredAt=2026-12-04T09:30:00Z\n"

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

// #406: a standby cloned from a restored primary inherits the restore's recovery target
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
	writeRestoreRecord(t, a, unadoptedRestore)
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
	if !autoConfHasTargets(t, a) || !recoveryRequested(t, a) {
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
	fakeControlDataTL(t, a, "shut down", 1)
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
// and the target; restarted as the holder it would re-enter targeted recovery. pg_control says
// the data was a primary, and the adopted restore record proves the restore promoted, so neither
// is a restore in flight.
func TestPromotedRestoreClearsLeftoverRecoverySignal(t *testing.T) {
	for name, tc := range map[string]struct {
		state  string
		holder bool
		files  []string
	}{
		"demoted standby":   {"shut down", false, []string{"recovery.signal", "standby.signal"}},
		"holder read-write": {"in production", true, []string{"recovery.signal"}},
	} {
		t.Run(name, func(t *testing.T) {
			pm := &fakePostmaster{}
			a := newTestAgent(t, pm, &fakeDCS{leader: tc.holder})
			writePGDATAFiles(t, a, tc.files...)
			fakeControlData(t, a, tc.state)
			writeRestoreRecord(t, a, unadoptedRestore+"adoptedAt=2026-12-04T09:40:00Z\n")
			obs := reconcile.Observation{HoldLease: tc.holder, Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: !tc.holder}}
			if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
				t.Fatalf("act: %v", err)
			}
			if !pm.started {
				t.Fatal("the node must start")
			}
			if exists(t, a, "recovery.signal") || autoConfHasTargets(t, a) {
				t.Fatal("a leftover recovery.signal and its target must be removed")
			}
		})
	}
}

// #406 review: recovery.signal and a target on primary-state data with no label and no record is
// either a restore staged from a cold copy, a storage snapshot or an offline backup, or the
// leftover of a restore that promoted. Stripping the first lands the restore at the wrong point;
// keeping the second re-enters a stale target. The start is refused naming both fixes, and the
// marker fix resolves it.
func TestUnprovenPrimaryStateRecoverySignalRefusesUntilResolved(t *testing.T) {
	for _, state := range []string{"shut down", "in production"} {
		t.Run(state, func(t *testing.T) {
			pm := &fakePostmaster{}
			a := newTestAgent(t, pm, &fakeDCS{leader: true})
			writePGDATAFiles(t, a, "recovery.signal")
			fakeControlData(t, a, state)
			obs := reconcile.Observation{HoldLease: true, Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: false}}
			err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs)
			if !errors.Is(err, errRecoveryFilesUnresolved) || !strings.Contains(err.Error(), a.cfg.StagedRestorePath()) {
				t.Fatalf("want a refusal naming the marker, got %v", err)
			}
			if pm.started || !autoConfHasTargets(t, a) || !exists(t, a, "recovery.signal") {
				t.Fatal("nothing may start or change")
			}
			if err := os.WriteFile(a.cfg.StagedRestorePath(), []byte("operator\n"), 0o600); err != nil {
				t.Fatal(err)
			}
			if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
				t.Fatalf("act after marking: %v", err)
			}
			if !pm.started || !autoConfHasTargets(t, a) || !exists(t, a, "recovery.signal") {
				t.Fatal("a restore the operator marked must start with its target")
			}
		})
	}
}

// recovery.signal without a stop target on primary-state data has nothing to strip; removing it
// could cut an end-of-archive restore short, so it stays.
func TestPrimaryStateRecoverySignalWithoutTargetIsALeftover(t *testing.T) {
	pm := &fakePostmaster{}
	a := newTestAgent(t, pm, &fakeDCS{leader: true})
	if err := os.WriteFile(filepath.Join(a.cfg.PGDATA, "postgresql.auto.conf"), []byte("restore_command = 'x'\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(a.cfg.PGDATA, "recovery.signal"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	fakeControlData(t, a, "shut down")
	fakePostgresC(t, a, "", "", false)
	obs := reconcile.Observation{HoldLease: true, Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: false}}
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
		t.Fatalf("act: %v", err)
	}
	// #406 review: with no label and no restore claim this is the leftover of a restore that
	// promoted in standby mode; kept, every restart would re-enter archive recovery.
	if !pm.started || exists(t, a, "recovery.signal") {
		t.Fatal("recovery.signal without a target or a claim on primary data must go")
	}
}

// #406 review: a cold-copy restore may set its target in postgresql.conf or an included file,
// which the agent does not edit. recovery.signal with no auto.conf target goes only when the
// effective configuration proves no stop target is set; otherwise, or when it cannot be read, the
// start is refused and the files stay.
func TestStopLessSignalRefusedWhenTargetIsSetElsewhereOrUnreadable(t *testing.T) {
	for name, fail := range map[string]bool{"target in postgresql.conf": false, "postgres -C fails": true} {
		t.Run(name, func(t *testing.T) {
			pm := &fakePostmaster{}
			a := newTestAgent(t, pm, &fakeDCS{leader: true})
			if err := os.WriteFile(filepath.Join(a.cfg.PGDATA, "postgresql.auto.conf"), []byte("restore_command = 'x'\n"), 0o600); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(a.cfg.PGDATA, "recovery.signal"), nil, 0o600); err != nil {
				t.Fatal(err)
			}
			fakeControlData(t, a, "shut down")
			fakePostgresC(t, a, "recovery_target_time", "2026-12-04 09:34:25+00", fail)
			err := a.clearStaleRecoveryTargets(context.Background())
			if !errors.Is(err, errRecoveryFilesUnresolved) {
				t.Fatalf("want a refused start, got %v", err)
			}
			if !exists(t, a, "recovery.signal") {
				t.Fatal("recovery.signal must stay until the operator resolves it")
			}
		})
	}
}

// #406 review: a restore staged in standby mode (standby.signal and a target, no recovery.signal)
// is classified too. Restarted mid-replay, its restore record keeps the target; without any
// claim, the same shape is a standby that inherited the target, which goes.
func TestStandbyModeRestoreKeepsTargetOnlyWithClaim(t *testing.T) {
	for name, claimed := range map[string]bool{"restore record": true, "no claim": false} {
		t.Run(name, func(t *testing.T) {
			pm := &fakePostmaster{}
			a := newTestAgent(t, pm, &fakeDCS{leader: true})
			writePGDATAFiles(t, a, "standby.signal")
			fakeControlData(t, a, "shut down in recovery")
			if claimed {
				writeRestoreRecord(t, a, unadoptedRestore)
			}
			obs := reconcile.Observation{HoldLease: true, Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: true}}
			if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
				t.Fatalf("act: %v", err)
			}
			if autoConfHasTargets(t, a) != claimed {
				t.Fatalf("target kept = %v, want %v", !claimed, claimed)
			}
		})
	}
}

// A restore in flight keeps recovery_target_action as the restore wrote it on every node: a paused
// restore would have to win the election as a standby, which one below the highwater marker never
// does (#406 review), so the #288 handoff stays as designed.
func TestRestoreInFlightKeepsItsTargetAction(t *testing.T) {
	for name, holder := range map[string]bool{"non-holder": false, "holder": true} {
		t.Run(name, func(t *testing.T) {
			pm := &fakePostmaster{}
			a := newTestAgent(t, pm, &fakeDCS{leader: holder})
			writePGDATAFiles(t, a, "recovery.signal", "standby.signal")
			fakeControlData(t, a, "shut down in recovery")
			writeRestoreRecord(t, a, unadoptedRestore)
			obs := reconcile.Observation{HoldLease: holder, Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: true}}
			if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
				t.Fatalf("act: %v", err)
			}
			b, err := os.ReadFile(filepath.Join(a.cfg.PGDATA, "postgresql.auto.conf"))
			if err != nil {
				t.Fatal(err)
			}
			if string(b) != restoreAutoConf {
				t.Fatalf("holder = %v: auto.conf must be left as the restore wrote it, got %q", holder, b)
			}
		})
	}
}

// #406 review: a kill mid-rewind leaves recovery.signal moved aside; the next start puts it back
// before classifying, so the rewind's position never decides a restore's fate.
func TestStartRestoresRecoverySignalMovedByKilledRewind(t *testing.T) {
	pm := &fakePostmaster{}
	a := newTestAgent(t, pm, &fakeDCS{leader: true})
	writePGDATAFiles(t, a, "standby.signal")
	fakeControlData(t, a, "shut down in recovery")
	writeRestoreRecord(t, a, unadoptedRestore)
	if err := os.WriteFile(mechanism.MovedRecoverySignalPath(a.cfg.PGDATA), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	obs := reconcile.Observation{HoldLease: true, Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: true}}
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
		t.Fatalf("act: %v", err)
	}
	if !recoveryRequested(t, a) || !autoConfHasTargets(t, a) {
		t.Fatal("the moved recovery.signal must be back, and the restore keeps its target")
	}
	if _, err := os.Stat(mechanism.MovedRecoverySignalPath(a.cfg.PGDATA)); !os.IsNotExist(err) {
		t.Fatalf("the marker must be dropped, stat: %v", err)
	}
}

// The staging start records pg_control's timeline in the marker. PostgreSQL consumes the label
// only after writing an in-recovery state, so a restart mid-replay on that same timeline keeps the
// target; once pg_control reads in production with the label gone, the restore promoted -- even
// on the staging timeline (a fast promote has not checkpointed yet) -- and the target goes.
func TestStagedRestoreRecordsTimelineAndKeepsTargetOnSameTimeline(t *testing.T) {
	pm := &fakePostmaster{}
	a := newTestAgent(t, pm, &fakeDCS{leader: true})
	writePGDATAFiles(t, a, "recovery.signal")
	writeLabel(t, a, "START WAL LOCATION: 0/2000028 (file 000000030000000000000002)\nLABEL: Barman backup main 20261204T090000\n")
	fakeControlDataTL(t, a, "shut down", 3)
	obs := reconcile.Observation{HoldLease: true, Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: false}}
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
		t.Fatalf("first start: %v", err)
	}
	b, err := os.ReadFile(a.cfg.StagedRestorePath())
	if err != nil || !strings.Contains(string(b), "timeline=3\n") {
		t.Fatalf("marker must record timeline 3: %q %v", b, err)
	}
	if !strings.Contains(string(b), "label=1\n") {
		t.Fatalf("marker must record the label: %q", b)
	}
	if err := os.Rename(filepath.Join(a.cfg.PGDATA, "backup_label"), filepath.Join(a.cfg.PGDATA, "backup_label.old")); err != nil {
		t.Fatal(err)
	}
	fakeControlDataTL(t, a, "in archive recovery", 3)
	obs.Local.InRecovery = true
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
		t.Fatalf("second start: %v", err)
	}
	if !autoConfHasTargets(t, a) || !recoveryRequested(t, a) {
		t.Fatal("a staged restore restarted mid-replay on its staging timeline must keep its target")
	}
	// It promoted (and died before any tick saw it serving): pg_control in production, same
	// timeline, label consumed.
	for _, f := range []string{"standby.signal", "recovery.signal"} {
		if err := os.Remove(filepath.Join(a.cfg.PGDATA, f)); err != nil && !os.IsNotExist(err) {
			t.Fatal(err)
		}
	}
	fakeControlDataTL(t, a, "in production", 3)
	obs.Local.InRecovery = false
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
		t.Fatalf("third start: %v", err)
	}
	if autoConfHasTargets(t, a) {
		t.Fatal("a staged restore that promoted must lose its target")
	}
}

// #406 review: a fast promote leaves pg_control on the old timeline, so a restart before the next
// serving tick could not tell the restore is over. The Promote itself drops recovery.signal and
// the staged-restore marker.
func TestPromoteDropsRestoreLeftovers(t *testing.T) {
	a := newSlotTestAgent(t, &slotExec{}, config.MechanismNative)
	a.dcs = &fakeDCS{leader: true}
	a.mech = &rewindStubMech{}
	if err := os.WriteFile(filepath.Join(a.cfg.PGDATA, "recovery.signal"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(a.cfg.StagedRestorePath(), []byte("timeline=2\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	// The routing write after the promote has no Service in this fixture and fails; the drop
	// happens right after pg_ctl promote, before any of that bookkeeping.
	_ = a.act(context.Background(), reconcile.Decision{Action: reconcile.Promote},
		reconcile.Observation{HoldLease: true, Local: reconcile.LocalState{HasData: true, Running: true, InRecovery: true}})
	if exists(t, a, "recovery.signal") {
		t.Fatal("the promote must drop recovery.signal")
	}
	if _, err := os.Stat(a.cfg.StagedRestorePath()); !os.IsNotExist(err) {
		t.Fatalf("the promote must drop the staged-restore marker, stat: %v", err)
	}
}

// #406 review: a pg_basebackup -R re-seed (default label, standby.signal) from a primary carrying
// only a timeline pin is not a restore: nothing stops recovery, so the pin goes without a refusal.
func TestDefaultLabelWithOnlyTimelinePinIsNotRefused(t *testing.T) {
	pm := &fakePostmaster{}
	a := newTestAgent(t, pm, &fakeDCS{})
	if err := os.WriteFile(filepath.Join(a.cfg.PGDATA, "postgresql.auto.conf"), []byte("recovery_target_timeline = 'latest'\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(a.cfg.PGDATA, "standby.signal"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	writeLabel(t, a, "START WAL LOCATION: 0/2000028 (file 000000010000000000000002)\nLABEL: pg_basebackup base backup\n")
	obs := reconcile.Observation{Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: true}}
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
		t.Fatalf("act: %v", err)
	}
	b, err := os.ReadFile(filepath.Join(a.cfg.PGDATA, "postgresql.auto.conf"))
	if err != nil {
		t.Fatal(err)
	}
	if !pm.started || strings.Contains(string(b), "recovery_target") {
		t.Fatalf("started=%v auto.conf=%q", pm.started, b)
	}
}

// A clone or rebuild replaces the directory a killed rewind's marker described, so the marker goes.
func TestCloneDropsMovedRecoverySignalMarker(t *testing.T) {
	a := newTestAgent(t, &fakePostmaster{}, &fakeDCS{})
	if err := os.WriteFile(mechanism.MovedRecoverySignalPath(a.cfg.PGDATA), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	a.dropRestoreRecord("test: cloned")
	if _, err := os.Stat(mechanism.MovedRecoverySignalPath(a.cfg.PGDATA)); !os.IsNotExist(err) {
		t.Fatalf("stat: %v", err)
	}
}

// #406 review: every failure resolving the recovery files refuses the start with
// errRecoveryFilesUnresolved, which boot defers instead of exiting.
func TestRecoveryFileErrorsAreUnresolvedNotFatal(t *testing.T) {
	pm := &fakePostmaster{}
	a := newTestAgent(t, pm, &fakeDCS{})
	if err := os.Mkdir(filepath.Join(a.cfg.PGDATA, "postgresql.auto.conf"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := a.clearStaleRecoveryTargets(context.Background()); !errors.Is(err, errRecoveryFilesUnresolved) {
		t.Fatalf("want errRecoveryFilesUnresolved, got %v", err)
	}
}

// pg_rewind (no LABEL line) and the agent's clone copy recovery.signal from a source that
// promoted out of a standby-mode restore and write their own backup_label. Killed before the
// copy's signal is dropped, the next start must not read it as a restore in flight.
func TestRewoundOrClonedCopyIsNotARestoreInFlight(t *testing.T) {
	for name, label := range map[string]string{
		"pg_rewind":   "START WAL LOCATION: 0/5000028 (file 000000030000000000000005)\nCHECKPOINT LOCATION: 0/5000060\nBACKUP METHOD: pg_rewind\n",
		"agent clone": "START WAL LOCATION: 0/2000028 (file 000000010000000000000002)\nLABEL: " + mechanism.CloneLabel + "\n",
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

// #406 review: a standby that inherited recovery.signal and the target (cloned before Follow
// removed the copy, then streaming so Follow never ran again) is cleanly stopped and restarts.
// pg_control reads "shut down in recovery" exactly as an interrupted restore would; with no
// unadopted restore on the volume it is a standby, and keeping the target would promote it.
func TestStrayRecoverySignalOnStoppedStandbyIsNotARestore(t *testing.T) {
	for name, record := range map[string]string{
		"no record":      "",
		"adopted record": unadoptedRestore + "adoptedAt=2026-12-04T09:40:00Z\n",
	} {
		t.Run(name, func(t *testing.T) {
			pm := &fakePostmaster{}
			a := newTestAgent(t, pm, &fakeDCS{})
			writePGDATAFiles(t, a, "recovery.signal", "standby.signal")
			fakeControlData(t, a, "shut down in recovery")
			if record != "" {
				writeRestoreRecord(t, a, record)
			}
			obs := reconcile.Observation{Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: true}}
			if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
				t.Fatalf("act: %v", err)
			}
			if !pm.started {
				t.Fatal("the standby must start")
			}
			if exists(t, a, "recovery.signal") || autoConfHasTargets(t, a) {
				t.Fatal("a standby's stray recovery.signal and its target must be removed")
			}
		})
	}
}

// A restore cleanly stopped mid-replay also reads "shut down in recovery"; its unadopted record
// is what keeps it a restore.
func TestCleanlyStoppedRestoreKeepsRecoveryTargets(t *testing.T) {
	pm := &fakePostmaster{}
	a := newTestAgent(t, pm, &fakeDCS{leader: true})
	writePGDATAFiles(t, a, "recovery.signal", "backup_label.old")
	fakeControlData(t, a, "shut down in recovery")
	writeRestoreRecord(t, a, unadoptedRestore)
	obs := reconcile.Observation{HoldLease: true, Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: true}}
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
		t.Fatalf("act: %v", err)
	}
	if !autoConfHasTargets(t, a) || !recoveryRequested(t, a) {
		t.Fatal("a restore stopped mid-replay must keep its target and recovery.signal")
	}
}

// #406 review: a restore staged with another tool (barman, wal-g, a hand-made label) has not
// started yet; dropping its target would bring it up at the end of its WAL.
func TestForeignRestoreLabelKeepsRecoveryTargets(t *testing.T) {
	pm := &fakePostmaster{}
	a := newTestAgent(t, pm, &fakeDCS{leader: true})
	writePGDATAFiles(t, a, "recovery.signal")
	writeLabel(t, a, "START WAL LOCATION: 0/2000028 (file 000000010000000000000002)\nLABEL: Barman backup main 20261204T090000\n")
	fakeControlDataTL(t, a, "shut down", 1)
	obs := reconcile.Observation{HoldLease: true, Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: false}}
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
		t.Fatalf("act: %v", err)
	}
	if !autoConfHasTargets(t, a) || !exists(t, a, "recovery.signal") {
		t.Fatal("a staged restore must keep its target and recovery.signal")
	}
}

// #406 review: pg_basebackup's default label beside recovery.signal is either an operator's PITR
// restore from a plain pg_basebackup tarball or a clone by an agent from before CloneLabel.
// Neither guess is safe, so the start is refused until the operator marks the restore as staged
// (then the target is kept) or removes the recovery target (then it starts without one).
func TestDefaultBasebackupLabelRefusesUntilResolved(t *testing.T) {
	for name, inRecovery := range map[string]bool{"from a primary": false, "from a standby": true} {
		t.Run(name, func(t *testing.T) {
			pm := &fakePostmaster{}
			a := newTestAgent(t, pm, &fakeDCS{leader: true})
			writePGDATAFiles(t, a, "recovery.signal")
			writeLabel(t, a, "START WAL LOCATION: 0/2000028 (file 000000010000000000000002)\nLABEL: pg_basebackup base backup\n")
			obs := reconcile.Observation{HoldLease: true, Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: inRecovery}}
			err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs)
			if err == nil || !strings.Contains(err.Error(), a.cfg.StagedRestorePath()) {
				t.Fatalf("the ambiguous label must refuse the start and name the marker, got %v", err)
			}
			if pm.started || !autoConfHasTargets(t, a) || !exists(t, a, "recovery.signal") {
				t.Fatal("nothing may start or change")
			}
			if err := os.WriteFile(a.cfg.StagedRestorePath(), []byte("operator\n"), 0o600); err != nil {
				t.Fatal(err)
			}
			if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
				t.Fatalf("act after marking: %v", err)
			}
			if !pm.started || !autoConfHasTargets(t, a) || !recoveryRequested(t, a) {
				t.Fatal("a restore the operator marked as staged must start with its target")
			}
		})
	}
}

// The boot path defers an unclassifiable start to reconcile rather than exiting.
func TestBootDefersUnresolvedRecoveryFiles(t *testing.T) {
	pm := &fakePostmaster{}
	a := newTestAgent(t, pm, &fakeDCS{})
	writePGDATAFiles(t, a, "recovery.signal")
	writeLabel(t, a, "START WAL LOCATION: 0/2000028 (file 000000010000000000000002)\nLABEL: pg_basebackup base backup\n")
	if err := a.clearStaleRecoveryTargets(context.Background()); !errors.Is(err, errRecoveryFilesUnresolved) {
		t.Fatalf("want errRecoveryFilesUnresolved, got %v", err)
	}
}

// #406 review: a restore staged outside restore.sh (barman, wal-g) writes no restore record.
// Its first start keeps the target by its label and leaves the staged-restore marker; restarted
// mid-replay, the label is gone and StartLocal has asserted standby.signal, so the marker is what
// keeps the target. A clone or a finished restore drops it.
func TestUnrecordedRestoreRestartedMidReplayKeepsRecoveryTargets(t *testing.T) {
	for _, state := range []string{"in archive recovery", "shut down in recovery"} {
		t.Run(state, func(t *testing.T) {
			pm := &fakePostmaster{}
			a := newTestAgent(t, pm, &fakeDCS{leader: true})
			writePGDATAFiles(t, a, "recovery.signal")
			writeLabel(t, a, "START WAL LOCATION: 0/2000028 (file 000000010000000000000002)\nLABEL: Barman backup main 20261204T090000\n")
			fakeControlDataTL(t, a, "shut down", 1)
			obs := reconcile.Observation{HoldLease: true, Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: false}}
			if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
				t.Fatalf("first start: %v", err)
			}
			if _, err := os.Stat(a.cfg.StagedRestorePath()); err != nil {
				t.Fatalf("the first start must leave the staged-restore marker: %v", err)
			}
			// PostgreSQL renamed the label on start; the pod is killed mid-replay.
			if err := os.Rename(filepath.Join(a.cfg.PGDATA, "backup_label"), filepath.Join(a.cfg.PGDATA, "backup_label.old")); err != nil {
				t.Fatal(err)
			}
			fakeControlData(t, a, state)
			pm.started = false
			obs.Local.InRecovery = true
			if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
				t.Fatalf("restart: %v", err)
			}
			if !pm.started {
				t.Fatal("the restore must resume")
			}
			if !autoConfHasTargets(t, a) || !recoveryRequested(t, a) {
				t.Fatal("an unrecorded restore restarted mid-replay must keep its target and recovery.signal")
			}
			a.dropRestoreRecord("test: the data directory was cloned")
			if _, err := os.Stat(a.cfg.StagedRestorePath()); !os.IsNotExist(err) {
				t.Fatalf("a clone must drop the staged-restore marker, stat: %v", err)
			}
		})
	}
}

// #406 review: a restore that promoted in standby mode keeps recovery.signal while it serves, and
// every clone or re-seed taken from it would copy the file. The serving primary drops it, and the
// staged-restore marker with it.
func TestServingPrimaryDropsLeftoverRecoverySignal(t *testing.T) {
	pm := &fakePostmaster{running: true}
	a := newTestAgent(t, pm, &fakeDCS{leader: true})
	writePGDATAFiles(t, a, "recovery.signal")
	if err := os.WriteFile(a.cfg.StagedRestorePath(), []byte("x\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	ex := &sqlSpyExec{}
	a.prober = execProber(ex)
	a.dropRestoreLeftoversIfOutOfRecovery(context.Background(), reconcile.Observation{HoldLease: true, Local: reconcile.LocalState{HasData: true, Running: true}})
	if exists(t, a, "recovery.signal") {
		t.Fatal("the serving primary must drop its leftover recovery.signal")
	}
	// #406 review: the target goes too, through ALTER SYSTEM, so copies taken from this server
	// (a re-seed under any label) no longer inherit it.
	want := []string{"ALTER SYSTEM RESET recovery_target_time;", "ALTER SYSTEM RESET recovery_target_action;"}
	if strings.Join(ex.sql, "|") != strings.Join(want, "|") {
		t.Fatalf("sql = %v, want %v", ex.sql, want)
	}
	if _, err := os.Stat(a.cfg.StagedRestorePath()); !os.IsNotExist(err) {
		t.Fatalf("the serving primary must drop the staged-restore marker, stat: %v", err)
	}
}

// Once the staged restore promoted, the marker goes with the leftover recovery.signal: the
// timeline recorded at staging is behind pg_control's, and every promotion starts a new one.
func TestFinishedStagedRestoreDropsMarker(t *testing.T) {
	pm := &fakePostmaster{}
	a := newTestAgent(t, pm, &fakeDCS{leader: true})
	writePGDATAFiles(t, a, "recovery.signal")
	fakeControlDataTL(t, a, "in production", 4)
	if err := os.WriteFile(a.cfg.StagedRestorePath(), []byte("stagedAt=x\ntimeline=3\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	obs := reconcile.Observation{HoldLease: true, Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: false}}
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
		t.Fatalf("act: %v", err)
	}
	if _, err := os.Stat(a.cfg.StagedRestorePath()); !os.IsNotExist(err) {
		t.Fatalf("a finished restore must drop the staged-restore marker, stat: %v", err)
	}
	if exists(t, a, "recovery.signal") || autoConfHasTargets(t, a) {
		t.Fatal("a finished restore's leftovers must go")
	}
}

// #406 review: Start is a no-op on a live postmaster, so nothing may be edited under it.
func TestRunningPostmasterLeavesRecoveryFilesAlone(t *testing.T) {
	pm := &fakePostmaster{running: true}
	a := newTestAgent(t, pm, &fakeDCS{})
	writePGDATAFiles(t, a, "recovery.signal", "standby.signal")
	fakeControlData(t, a, "shut down in recovery")
	if err := a.clearStaleRecoveryTargets(context.Background()); err != nil {
		t.Fatalf("clear: %v", err)
	}
	if !autoConfHasTargets(t, a) || !exists(t, a, "recovery.signal") {
		t.Fatal("files under a running postmaster must not change")
	}
}

func TestStartRefusedWhenRestoreRecordUnreadable(t *testing.T) {
	pm := &fakePostmaster{}
	a := newTestAgent(t, pm, &fakeDCS{})
	writePGDATAFiles(t, a, "recovery.signal", "standby.signal")
	fakeControlData(t, a, "shut down in recovery")
	a.pgbr = pgbackrest.Client{StatusPath: a.cfg.RestoreStatusPath()}
	if err := os.Mkdir(a.cfg.RestoreStatusPath(), 0o700); err != nil {
		t.Fatal(err)
	}
	obs := reconcile.Observation{Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: true}}
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err == nil {
		t.Fatal("an unreadable restore record must refuse the start")
	}
	if pm.started || !autoConfHasTargets(t, a) || !exists(t, a, "recovery.signal") {
		t.Fatal("nothing may start or change")
	}
}

// promoteProbeMech records, at pg_ctl promote time, whether recovery.signal was still on disk.
type promoteProbeMech struct {
	*rewindStubMech
	pgdata         string
	sigAtPromote   bool
	promoteInvoked bool
}

func (m *promoteProbeMech) Promote(context.Context) error {
	m.promoteInvoked = true
	_, err := os.Stat(filepath.Join(m.pgdata, "recovery.signal"))
	m.sigAtPromote = err == nil
	return nil
}

// #406 review: the promote never removes recovery.signal itself. In archive mode PostgreSQL
// unlinks it at the end of recovery and fails FATAL if it is already gone, and Follow can write
// standby.signal under a running archive-mode recovery, so the files on disk at promote time do
// not say which mode is running. A standby-mode start removes it instead (below).
func TestPromoteLeavesRecoverySignalToPostgres(t *testing.T) {
	a := newSlotTestAgent(t, &slotExec{}, config.MechanismNative)
	a.dcs = &fakeDCS{leader: true}
	a.cfg.PGDATA = t.TempDir()
	m := &promoteProbeMech{rewindStubMech: &rewindStubMech{}, pgdata: a.cfg.PGDATA}
	a.mech = m
	for _, f := range []string{"recovery.signal", "standby.signal"} {
		if err := os.WriteFile(filepath.Join(a.cfg.PGDATA, f), nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	_ = a.act(context.Background(), reconcile.Decision{Action: reconcile.Promote},
		reconcile.Observation{HoldLease: true, Local: reconcile.LocalState{HasData: true, Running: true, InRecovery: true}})
	if !m.promoteInvoked || !m.sigAtPromote {
		t.Fatalf("promote invoked=%v, recovery.signal present at promote=%v", m.promoteInvoked, m.sigAtPromote)
	}
}

// #406 review: recovery.signal with no stop target under pg_basebackup's default label is a
// restore to the end of the archive (or a copy carrying a leftover signal): nothing to strip, so
// it starts as is instead of being refused.
func TestDefaultLabelWithoutStopTargetStartsAsIs(t *testing.T) {
	pm := &fakePostmaster{}
	a := newTestAgent(t, pm, &fakeDCS{leader: true})
	conf := "restore_command = 'pgbackrest --stanza=consent archive-get %f \"%p\"'\nrecovery_target_action = 'promote'\n"
	if err := os.WriteFile(filepath.Join(a.cfg.PGDATA, "postgresql.auto.conf"), []byte(conf), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(a.cfg.PGDATA, "recovery.signal"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	writeLabel(t, a, "START WAL LOCATION: 0/2000028 (file 000000010000000000000002)\nLABEL: pg_basebackup base backup\n")
	fakeControlDataTL(t, a, "shut down", 1)
	obs := reconcile.Observation{HoldLease: true, Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: false}}
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
		t.Fatalf("an end-of-archive restore must not be refused: %v", err)
	}
	// Marked, so a restart mid-replay (label renamed, no claim) keeps recovery.signal.
	if _, err := os.Stat(a.cfg.StagedRestorePath()); err != nil {
		t.Fatalf("the end-of-archive restore must be marked as staged: %v", err)
	}
	if !pm.started || !exists(t, a, "recovery.signal") {
		t.Fatalf("started=%v: the restore must start with recovery.signal", pm.started)
	}
}

// #406 review: a re-seed under a custom label from a primary carrying only a timeline pin is not a
// restore; marking it staged would keep the pin for good.
func TestForeignLabelWithOnlyTimelinePinIsNotStaged(t *testing.T) {
	pm := &fakePostmaster{}
	a := newTestAgent(t, pm, &fakeDCS{})
	if err := os.WriteFile(filepath.Join(a.cfg.PGDATA, "postgresql.auto.conf"), []byte("recovery_target_timeline = 'latest'\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(a.cfg.PGDATA, "standby.signal"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	writeLabel(t, a, "START WAL LOCATION: 0/2000028 (file 000000010000000000000002)\nLABEL: nightly reseed\n")
	obs := reconcile.Observation{Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: true}}
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
		t.Fatalf("act: %v", err)
	}
	b, err := os.ReadFile(filepath.Join(a.cfg.PGDATA, "postgresql.auto.conf"))
	if err != nil {
		t.Fatal(err)
	}
	if !pm.started || strings.Contains(string(b), "recovery_target") {
		t.Fatalf("started=%v auto.conf=%q", pm.started, b)
	}
	if _, err := os.Stat(a.cfg.StagedRestorePath()); !os.IsNotExist(err) {
		t.Fatalf("a pin-only re-seed must not be marked staged, stat: %v", err)
	}
}

// #406 review: a non-holder that stopped at its target and promoted itself is out of recovery; its
// staged-restore marker must go then, not only on the holder's serving path, or it would keep the
// old target through the demote and every restart after it. In recovery, nothing is touched.
func TestOutOfRecoveryNodeDropsStagedMarkerWithoutLease(t *testing.T) {
	for name, inRecovery := range map[string]bool{"out of recovery": false, "in recovery": true} {
		t.Run(name, func(t *testing.T) {
			a := newTestAgent(t, &fakePostmaster{running: true}, &fakeDCS{})
			a.prober = execProber(&sqlSpyExec{})
			writePGDATAFiles(t, a, "recovery.signal")
			if err := os.WriteFile(a.cfg.StagedRestorePath(), []byte("timeline=2\n"), 0o600); err != nil {
				t.Fatal(err)
			}
			a.dropRestoreLeftoversIfOutOfRecovery(context.Background(), reconcile.Observation{Local: reconcile.LocalState{HasData: true, Running: true, InRecovery: inRecovery}})
			_, err := os.Stat(a.cfg.StagedRestorePath())
			gone := os.IsNotExist(err)
			if gone == inRecovery || exists(t, a, "recovery.signal") != inRecovery {
				t.Fatalf("inRecovery=%v: marker gone=%v recovery.signal=%v", inRecovery, gone, exists(t, a, "recovery.signal"))
			}
		})
	}
}

// sqlSpyExec records every SQL statement the prober sends and answers with empty output.
type sqlSpyExec struct {
	sql        []string
	inRecovery bool
}

// Run records each statement except the re-probe, which it answers as a node out of recovery
// unless inRecovery is set.
func (e *sqlSpyExec) Run(_ context.Context, _ []string, _ string, args ...string) (string, error) {
	q := args[len(args)-1]
	if strings.Contains(q, "pg_is_in_recovery") {
		if e.inRecovery {
			return "t", nil
		}
		return "f", nil
	}
	e.sql = append(e.sql, q)
	return "", nil
}

// #406 review: maintenance mode means the operator owns the server; the target is left for them.
// #406 review: a server out of recovery has finished its restore whether or not the agent is
// paused, and none of the cleanup changes the running server. Gated on pause, a restore promoted
// during maintenance kept its staged marker through a demote (and replayed to the old target
// again), and a re-seed taken from it copied the target.
func TestPausedServerStillDropsFinishedRestoreLeftovers(t *testing.T) {
	a := newTestAgent(t, &fakePostmaster{running: true}, &fakeDCS{leader: true})
	ex := &sqlSpyExec{}
	a.prober = execProber(ex)
	writePGDATAFiles(t, a, "recovery.signal")
	if err := os.WriteFile(a.cfg.StagedRestorePath(), []byte("timeline=3\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	a.dropRestoreLeftoversIfOutOfRecovery(context.Background(), reconcile.Observation{Paused: true, MarkerUnreadable: true, Local: reconcile.LocalState{HasData: true, Running: true}})
	if len(ex.sql) == 0 || exists(t, a, "recovery.signal") {
		t.Fatalf("a paused server out of recovery must still drop the leftovers, sql = %v", ex.sql)
	}
	if _, err := os.Stat(a.cfg.StagedRestorePath()); !os.IsNotExist(err) {
		t.Fatalf("staged-restore marker must go, stat err = %v", err)
	}
}

// #406 review: PostgreSQL ignores recovery.signal beside standby.signal and, on promotion,
// unlinks only the signal it found at startup, so a standby-mode start removes it: a restore that
// promoted itself and died before a tick saw it serving must not re-enter the old targeted
// recovery. An archive-mode start keeps it for PostgreSQL to unlink.
func TestStandbyModeStartDropsRecoverySignal(t *testing.T) {
	for name, standby := range map[string]bool{"standby mode": true, "archive mode": false} {
		t.Run(name, func(t *testing.T) {
			pm := &fakePostmaster{}
			a := newTestAgent(t, pm, &fakeDCS{leader: true})
			writeRestoreRecord(t, a, unadoptedRestore)
			fakeControlData(t, a, "in archive recovery")
			files := []string{"recovery.signal"}
			if standby {
				files = append(files, "standby.signal")
			}
			writePGDATAFiles(t, a, files...)
			if err := a.startPostgres(context.Background()); err != nil {
				t.Fatalf("start: %v", err)
			}
			if !pm.started || exists(t, a, "recovery.signal") == standby {
				t.Fatalf("standby=%v: started=%v recovery.signal kept=%v", standby, pm.started, exists(t, a, "recovery.signal"))
			}
			if !autoConfHasTargets(t, a) {
				t.Fatal("the in-flight restore keeps its target")
			}
			// The removed signal was part of the restore's evidence; the marker carries it.
			if _, err := os.Stat(a.cfg.StagedRestorePath()); (err == nil) != standby {
				t.Fatalf("standby=%v: staged marker stat err = %v", standby, err)
			}
		})
	}
}

// #406 review: the leftover drop runs under opMu and re-probes there; a node a concurrent restart
// brought back up in recovery is left alone, whatever the tick observed before the lock.
func TestLeftoverDropReprobesBeforeTouchingFiles(t *testing.T) {
	a := newTestAgent(t, &fakePostmaster{running: true}, &fakeDCS{leader: true})
	ex := &sqlSpyExec{inRecovery: true}
	a.prober = execProber(ex)
	writePGDATAFiles(t, a, "recovery.signal")
	if err := os.WriteFile(a.cfg.StagedRestorePath(), []byte("timeline=3\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	a.dropRestoreLeftoversIfOutOfRecovery(context.Background(), reconcile.Observation{HoldLease: true, Local: reconcile.LocalState{HasData: true, Running: true}})
	if len(ex.sql) != 0 || !exists(t, a, "recovery.signal") {
		t.Fatalf("a node back in recovery must be left alone, sql = %v", ex.sql)
	}
	if _, err := os.Stat(a.cfg.StagedRestorePath()); err != nil {
		t.Fatalf("the staged marker must stay, stat: %v", err)
	}
}

// #406 review: with the staged-restore marker, a restore staged in standby mode (standby.signal
// and a target, no recovery.signal) keeps its target on data pg_control says was a primary; the
// documented way to keep it has to work.
func TestStandbyModeStagedRestoreKeepsTargetWithMarker(t *testing.T) {
	pm := &fakePostmaster{}
	a := newTestAgent(t, pm, &fakeDCS{})
	writePGDATAFiles(t, a, "standby.signal")
	fakeControlDataTL(t, a, "shut down", 3)
	if err := os.WriteFile(a.cfg.StagedRestorePath(), []byte("operator\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	obs := reconcile.Observation{Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: false}}
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
		t.Fatalf("act: %v", err)
	}
	if !autoConfHasTargets(t, a) {
		t.Fatal("a marked standby-mode restore must keep its target")
	}
	if _, err := os.Stat(a.cfg.StagedRestorePath()); err != nil {
		t.Fatalf("the marker must stay until the restore is over: %v", err)
	}
}

// Known limitation (#406 review): a restore staged without a label from a standby's copy reads
// exactly like a standby that inherited the files, so it keeps its target only with the
// staged-restore marker.
func TestStandbyDataRestoreKeepsTargetOnlyWithMarker(t *testing.T) {
	for name, marked := range map[string]bool{"marked": true, "unmarked": false} {
		t.Run(name, func(t *testing.T) {
			pm := &fakePostmaster{}
			a := newTestAgent(t, pm, &fakeDCS{})
			writePGDATAFiles(t, a, "recovery.signal")
			fakeControlData(t, a, "shut down in recovery")
			if marked {
				if err := os.WriteFile(a.cfg.StagedRestorePath(), []byte("operator\n"), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			obs := reconcile.Observation{Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: true}}
			if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, obs); err != nil {
				t.Fatalf("act: %v", err)
			}
			if autoConfHasTargets(t, a) != marked {
				t.Fatalf("marked=%v: target kept=%v", marked, !marked)
			}
		})
	}
}

// #406 review: targets are cleared before recovery.signal. When the signal cannot be removed, the
// retry sees it without a stop target, and with no claim that is still a leftover, so primary data
// never starts in archive recovery on it.
func TestHalfFinishedCleanupTreatsSignalAsLeftover(t *testing.T) {
	a := newTestAgent(t, &fakePostmaster{}, &fakeDCS{leader: true})
	writePGDATAFiles(t, a, "recovery.signal")
	fakeControlData(t, a, "shut down")
	if err := os.WriteFile(filepath.Join(a.cfg.PGDATA, "postgresql.auto.conf"), []byte("restore_command = 'x'\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	fakePostgresC(t, a, "", "", false)
	if err := a.clearStaleRecoveryTargets(context.Background()); err != nil {
		t.Fatalf("clear: %v", err)
	}
	if exists(t, a, "recovery.signal") {
		t.Fatal("a stop-less recovery.signal without a claim must go on the retry")
	}
}

// #406 review: a staged restore that promoted itself and died before a tick saw it out of recovery
// (and before a checkpoint moved the timeline) reads in production on the staged timeline; the
// recorded staging state shows it promoted, so the target goes instead of being replayed again.
func TestStagedRestorePromotedBeforeCheckpointDropsTarget(t *testing.T) {
	pm := &fakePostmaster{}
	a := newTestAgent(t, pm, &fakeDCS{})
	writePGDATAFiles(t, a, "standby.signal")
	fakeControlDataTL(t, a, "in production", 3)
	if err := os.WriteFile(a.cfg.StagedRestorePath(), []byte("stagedAt=x\ntimeline=3\nstate=shut down\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	obs := reconcile.Observation{Local: reconcile.LocalState{HasData: true, Running: false, InRecovery: false}}
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartRecovery}, obs); err != nil {
		t.Fatalf("act: %v", err)
	}
	if autoConfHasTargets(t, a) {
		t.Fatal("a staged restore that already promoted must lose its target")
	}
	if _, err := os.Stat(a.cfg.StagedRestorePath()); !os.IsNotExist(err) {
		t.Fatalf("the marker must go with it, stat: %v", err)
	}
}

// #406 review: a failed ALTER SYSTEM RESET (allow_alter_system=off) is retried at most once a
// minute, not on every tick.
func TestFailedTargetResetIsThrottled(t *testing.T) {
	a := newTestAgent(t, &fakePostmaster{running: true}, &fakeDCS{leader: true})
	ex := &failingSQLExec{}
	a.prober = execProber(ex)
	writePGDATAFiles(t, a)
	obs := reconcile.Observation{HoldLease: true, Local: reconcile.LocalState{HasData: true, Running: true}}
	a.dropRestoreLeftoversIfOutOfRecovery(context.Background(), obs)
	first := ex.calls
	if first == 0 {
		t.Fatal("the reset must be attempted")
	}
	a.dropRestoreLeftoversIfOutOfRecovery(context.Background(), obs)
	if ex.calls != first {
		t.Fatalf("a failed reset must not be retried on the next tick: calls %d -> %d", first, ex.calls)
	}
}

type failingSQLExec struct{ calls int }

// Run answers the re-probe as a node out of recovery and fails every other statement.
func (e *failingSQLExec) Run(_ context.Context, _ []string, _ string, args ...string) (string, error) {
	if strings.Contains(args[len(args)-1], "pg_is_in_recovery") {
		return "f", nil
	}
	e.calls++
	return "", errors.New("ERROR:  ALTER SYSTEM is not allowed in this environment")
}
