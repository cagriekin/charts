package main

import (
	"testing"
	"time"

	"github.com/cagriekin/pg-ha-agent/internal/pg"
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
}

// Steady-state decisions must never earn a follow-up, or a healthy node would tick at
// followUpDelay forever.
func TestFollowUpActionsExcludeSteadyState(t *testing.T) {
	// RestartLocal: the restarted postmaster has nothing to observe 1s later, and restarted()
	// already keeps self-health from judging its recovery.
	for _, act := range []reconcile.Action{reconcile.NoOp, reconcile.Wait, reconcile.Follow, reconcile.StayPrimary, reconcile.RestartLocal} {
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

// A restarted primary whose postmaster I/O keeps moving is never stuck however long recovery
// takes; one whose I/O stops for a whole grace is wedged again and is stuck, and an unreadable
// counter is never taken for a stall (#402 review).
func TestSelfHealthRestartRearmsOnlyWhenIOStalls(t *testing.T) {
	h := &selfHealthTracker{grace: 15 * time.Second}
	t0 := time.Unix(2_000_000, 0)
	h.stuck(true, true, t0)
	h.restarted(t0.Add(time.Second))
	for i := 0; i < 120; i++ {
		now := t0.Add(time.Duration(2+5*i) * time.Second)
		h.peerAvailable(false)
		h.progress(uint64(1000+i), true, now)
		if h.stuck(true, false, now) {
			t.Fatalf("recovery whose I/O moves must not be stuck (tick %d)", i)
		}
	}
	base := t0.Add(10 * time.Minute)
	for i := 0; i <= 3; i++ {
		now := base.Add(time.Duration(5*i) * time.Second)
		h.peerAvailable(false)
		h.progress(0, false, now)
		if h.stuck(true, false, now) {
			t.Fatal("unknown progress must never be taken for a stall")
		}
	}
	h.peerAvailable(false)
	h.progress(5000, true, base.Add(20*time.Second))
	if h.stuck(true, false, base.Add(20*time.Second)) {
		t.Fatal("first readable sample only starts the stall clock")
	}
	h.peerAvailable(false)
	h.progress(5000, true, base.Add(30*time.Second))
	if h.stuck(true, false, base.Add(30*time.Second)) {
		t.Fatal("10s without I/O is under the grace")
	}
	h.peerAvailable(false)
	h.progress(5000, true, base.Add(35*time.Second))
	if !h.stuck(true, false, base.Add(35*time.Second)) {
		t.Fatal("a grace without I/O must re-arm and report stuck")
	}
}

// Peers appearing (replicas raised to recover) end the restart disarm: a restarted primary
// still unanswered one grace later is stuck, so Decide can release the lease (#402 review).
func TestSelfHealthPeersRearmAfterRestart(t *testing.T) {
	h := &selfHealthTracker{grace: 15 * time.Second}
	t0 := time.Unix(1_000_000, 0)
	h.stuck(true, true, t0)
	h.restarted(t0.Add(time.Second))
	if h.stuck(true, false, t0.Add(time.Hour)) {
		t.Fatal("single node: a restarted primary is never judged stuck")
	}
	h.peerAvailable(true)
	if h.stuck(true, false, t0.Add(time.Hour+time.Second)) {
		t.Fatal("re-armed from now: not stuck before one grace")
	}
	h.peerAvailable(true) // still there next tick: the grace keeps running, not restarted
	if !h.stuck(true, false, t0.Add(time.Hour+20*time.Second)) {
		t.Fatal("peers present and unanswered past the grace: stuck")
	}
	var idle selfHealthTracker
	idle.peerAvailable(true)
	if idle.wasRunning {
		t.Fatal("peerAvailable must not arm a tracker that was never restarted")
	}
}

// A promotable standby that appears and leaves again before the grace runs out must put the
// restarted primary back under the disarm: with no peers, a stuck verdict would make Decide
// pick RestartLocal and kill the replay (#402 review).
func TestSelfHealthPeerLeavesRestoresDisarm(t *testing.T) {
	h := &selfHealthTracker{grace: 15 * time.Second}
	t0 := time.Unix(2_000_000, 0)
	h.stuck(true, true, t0)
	h.restarted(t0.Add(time.Second))
	h.peerAvailable(true)
	h.stuck(true, false, t0.Add(2*time.Second))
	h.peerAvailable(false)
	if h.stuck(true, false, t0.Add(time.Hour)) {
		t.Fatal("peer gone: the restarted primary is back under the disarm, never stuck")
	}
	if _, ok := h.recoveryOverdue(t0.Add(time.Hour)); !ok {
		t.Fatal("still unanswered with the disarm restored: the overdue warning continues")
	}
	h.peerAvailable(true)
	if h.stuck(true, false, t0.Add(time.Hour+time.Second)) {
		t.Fatal("peer back: re-armed from scratch, not stuck before one grace")
	}
	if !h.stuck(true, false, t0.Add(time.Hour+20*time.Second)) {
		t.Fatal("peer back and unanswered past a fresh grace: stuck")
	}
}

// Only a peer that could promote ends the restart disarm (#402 review): a fresh pod with an
// empty volume, or an unreachable one, must not get the recovering primary's lease released.
func TestPromotablePeerPresent(t *testing.T) {
	ready := reconcile.PeerState{Name: "pg-1", Reachable: true, Role: pg.RoleStandby, TimelineOK: true, LSNOK: true}
	empty := reconcile.PeerState{Name: "pg-1", Reachable: true}
	unreachable := ready
	unreachable.Reachable = false
	noPos := ready
	noPos.LSNOK = false
	cases := []struct {
		name  string
		peers []reconcile.PeerState
		want  bool
	}{
		{"no peers", nil, false},
		{"fresh pod, empty volume", []reconcile.PeerState{empty}, false},
		{"unreachable standby", []reconcile.PeerState{unreachable}, false},
		{"standby without a known position", []reconcile.PeerState{noPos}, false},
		{"streaming standby", []reconcile.PeerState{empty, ready}, true},
	}
	for _, tc := range cases {
		if got := promotablePeerPresent(tc.peers); got != tc.want {
			t.Errorf("%s: promotablePeerPresent = %v, want %v", tc.name, got, tc.want)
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
