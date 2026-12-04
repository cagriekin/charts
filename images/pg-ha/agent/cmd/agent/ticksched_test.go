package main

import (
	"testing"
	"time"

	"github.com/cagriekin/pg-ha-agent/internal/reconcile"
)

func TestNextTickDelay(t *testing.T) {
	const iv = 5 * time.Second
	n := 0
	for i := 1; i <= maxFollowUps; i++ {
		if d := nextTickDelay(true, &n, 100*time.Millisecond, iv); d != followUpDelay {
			t.Fatalf("follow-up %d: got %v, want %v", i, d, followUpDelay)
		}
	}
	// An action that keeps "changing" state (a postmaster that dies after every Start) must
	// settle at the interval, not earn a fresh run of follow-ups every fourth tick (#402 review).
	for i := 0; i < 3; i++ {
		if d := nextTickDelay(true, &n, 100*time.Millisecond, iv); d != iv-100*time.Millisecond {
			t.Fatalf("past maxFollowUps change %d must wait the interval, got %v", i, d)
		}
	}
	if d := nextTickDelay(false, &n, 0, iv); d != iv || n != 0 {
		t.Fatalf("a tick that changed nothing resets the run, got %v (followUps %d)", d, n)
	}
	if d := nextTickDelay(true, &n, 0, iv); d != followUpDelay {
		t.Fatalf("a new change after the reset earns a follow-up again, got %v", d)
	}
	if d := nextTickDelay(false, &n, time.Second, iv); d != 4*time.Second || n != 0 {
		t.Fatalf("no change: due interval after the tick started, got %v (followUps %d)", d, n)
	}
	if d := nextTickDelay(false, &n, 7*time.Second, iv); d != 0 {
		t.Fatalf("a tick longer than the interval is followed at once, got %v", d)
	}
	// An interval shorter than followUpDelay: a follow-up is never later than the cadence.
	if d := nextTickDelay(true, &n, 0, 500*time.Millisecond); d != 500*time.Millisecond {
		t.Fatalf("follow-up with a sub-second interval: got %v, want the interval", d)
	}
}

// Steady-state decisions must never earn a follow-up, or a healthy node would tick at
// followUpDelay forever.
func TestFollowUpActionsExcludeSteadyState(t *testing.T) {
	for _, act := range []reconcile.Action{reconcile.NoOp, reconcile.Wait, reconcile.Follow, reconcile.StayPrimary} {
		if followUpActions[act] {
			t.Errorf("%s is a steady-state decision and must not be a follow-up action", act)
		}
	}
	// Anything that can lead to a writer keeps the interval cadence, so a failover keeps the
	// old primary's full interval of fencing margin (#402 review).
	for _, act := range []reconcile.Action{reconcile.StartLocal, reconcile.StartRecovery, reconcile.Promote, reconcile.RejoinForward, reconcile.RestartLocal} {
		if followUpActions[act] {
			t.Errorf("%s can lead to a writer and must not be a follow-up action", act)
		}
	}
	for _, act := range []reconcile.Action{reconcile.BootstrapInitdb, reconcile.BootstrapClone} {
		if !followUpActions[act] {
			t.Errorf("%s is a bootstrap step and should be followed up", act)
		}
	}
}

// Only the start of data this node just initdb'd extends the chain; a start after a clone, or
// any other StartLocal, is the step before a possible promote and keeps the interval.
func TestEarnsFollowUp(t *testing.T) {
	cases := []struct {
		act, prev reconcile.Action
		want      bool
	}{
		{reconcile.BootstrapInitdb, reconcile.Wait, true},
		{reconcile.BootstrapClone, reconcile.Wait, true},
		{reconcile.StartLocal, reconcile.BootstrapInitdb, true},
		{reconcile.StartLocal, reconcile.BootstrapClone, false},
		{reconcile.StartLocal, reconcile.Follow, false},
		{reconcile.Promote, reconcile.StartLocal, false},
		{reconcile.StartRecovery, reconcile.BootstrapInitdb, false},
	}
	for _, tc := range cases {
		if got := earnsFollowUp(tc.act, tc.prev); got != tc.want {
			t.Errorf("earnsFollowUp(%s, prev %s) = %v, want %v", tc.act, tc.prev, got, tc.want)
		}
	}
}

// A forced restart disarms the tracker (#402 review): crash recovery longer than one grace
// is a startup and must not be killed; the tracker re-arms once the server answers again.
func TestSelfHealthRestartTreatsRecoveryAsStartup(t *testing.T) {
	h := &selfHealthTracker{grace: 15 * time.Second}
	t0 := time.Unix(0, 0)
	h.stuck(true, true, t0)
	h.stuck(true, false, t0.Add(time.Second))
	if !h.stuck(true, false, t0.Add(20*time.Second)) {
		t.Fatal("wedged past the grace must be stuck")
	}
	h.restarted(t0.Add(20 * time.Second))
	if h.stuck(true, false, t0.Add(21*time.Second)) {
		t.Fatal("restarted primary recovering 1s later must not be stuck")
	}
	if _, ok := h.recoveryOverdue(t0.Add(30 * time.Second)); ok {
		t.Fatal("no overdue warning before one grace has passed")
	}
	if d, ok := h.recoveryOverdue(t0.Add(36 * time.Second)); !ok || d != 16*time.Second {
		t.Fatalf("one grace unanswered must warn with the elapsed time, got %v %v", d, ok)
	}
	if _, ok := h.recoveryOverdue(t0.Add(40 * time.Second)); ok {
		t.Fatal("the warning is paced to once per grace")
	}
	if h.stuck(true, false, t0.Add(10*time.Minute)) {
		t.Fatal("a crash recovery longer than the grace must not be judged stuck")
	}
	h.stuck(true, true, t0.Add(11*time.Minute))
	if _, ok := h.recoveryOverdue(t0.Add(20 * time.Minute)); ok {
		t.Fatal("once the restarted server answered, no overdue warning")
	}
	h.stuck(true, false, t0.Add(12*time.Minute))
	if !h.stuck(true, false, t0.Add(12*time.Minute+16*time.Second)) {
		t.Fatal("once the restarted server answered, a later wedge must be caught again")
	}
}

// The first tick waits for a DCS view it can decide on (#402 review): holding the lease, or a
// record naming another node. No observation yet, or this node's own previous record without
// the lease, is a first election attempt still pending.
func TestElectionSettled(t *testing.T) {
	cases := []struct {
		name     string
		isLeader bool
		leader   string
		want     bool
	}{
		{"holds the lease", true, "pg-0", true},
		{"another node leads", false, "pg-1", true},
		{"no observation yet", false, "", false},
		{"own stale record, not yet re-acquired", false, "pg-0", false},
	}
	for _, tc := range cases {
		if got := electionSettled(tc.isLeader, tc.leader, "pg-0"); got != tc.want {
			t.Errorf("%s: electionSettled = %v, want %v", tc.name, got, tc.want)
		}
	}
}
