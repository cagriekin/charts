package main

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/cagriekin/pg-ha-agent/internal/reconcile"
)

const recoveryPanicTail = `2026-12-01 10:00:00.000 UTC [41] LOG:  starting PostgreSQL 18.1 on x86_64-pc-linux-gnu
2026-12-01 10:00:00.010 UTC [44] LOG:  entering standby mode
2026-12-01 10:00:00.020 UTC [44] PANIC:  could not locate a valid checkpoint record at 0/5000060
2026-12-01 10:00:00.030 UTC [41] LOG:  startup process (PID 44) was terminated by signal 6: Aborted
`

var stoppedStandby = reconcile.Observation{Local: reconcile.LocalState{HasData: true, InRecovery: true}}

// failStart runs one StartLocal and observes the postmaster dead afterwards, the way a start that
// PANICs in recovery looks on the next tick.
func failStart(t *testing.T, a *agent, pm *fakePostmaster) reconcile.Observation {
	t.Helper()
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, stoppedStandby); err != nil {
		t.Fatalf("act: %v", err)
	}
	pm.running = false
	o := stoppedStandby
	a.observeStandbyStartFailures(&o, false)
	return o
}

// #404: only starts that die on a recovery-specific PANIC count, and the third one raises
// StandbyUnstartable. A start that exits for any other reason (a bad setting, an OOM kill) never
// counts, so it cannot cost every standby a base backup.
func TestStandbyStartsThatDieOnTheirDataRaiseStandbyUnstartable(t *testing.T) {
	pm := &fakePostmaster{outputTail: "[41] FATAL:  configuration file contains errors\n"}
	a := newTestAgent(t, pm, &fakeDCS{})
	for i := 0; i < 5; i++ {
		if o := failStart(t, a, pm); o.StandbyUnstartable || a.standbyStartFailures != 0 {
			t.Fatalf("a start that did not die on its data was counted: failures=%d", a.standbyStartFailures)
		}
	}
	pm.outputTail = recoveryPanicTail
	for i := 1; i < standbyStartFailureLimit; i++ {
		if o := failStart(t, a, pm); o.StandbyUnstartable {
			t.Fatalf("unstartable after %d failed starts, want it only at %d", i, standbyStartFailureLimit)
		}
	}
	o := failStart(t, a, pm)
	if !o.StandbyUnstartable || o.UnstartableRecloneBlocked {
		t.Fatalf("want unstartable and not spent after %d failed starts, got %+v", standbyStartFailureLimit, o)
	}
	a.publishStandbyUnstartable()
	if !strings.Contains(metricsText(a.metr), "pg_ha_agent_standby_unstartable 1") {
		t.Fatal("the gauge must page once starts keep failing")
	}
}

// A postmaster that is alive but not yet serving (replaying) has not failed, and a Start that
// failed outright launched nothing, so neither is counted.
func TestOnlyAStartThatRanAndDiedIsCounted(t *testing.T) {
	pm := &fakePostmaster{outputTail: recoveryPanicTail}
	a := newTestAgent(t, pm, &fakeDCS{})
	a.standbyStartPending = true
	o := stoppedStandby
	o.LocalProcessAlive = true
	a.observeStandbyStartFailures(&o, false)
	if a.standbyStartFailures != 0 || !a.standbyStartPending {
		t.Fatalf("a live, still-starting postmaster was counted: failures=%d pending=%v", a.standbyStartFailures, a.standbyStartPending)
	}
	a.standbyStartPending = false
	pm.startErr = errors.New("exec failed")
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.StartLocal}, stoppedStandby); err == nil {
		t.Fatal("want the start error")
	}
	if a.standbyStartPending {
		t.Fatal("a start that failed outright must not be pending: it would re-read the previous start's PANIC")
	}
}

