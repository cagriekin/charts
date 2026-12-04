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
	h.peerAvailable(true, t0.Add(time.Hour))
	if h.stuck(true, false, t0.Add(time.Hour+time.Second)) {
		t.Fatal("re-armed from now: not stuck before one grace")
	}
	h.peerAvailable(true, t0.Add(time.Hour+20*time.Second)) // still there next tick: the grace keeps running, not restarted
	if !h.stuck(true, false, t0.Add(time.Hour+20*time.Second)) {
		t.Fatal("peers present and unanswered past the grace: stuck")
	}
	var idle selfHealthTracker
	idle.peerAvailable(true, t0)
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
	h.peerAvailable(true, t0.Add(2*time.Second))
	h.stuck(true, false, t0.Add(2*time.Second))
	h.peerAvailable(false, t0.Add(3*time.Second))
	h.stuck(true, false, t0.Add(3*time.Second))
	h.peerAvailable(false, t0.Add(time.Hour))
	if h.stuck(true, false, t0.Add(time.Hour)) {
		t.Fatal("peer gone: the restarted primary is back under the disarm, never stuck")
	}
	if _, ok := h.recoveryOverdue(t0.Add(time.Hour)); !ok {
		t.Fatal("still unanswered with the disarm restored: the overdue warning continues")
	}
	h.peerAvailable(true, t0.Add(time.Hour+time.Second))
	if h.stuck(true, false, t0.Add(time.Hour+time.Second)) {
		t.Fatal("peer back: re-armed from scratch, not stuck before one grace")
	}
	h.peerAvailable(true, t0.Add(time.Hour+20*time.Second))
	if !h.stuck(true, false, t0.Add(time.Hour+20*time.Second)) {
		t.Fatal("peer back and unanswered past a fresh grace: stuck")
	}
}

// A promotable peer that drops out for a tick (a slow probe) must not restart the grace: the
// wedged restarted primary is still judged stuck one grace after the peer first appeared, so
// a flickering standby cannot keep it on the lease forever (#402 review).
func TestSelfHealthPeerFlickerKeepsGrace(t *testing.T) {
	h := &selfHealthTracker{grace: 15 * time.Second}
	t0 := time.Unix(3_000_000, 0)
	h.stuck(true, true, t0)
	h.restarted(t0.Add(time.Second))
	for i := 0; i < 30; i++ {
		now := t0.Add(time.Duration(10+i) * time.Second)
		present := i%10 != 9
		h.peerAvailable(present, now)
		got := h.stuck(true, false, now)
		if i < 15 && got {
			t.Fatalf("tick %d: stuck before one grace", i)
		}
		if !present && got {
			t.Fatalf("tick %d: verdict must wait while the peer is missing", i)
		}
		if i == 20 && !got {
			t.Fatal("peer flickered once but is present past the grace: stuck")
		}
	}
}

// Only a caught-up peer ends the restart disarm (#402 review): a fresh pod with an empty
// volume, an unreachable one, or a standby behind this node's last checkpoint must not get the
// recovering primary's lease released.
func TestPromotablePeerPresent(t *testing.T) {
	local := reconcile.LocalState{HasData: true, Timeline: 3, TimelineOK: true, LSN: pg.LSN{Hi: 1, Lo: 0x100}, LSNOK: true}
	ready := reconcile.PeerState{Name: "pg-1", Reachable: true, Role: pg.RoleStandby, Timeline: 3, TimelineOK: true, LSN: pg.LSN{Hi: 1, Lo: 0x100}, LSNOK: true}
	empty := reconcile.PeerState{Name: "pg-1", Reachable: true}
	unreachable := ready
	unreachable.Reachable = false
	noPos := ready
	noPos.LSNOK = false
	behind := ready
	behind.LSN = pg.LSN{Hi: 0, Lo: 0xFFFFFFFF}
	otherTL := ready
	otherTL.Timeline = 2
	ahead := ready
	ahead.LSN = pg.LSN{Hi: 2, Lo: 0}
	unknownLocal := local
	unknownLocal.LSNOK = false
	cases := []struct {
		name  string
		local reconcile.LocalState
		peers []reconcile.PeerState
		want  bool
	}{
		{"no peers", local, nil, false},
		{"fresh pod, empty volume", local, []reconcile.PeerState{empty}, false},
		{"unreachable standby", local, []reconcile.PeerState{unreachable}, false},
		{"standby without a known position", local, []reconcile.PeerState{noPos}, false},
		{"standby behind the local checkpoint", local, []reconcile.PeerState{behind}, false},
		{"standby on another timeline", local, []reconcile.PeerState{otherTL}, false},
		{"local position unknown", unknownLocal, []reconcile.PeerState{ready}, false},
		{"standby at the local checkpoint", local, []reconcile.PeerState{empty, ready}, true},
		{"standby past the local checkpoint", local, []reconcile.PeerState{behind, ahead}, true},
	}
	for _, tc := range cases {
		if got := promotablePeerPresent(tc.local, tc.peers); got != tc.want {
			t.Errorf("%s: promotablePeerPresent = %v, want %v", tc.name, got, tc.want)
		}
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
