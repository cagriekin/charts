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
	if d := nextTickDelay(true, &n, 100*time.Millisecond, iv); d != iv-100*time.Millisecond {
		t.Fatalf("past maxFollowUps a change must wait the interval, got %v", d)
	}
	if n != 0 {
		t.Fatalf("the follow-up run must reset after a normal tick, got %d", n)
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
}

// Steady-state decisions must never earn a follow-up, or a healthy node would tick at
// followUpDelay forever.
func TestFollowUpActionsExcludeSteadyState(t *testing.T) {
	for _, act := range []reconcile.Action{reconcile.NoOp, reconcile.Wait, reconcile.Follow, reconcile.StayPrimary} {
		if followUpActions[act] {
			t.Errorf("%s is a steady-state decision and must not be a follow-up action", act)
		}
	}
	for _, act := range []reconcile.Action{reconcile.BootstrapInitdb, reconcile.StartLocal, reconcile.Promote, reconcile.BootstrapClone} {
		if !followUpActions[act] {
			t.Errorf("%s changes the local postmaster and should be followed up", act)
		}
	}
}

func TestRequestTickNeverBlocks(t *testing.T) {
	a := &agent{kick: make(chan struct{}, 1)}
	a.requestTick()
	a.requestTick() // a pending kick already covers this one
	if len(a.kick) != 1 {
		t.Fatalf("want one pending kick, got %d", len(a.kick))
	}
	var nilKick agent
	nilKick.requestTick() // a test agent without the channel must not hang
}