// A start clears the count only after it has served for standbyServeProof: a hot standby serves at
// consistency and can still PANIC later in replay.
func TestServingForTheProofWindowClearsTheCount(t *testing.T) {
	a := newTestAgent(t, &fakePostmaster{}, &fakeDCS{})
	a.standbyStartFailures, a.standbyStartPending = standbyStartFailureLimit, true
	o := reconcile.Observation{Local: reconcile.LocalState{HasData: true, InRecovery: true, Running: true}, LocalProcessAlive: true}
	a.observeStandbyStartFailures(&o, false)
	if a.standbyStartFailures != standbyStartFailureLimit {
		t.Fatal("one serving tick must not clear the count")
	}
	a.publishStandbyUnstartable()
	if !strings.Contains(metricsText(a.metr), "pg_ha_agent_standby_unstartable 0") {
		t.Fatal("a serving node is not stuck")
	}
	a.standbyServingSince = time.Now().Add(-standbyServeProof)
	a.observeStandbyStartFailures(&o, false)
	if a.standbyStartFailures != 0 || a.standbyStartPending {
		t.Fatalf("serving for the proof window must clear the count: failures=%d pending=%v", a.standbyStartFailures, a.standbyStartPending)
	}
}

// Pause-gated: starts while paused are the operator's (an in-place PITR restore) and are not
// counted; the count is kept while paused so the page stands, and the first tick after a resume
// drops it, since the data may have changed underneath it.
func TestAPauseKeepsTheCountAndAResumeDropsIt(t *testing.T) {
	a := newTestAgent(t, &fakePostmaster{outputTail: recoveryPanicTail}, &fakeDCS{})
	a.standbyStartFailures, a.standbyStartPending = standbyStartFailureLimit-1, true
	o := stoppedStandby
	a.observeStandbyStartFailures(&o, true)
	if a.standbyStartFailures != standbyStartFailureLimit-1 || a.standbyStartPending || o.StandbyUnstartable {
		t.Fatalf("paused: want the count kept and nothing counted or offered, got failures=%d pending=%v unstartable=%v", a.standbyStartFailures, a.standbyStartPending, o.StandbyUnstartable)
	}
	a.standbyStartPending = true
	o = stoppedStandby
	a.observeStandbyStartFailures(&o, false)
	if a.standbyStartFailures != 0 || a.standbyStartPending {
		t.Fatalf("a resume must drop the count: failures=%d pending=%v", a.standbyStartFailures, a.standbyStartPending)
	}
}

// An unreadable marker is not a pause: one failed apiserver read must neither count a start nor
// arm the resume reset that would wipe the count and resolve the page.
func TestAnUnreadableMarkerTickNeitherCountsNorResets(t *testing.T) {
	a := newTestAgent(t, &fakePostmaster{outputTail: recoveryPanicTail}, &fakeDCS{})
	a.standbyStartFailures = standbyStartFailureLimit - 1
	a.standbyStartPending = true
	// observe skips observeStandbyStartFailures on an unreadable tick, so the pause state and the
	// pending start are untouched, and the next readable tick counts the dead start.
	o := stoppedStandby
	a.observeStandbyStartFailures(&o, false)
	if a.standbyStartFailures != standbyStartFailureLimit || !o.StandbyUnstartable {
		t.Fatalf("the start pending across an unreadable tick must still count: failures=%d", a.standbyStartFailures)
	}
}

// If the directory beside PGDATA cannot be read, whether a kept copy exists is unknown, and the
// re-clone counts as spent: a second copy could fill the volume.
func TestAnUnreadableParentSpendsTheReclone(t *testing.T) {
	a := newTestAgent(t, &fakePostmaster{}, &fakeDCS{})
	parent := filepath.Dir(filepath.Clean(a.cfg.PGDATA))
	if err := os.Chmod(parent, 0o000); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(parent, 0o700) })
	if _, err := os.ReadDir(parent); err == nil {
		t.Skip("running with privileges that read a mode-000 directory")
	}
	a.standbyStartFailures = standbyStartFailureLimit
	o := stoppedStandby
	a.observeStandbyStartFailures(&o, false)
	if !o.StandbyUnstartable || !o.UnstartableRecloneBlocked {
		t.Fatalf("want unstartable and spent, got %+v", o)
	}
}

func newRecloneTestAgent(t *testing.T) (*agent, *fakePostmaster, *rewindStubMech) {
	t.Helper()
	pm := &fakePostmaster{}
	a := newFollowTestAgentWithPM(t, &scriptedExec{walRcv: ""}, pm)
	m := &rewindStubMech{}
	a.mech = m
	a.dcs = &fakeDCS{holder: "pg-1"}
	a.standbyStartFailures = standbyStartFailureLimit
	orig := cloneFits
	cloneFits = func(string) error { return nil }
	t.Cleanup(func() { cloneFits = orig })
	return a, pm, m
}

// No room for a second copy: the re-clone is refused before PGDATA moves, and it proceeds on its
// own once space is freed (the check is a statfs, re-run every tick).
func TestRecloneLocalRefusesWithoutRoomForTheKeptCopy(t *testing.T) {
	a, _, m := newRecloneTestAgent(t)
	cloneFits = func(string) error { return errors.New("no room") }
	err := a.act(context.Background(), reconcile.Decision{Action: reconcile.RecloneLocal, Target: "pg-1"}, stoppedStandby)
	if err == nil || m.clones != 0 {
		t.Fatalf("want a refusal and no clone, got err=%v clones=%d", err, m.clones)
	}
	if kept, _ := a.keptUnstartableCopies(); len(kept) != 0 {
		t.Fatalf("must not move PGDATA aside, got %v", kept)
	}
	cloneFits = func(string) error { return nil }
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.RecloneLocal, Target: "pg-1"}, stoppedStandby); err != nil || m.clones != 1 {
		t.Fatalf("once space is freed the re-clone must run: err=%v clones=%d", err, m.clones)
	}
}

// #404: the re-clone moves PGDATA aside and KEEPS it (it may hold WAL the leader never had), clones
// without pg_rewind, and starts the fresh copy. The kept copy is the budget: while it exists no
// second re-clone is offered.
func TestRecloneLocalKeepsTheOldCopyAndSpendsTheBudget(t *testing.T) {
	a, pm, m := newRecloneTestAgent(t)
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.RecloneLocal, Target: "pg-1"}, stoppedStandby); err != nil {
		t.Fatalf("act: %v", err)
	}
	if m.clones != 1 || m.rejoins != 0 || m.reclones != 0 {
		t.Fatalf("want one plain clone, got clones=%d rejoins=%d reclones=%d", m.clones, m.rejoins, m.reclones)
	}
	kept, err := a.keptUnstartableCopies()
	if err != nil || len(kept) != 1 {
		t.Fatalf("want one kept copy, got %v (%v)", kept, err)
	}
	if _, err := os.Stat(filepath.Join(kept[0], "PG_VERSION")); err != nil {
		t.Fatalf("the kept copy must hold the old data: %v", err)
	}
	if !pm.started || a.followUpstream != "pg-1" {
		t.Fatalf("the re-cloned node must be started following the holder: started=%v upstream=%q", pm.started, a.followUpstream)
	}
	if a.standbyStartFailures != 0 || !a.standbyStartPending {
		t.Fatalf("a completed clone resets the count and its start is pending: failures=%d pending=%v", a.standbyStartFailures, a.standbyStartPending)
	}
	a.standbyStartFailures = standbyStartFailureLimit
	o := stoppedStandby
	a.observeStandbyStartFailures(&o, false)
	if !o.UnstartableRecloneBlocked {
		t.Fatal("a kept copy must spend the re-clone")
	}
}

// A clone that fails keeps the old copy, discards the torn PGDATA (so the next tick takes the
// ordinary BootstrapClone path) and keeps the count, so the gauge pages.
func TestAFailedRecloneKeepsTheOldCopyAndTheCount(t *testing.T) {
	a, pm, m := newRecloneTestAgent(t)
	m.cloneErr = errors.New("base backup failed")
	err := a.act(context.Background(), reconcile.Decision{Action: reconcile.RecloneLocal, Target: "pg-1"}, stoppedStandby)
	if err == nil || !strings.Contains(err.Error(), "kept at") {
		t.Fatalf("want the error naming the kept copy, got %v", err)
	}
	if pm.started {
		t.Fatal("a failed re-clone must not start postgres")
	}
	if kept, _ := a.keptUnstartableCopies(); len(kept) != 1 {
		t.Fatalf("the old copy must be kept, got %v", kept)
	}
	a.publishStandbyUnstartable()
	if a.standbyStartFailures != standbyStartFailureLimit || !strings.Contains(metricsText(a.metr), "pg_ha_agent_standby_unstartable 1") {
		t.Fatalf("a failed re-clone must keep paging: failures=%d", a.standbyStartFailures)
	}
}

// The re-clone re-asserts what Decide sampled: not the lease holder itself, the target still holds
// the lease, and the postmaster is stopped. Each refusal leaves PGDATA where it is.
func TestRecloneLocalRefusals(t *testing.T) {
	for name, setup := range map[string]func(a *agent, pm *fakePostmaster){
		"holder changed": func(a *agent, _ *fakePostmaster) { a.dcs = &fakeDCS{holder: "pg-2"} },
		"self holds":     func(a *agent, _ *fakePostmaster) { a.dcs = &fakeDCS{holder: "pg-1", leader: true} },
		"running":        func(_ *agent, pm *fakePostmaster) { pm.running = true },
	} {
		t.Run(name, func(t *testing.T) {
			a, pm, m := newRecloneTestAgent(t)
			setup(a, pm)
			_ = a.act(context.Background(), reconcile.Decision{Action: reconcile.RecloneLocal, Target: "pg-1"}, stoppedStandby)
			if m.clones != 0 {
				t.Fatal("must not clone")
			}
			if kept, _ := a.keptUnstartableCopies(); len(kept) != 0 {
				t.Fatalf("must not move PGDATA aside, got %v", kept)
			}
			// A transient holder change retries next tick; a refusal falls through to the
			// ordinary start arms until the next failed start.
			if want := name != "holder changed"; a.unstartableRecloneRefused != want {
				t.Fatalf("refused=%v, want %v", a.unstartableRecloneRefused, want)
			}
		})
	}
}

// A refused re-clone blocks RecloneLocal only until the next counted failed start, so Decide
// returns to StartLocal/RejoinForward in between instead of re-choosing RecloneLocal every tick.
func TestARefusedRecloneFallsThroughUntilTheNextFailedStart(t *testing.T) {
	pm := &fakePostmaster{outputTail: recoveryPanicTail}
	a := newTestAgent(t, pm, &fakeDCS{})
	for i := 0; i < standbyStartFailureLimit; i++ {
		failStart(t, a, pm)
	}
	a.unstartableRecloneRefused = true
	o := stoppedStandby
	a.observeStandbyStartFailures(&o, false)
	if !o.StandbyUnstartable || !o.UnstartableRecloneBlocked {
		t.Fatalf("a refused re-clone must block RecloneLocal, got %+v", o)
	}
	if o := failStart(t, a, pm); !o.StandbyUnstartable || o.UnstartableRecloneBlocked {
		t.Fatalf("the next failed start must re-arm the re-clone, got %+v", o)
	}
}

// Every kept copy is published, so an automatic re-clone always pages after the fact.
func TestKeptCopiesArePublished(t *testing.T) {
	a := newTestAgent(t, &fakePostmaster{}, &fakeDCS{})
	if err := os.MkdirAll(a.unstartableCopyPrefix()+"20261201T000000Z", 0o700); err != nil {
		t.Fatal(err)
	}
	a.publishStandbyUnstartable()
	if !strings.Contains(metricsText(a.metr), "pg_ha_agent_unstartable_copies_kept 1") {
		t.Fatal("a kept copy must be published")
	}
}

// A volume with user tablespaces is refused before PGDATA moves aside: pg_basebackup could not
// recreate them while the kept copy's links occupy their paths.
func TestRecloneLocalRefusesUserTablespaces(t *testing.T) {
	a, _, m := newRecloneTestAgent(t)
	if err := os.MkdirAll(filepath.Join(a.cfg.PGDATA, "pg_tblspc"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(t.TempDir(), filepath.Join(a.cfg.PGDATA, "pg_tblspc", "16384")); err != nil {
		t.Fatal(err)
	}
	if err := a.act(context.Background(), reconcile.Decision{Action: reconcile.RecloneLocal, Target: "pg-1"}, stoppedStandby); err == nil || m.clones != 0 {
		t.Fatalf("want a refusal and no clone, got err=%v clones=%d", err, m.clones)
	}
	if kept, _ := a.keptUnstartableCopies(); len(kept) != 0 || !a.unstartableRecloneRefused {
		t.Fatalf("want PGDATA in place and the refusal recorded, kept=%v refused=%v", kept, a.unstartableRecloneRefused)
	}
}

func TestDataUnrecoverableEvidence(t *testing.T) {
	for _, c := range []struct {
		line string
		want bool
	}{
		{"[44] PANIC:  could not locate a valid checkpoint record at 0/5000060", true},
		{"[44] PANIC:  invalid checkpoint record", true},
		{"[44] PANIC:  WAL contains references to invalid pages", true},
		{"[44] PANIC:  could not find redo location 0/5000028 referenced by checkpoint record at 0/5000060", true},
		{"[44] PANIC:  XX000: could not locate a valid checkpoint record at 0/5000060", true},
		{"[44] PANIC:  unexpected timeline ID 4 (after 3) in checkpoint record", false},
		{"[44] LOG:  statement: SELECT 'PANIC:  could not locate a valid checkpoint record'", false},
		{"[41] LOG:  startup process (PID 44) was terminated by signal 6: Aborted", false},
		{"[44] PANIC:  could not write to file \"global/pg_control\": No space left on device (checkpoint record)", false},
		{"[44] FATAL:  could not locate required checkpoint record at 0/5000060", false},
		{"[44] FATAL:  invalid checkpoint record", false},
		{"[44] FATAL:  requested timeline 4 is not a child of this server's history", false},
		{"[44] FATAL:  requested timeline 4 does not contain minimum recovery point 0/9000000 on timeline 3", false},
		{"[41] LOG:  startup process (PID 44) was terminated by signal 9: Killed", false},
		{"[41] FATAL:  configuration file \"/etc/postgresql/conf.d/x.conf\" contains errors", false},
	} {
		if got := dataUnrecoverableEvidence("LOG:  starting\n"+c.line+"\n") != ""; got != c.want {
			t.Errorf("%q: evidence=%v, want %v", c.line, got, c.want)
		}
	}
	// Storage trouble logged just before the PANIC is not bad data; elsewhere in the tail (a
	// transient archive read minutes earlier) it does not hide a real PANIC.
	panicLine := "[44] PANIC:  could not locate a valid checkpoint record at 0/5000060\n"
	io := "[44] LOG:  could not read from log segment 000000030000000000000005, offset 0: Input/output error\n"
	if got := dataUnrecoverableEvidence("LOG:  starting\n" + io + panicLine); got != "" {
		t.Errorf("storage error right before the PANIC: evidence=%q, want none", got)
	}
	if got := dataUnrecoverableEvidence(io + "LOG:  entering standby mode\n" + panicLine); got == "" {
		t.Error("an unrelated earlier storage line must not hide the PANIC")
	}
}
