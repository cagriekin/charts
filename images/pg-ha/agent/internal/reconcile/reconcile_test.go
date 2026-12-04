package reconcile

import (
	"strings"
	"testing"

	"github.com/cagriekin/pg-ha-agent/internal/pg"
)

func tl(n uint32) pg.Timeline { return pg.Timeline(n) }
func ls(hi, lo uint64) pg.LSN { return pg.LSN{Hi: hi, Lo: lo} }

func primary(name string, t uint32, hi, lo uint64) PeerState {
	return PeerState{Name: name, Reachable: true, Role: pg.RolePrimary, Timeline: tl(t), TimelineOK: true, LSN: ls(hi, lo), LSNOK: true}
}
func standby(name string, t uint32, hi, lo uint64) PeerState {
	return PeerState{Name: name, Reachable: true, Role: pg.RoleStandby, Timeline: tl(t), TimelineOK: true, LSN: ls(hi, lo), LSNOK: true}
}

// gossipPeer is an unreachable peer whose position is known only from gossip (its
// role is unknown -- gossip carries position, not a trusted role).
func gossipPeer(name string, t uint32, hi, lo uint64) PeerState {
	return PeerState{Name: name, Reachable: false, Gossip: true, Role: pg.RoleUnknown, Timeline: tl(t), TimelineOK: true, LSN: ls(hi, lo), LSNOK: true}
}

func TestDecide(t *testing.T) {
	localStandby := LocalState{HasData: true, Running: true, InRecovery: true, Timeline: tl(5), TimelineOK: true, LSN: ls(5, 0x100), LSNOK: true}
	localPrimary := LocalState{HasData: true, Running: true, InRecovery: false, Timeline: tl(5), TimelineOK: true, LSN: ls(5, 0x100), LSNOK: true}
	emptyData := LocalState{HasData: false, Running: false}
	// stopped nodes carry their timeline/role from pg_controldata (see observe());
	// dataStopped is on-disk primary state, dataStoppedStandby is on-disk standby state.
	dataStopped := LocalState{HasData: true, Running: false, Timeline: tl(5), TimelineOK: true}
	dataStoppedStandby := LocalState{HasData: true, Running: false, InRecovery: true, Timeline: tl(5), TimelineOK: true}
	// a stopped primary whose controldata checkpoint LSN was read (LSNOK), so it can
	// be compared against a gossiped peer position.
	dataStoppedLSN := LocalState{HasData: true, Running: false, Timeline: tl(5), TimelineOK: true, LSN: ls(5, 0x100), LSNOK: true}

	cases := []struct {
		name       string
		obs        Observation
		wantAction Action
		wantTarget string
	}{
		{"paused suspends everything", Observation{Paused: true, HoldLease: true, Local: localPrimary}, NoOp, ""},
		// #298 review: an unreadable marker must not read as "not paused, no highwater".
		// Both cases below would otherwise ACT -- the first would StartLocal a postmaster on a
		// directory a restore Job may be rewriting, the second would promote past a highwater
		// the marker was the only record of.
		{"unreadable marker suspends everything (stopped holder)", Observation{MarkerUnreadable: true, HoldLease: true, Local: LocalState{HasData: true}}, NoOp, ""},
		{"unreadable marker outranks a promotable standby", Observation{MarkerUnreadable: true, HoldLease: true, Local: LocalState{HasData: true, Running: true, InRecovery: true, Timeline: tl(5), TimelineOK: true, LSN: pg.LSN{Lo: 0x200}, LSNOK: true}}, NoOp, ""},

		// #298 review: a non-holder with empty data clones from a non-leader primary ONLY when no
		// leader is known. While a leader exists but is not yet a reachable primary, a read-write
		// node that is not the leader is the OLD primary about to be fenced -- cloning from it
		// tears the clone when the fence's Immediate stop kills the walsender.
		{"non-holder + empty + leader is a standby, other primary reachable -> wait, not clone", Observation{HoldLease: false, Local: emptyData, LeaderIdentity: "pg-1",
			Peers: []PeerState{standby("pg-1", 5, 5, 0x100), {Name: "pg-0", Reachable: true, Role: pg.RolePrimary, Timeline: tl(5), TimelineOK: true}}}, Wait, ""},
		{"non-holder + empty + NO leader, a primary reachable -> clone from it", Observation{HoldLease: false, Local: emptyData, LeaderIdentity: "",
			Peers: []PeerState{{Name: "pg-0", Reachable: true, Role: pg.RolePrimary, Timeline: tl(5), TimelineOK: true}}}, BootstrapClone, "pg-0"},
		{"holder + empty + no peers -> initdb", Observation{HoldLease: true, Local: emptyData}, BootstrapInitdb, ""},
		{"holder + empty + marker present (no primary named) -> wait/settle", Observation{HoldLease: true, Local: emptyData, Marker: MarkerState{Present: true, Timeline: tl(5)}}, Wait, ""},
		// #186: empty data holding the lease while the marker names a DIFFERENT primary
		// -> release so the data-bearing primary can acquire (the rolling-restart deadlock).
		{"holder + empty + marker names a different primary -> release (#186)", Observation{HoldLease: true, Local: emptyData, LocalNode: "pg-1", Marker: MarkerState{Present: true, Timeline: tl(5), Primary: "pg-0"}}, ReleaseLease, "pg-0"},
		// ...but if the marker names THIS node (its own PVC was lost), settle -- do not
		// hand off to a node that may be less advanced (#170 self-PVC-loss).
		{"holder + empty + marker names this node -> wait/settle (#170)", Observation{HoldLease: true, Local: emptyData, LocalNode: "pg-0", Marker: MarkerState{Present: true, Timeline: tl(5), Primary: "pg-0"}}, Wait, ""},
		// ...and a MALFORMED marker is never trusted to hand off (#174 fail-closed): settle,
		// even though it names a different primary -- do not release on a corrupt marker.
		{"holder + empty + malformed marker names a different primary -> wait/settle (#174)", Observation{HoldLease: true, Local: emptyData, LocalNode: "pg-1", Marker: MarkerState{Present: true, Malformed: true, Primary: "pg-0"}}, Wait, ""},
		{"holder + empty + a live primary -> clone not initdb", Observation{HoldLease: true, Local: emptyData, Peers: []PeerState{primary("pg-1", 5, 5, 0x100)}}, BootstrapClone, "pg-1"},

		{"holder standby caught up most-advanced -> promote", Observation{HoldLease: true, Local: localStandby, Peers: []PeerState{standby("pg-1", 5, 5, 0x80)}}, Promote, ""},

		// #297's unregistered-holder promote gate had eight cases here. They went with the gate
		// itself in #298's review: nothing populated RegistryRead/LocalRegistered once #294
		// deleted the repmgr mechanism, so every case asserted the behaviour of unreachable code
		// -- on inputs no observer could produce.
		{"holder standby + newer primary peer -> rejoin forward", Observation{HoldLease: true, Local: localStandby, Peers: []PeerState{primary("pg-1", 6, 6, 0x10)}}, RejoinForward, "pg-1"},
		{"holder standby below highwater -> release", Observation{HoldLease: true, Local: localStandby, Marker: MarkerState{Present: true, Timeline: tl(6)}}, ReleaseLease, ""},
		{"holder standby but a peer has more WAL -> release/handoff", Observation{HoldLease: true, Local: localStandby, Peers: []PeerState{standby("pg-2", 5, 5, 0x200)}}, ReleaseLease, "pg-2"},
		{"holder standby named by a fresh switchover handoff, a parked peer reports more WAL -> wait, do not release (#389)", Observation{HoldLease: true, Local: localStandby, HandoffToLocal: true, Peers: []PeerState{standby("pg-2", 5, 5, 0x200)}}, Wait, ""},

		{"holder standby parked by a handoff to another member -> release to it (#389)", Observation{HoldLease: true, Local: localStandby, HandoffToOther: true, Peers: []PeerState{standby("pg-1", 5, 5, 0x100)}}, ReleaseLease, ""},
		{"holder with nothing running, parked by a handoff to another member -> release (#389)", Observation{HoldLease: true, Local: dataStopped, HandoffToOther: true}, ReleaseLease, ""},
		{"recorded primary whose postmaster stopped mid-handoff resumes rather than releasing (#389)", Observation{HoldLease: true, LocalNode: "pg-0", Local: dataStopped, HandoffToOther: true, Marker: MarkerState{Present: true, Primary: "pg-0", Timeline: tl(5)}}, StartLocal, ""},
		{"holder whose postmaster is up but not answering, parked by a handoff -> no release (#389)", Observation{HoldLease: true, Local: dataStopped, LocalProcessAlive: true, HandoffToOther: true}, Wait, ""},
		{"serving primary during its own handoff to another member keeps serving (#389)", Observation{HoldLease: true, Local: localPrimary, HandoffToOther: true, Peers: []PeerState{standby("pg-1", 5, 5, 0x100)}}, StayPrimary, ""},
		{"paused overrides the handoff release (#389)", Observation{Paused: true, HoldLease: true, Local: localStandby, HandoffToOther: true}, NoOp, ""},
		{"holder primary current -> stay", Observation{HoldLease: true, Local: localPrimary, Peers: []PeerState{standby("pg-1", 5, 5, 0x80)}}, StayPrimary, ""},
		{"holder primary + malformed marker -> release", Observation{HoldLease: true, Local: localPrimary, Marker: MarkerState{Malformed: true}}, ReleaseLease, ""},

		// --- controlled switchover (Part H2): step down only for a caught-up target ---
		// target caught up (same tl, LSN >= local) -> hand off
		{"switchover: caught-up target -> switchover", Observation{HoldLease: true, Local: localPrimary, SwitchoverTarget: "pg-1", Peers: []PeerState{standby("pg-1", 5, 5, 0x100)}}, Switchover, "pg-1"},
		// target lagging (LSN < local) -> keep serving until it catches up (no data loss)
		{"switchover: lagging target -> stay", Observation{HoldLease: true, Local: localPrimary, SwitchoverTarget: "pg-1", Peers: []PeerState{standby("pg-1", 5, 5, 0x80)}}, StayPrimary, ""},
		// stamped handoff (#389): a momentary lag under write load does not stall it
		{"switchover: stamped, target a few bytes behind -> still switchover (#389)", Observation{HoldLease: true, Local: localPrimary, SwitchoverTarget: "pg-1", SwitchoverStamped: true, Peers: []PeerState{standby("pg-1", 5, 5, 0x80)}}, Switchover, "pg-1"},
		{"switchover: stamped, but the target is more than a WAL segment behind -> stay (#389)", Observation{HoldLease: true, Local: LocalState{HasData: true, Running: true, Timeline: tl(5), TimelineOK: true, LSN: ls(6, 0), LSNOK: true}, SwitchoverTarget: "pg-1", SwitchoverStamped: true, Peers: []PeerState{standby("pg-1", 5, 5, 0x80)}}, StayPrimary, ""},
		{"switchover: stamped, but the target left the timeline -> stay (#389)", Observation{HoldLease: true, Local: localPrimary, SwitchoverTarget: "pg-1", SwitchoverStamped: true, Peers: []PeerState{standby("pg-1", 4, 5, 0x200)}}, StayPrimary, ""},
		{"switchover: stamped, but the target is unreachable -> stay (#389)", Observation{HoldLease: true, Local: localPrimary, SwitchoverTarget: "pg-2", SwitchoverStamped: true, Peers: []PeerState{gossipPeer("pg-2", 5, 5, 0x200)}}, StayPrimary, ""},
		// target on a different timeline -> not a clean handoff
		{"switchover: divergent-timeline target -> stay", Observation{HoldLease: true, Local: localPrimary, SwitchoverTarget: "pg-1", Peers: []PeerState{standby("pg-1", 4, 5, 0x200)}}, StayPrimary, ""},
		// target not a standby (a reachable non-recovery node) -> refuse
		{"switchover: non-standby target -> stay", Observation{HoldLease: true, Local: localPrimary, SwitchoverTarget: "pg-1", Peers: []PeerState{primary("pg-1", 5, 5, 0x200)}}, StayPrimary, ""},
		// target only known via gossip (unreachable) -> no confirmed position, refuse
		{"switchover: gossip-only target -> stay", Observation{HoldLease: true, Local: localPrimary, SwitchoverTarget: "pg-2", Peers: []PeerState{gossipPeer("pg-2", 5, 5, 0x200)}}, StayPrimary, ""},
		// target not among peers (e.g. self or a typo) -> refuse
		{"switchover: unknown target -> stay", Observation{HoldLease: true, Local: localPrimary, SwitchoverTarget: "pg-9", Peers: []PeerState{standby("pg-1", 5, 5, 0x200)}}, StayPrimary, ""},
		// paused overrides a pending switchover (maintenance owns the cluster)
		{"switchover: paused overrides", Observation{Paused: true, HoldLease: true, Local: localPrimary, SwitchoverTarget: "pg-1", Peers: []PeerState{standby("pg-1", 5, 5, 0x200)}}, NoOp, ""},

		{"not holder + read-write -> soft fence", Observation{HoldLease: false, Local: localPrimary}, DemoteFence, ""},
		{"not holder + standby + known leader -> follow", Observation{HoldLease: false, Local: localStandby, LeaderIdentity: "pg-0"}, Follow, "pg-0"},
		{"not holder + empty + leader primary -> clone from leader", Observation{HoldLease: false, Local: emptyData, LeaderIdentity: "pg-0", Peers: []PeerState{primary("pg-0", 5, 5, 0x100)}}, BootstrapClone, "pg-0"},
		{"not holder + empty + no primary -> wait", Observation{HoldLease: false, Local: emptyData}, Wait, ""},
		{"not holder + data stopped + newer primary -> rejoin forward", Observation{HoldLease: false, Local: dataStopped, Peers: []PeerState{primary("pg-1", 6, 6, 0x10)}}, RejoinForward, "pg-1"},

		// --- stopped-node start gating (controldata-driven; the flap fix) ---
		// Holder, primary-state data stopped, nothing newer, at/above highwater: safe to start.
		{"holder + primary-state stopped + safe -> start", Observation{HoldLease: true, Local: dataStopped}, StartLocal, ""},
		// Holder, primary-state data stopped, below the recorded highwater: must not start RW.
		{"holder + primary-state stopped + below highwater -> release", Observation{HoldLease: true, Local: dataStopped, Marker: MarkerState{Present: true, Timeline: tl(6)}}, ReleaseLease, ""},
		// Cold-boot winner AT the highwater (its own timeline == marker): safe to start as primary.
		{"holder + primary-state stopped + at highwater -> start", Observation{HoldLease: true, Local: dataStopped, Marker: MarkerState{Present: true, Timeline: tl(5)}}, StartLocal, ""},
		// Holder, standby-state data stopped: start as a standby (promotes a later tick).
		{"holder + standby-state stopped -> start", Observation{HoldLease: true, Local: dataStoppedStandby}, StartLocal, ""},
		// Non-holder, primary-state stopped, ANOTHER node holds the lease (cold-boot
		// election): come up READ-ONLY in recovery mode so its true position is observable.
		{"not holder + primary-state stopped + a leader exists -> recovery", Observation{HoldLease: false, Local: dataStopped, LeaderIdentity: "pg-2"}, StartRecovery, ""},
		// Non-holder, primary-state stopped, NO leader yet (lease settling): wait to acquire,
		// never recovery mode -- a fresh/sole master has no repmgr record to promote back out.
		{"not holder + primary-state stopped + no leader -> wait", Observation{HoldLease: false, Local: dataStopped}, Wait, ""},
		// Non-holder, primary-state data stopped, a same-timeline primary exists: rejoin it as a standby.
		{"not holder + primary-state stopped + same-tl primary -> rejoin", Observation{HoldLease: false, Local: dataStopped, Peers: []PeerState{primary("pg-1", 5, 5, 0x200)}}, RejoinForward, "pg-1"},
		// Non-holder, standby-state data stopped: start as a standby.
		{"not holder + standby-state stopped -> start", Observation{HoldLease: false, Local: dataStoppedStandby}, StartLocal, ""},
		// A stale primary on a LOWER timeline is never a rejoin source (forward-only, invariant 5);
		// with a leader present it comes up read-only in recovery mode for the election.
		{"not holder + primary-state stopped + lower-tl primary + leader -> recovery", Observation{HoldLease: false, Local: dataStopped, LeaderIdentity: "pg-2", Peers: []PeerState{primary("pg-1", 4, 4, 0x10)}}, StartRecovery, ""},

		// --- self-health (LocalStuck): a wedged primary fails over / restarts ---
		// Holder, primary stuck unhealthy, a standby exists: release the lease for failover.
		{"holder + stuck primary + standby -> release for failover", Observation{HoldLease: true, Local: dataStopped, LocalStuck: true, Peers: []PeerState{standby("pg-1", 5, 5, 0x80)}}, ReleaseLease, ""},
		// Holder, primary stuck unhealthy, single node: force-restart in place (no peer to take over).
		{"holder + stuck primary + single node -> restart in place", Observation{HoldLease: true, Local: dataStopped, LocalStuck: true}, RestartLocal, ""},
		// Stuck but below highwater still fails closed (release) before self-health restart is considered.
		{"holder + stuck primary + below highwater -> release (highwater first)", Observation{HoldLease: true, Local: dataStopped, LocalStuck: true, Marker: MarkerState{Present: true, Timeline: tl(6)}}, ReleaseLease, ""},

		// --- LSN gossip: rank an unreachable peer's gossiped position at cold boot ---
		// A gossip-only (unreachable) peer that appears more advanced is almost always
		// the just-dead primary whose annotation is still fresh. In STEADY state
		// (PeersPending false) it can never reacquire, so do NOT hand off (that only
		// flaps the lease + delays failover) -- promote.
		{"holder standby + more-advanced gossip-only peer (steady) -> promote", Observation{HoldLease: true, Local: localStandby, Peers: []PeerState{gossipPeer("pg-2", 5, 5, 0x200)}}, Promote, ""},
		// At COLD BOOT (PeersPending) the same gossip-only peer may be a stopped
		// primary-state node coming up via recovery-mode: wait for it to be observable.
		{"holder standby + more-advanced gossip-only peer (cold boot) -> wait", Observation{HoldLease: true, Local: localStandby, PeersPending: true, Peers: []PeerState{gossipPeer("pg-2", 5, 5, 0x200)}}, Wait, ""},
		// A REACHABLE more-advanced peer can actually take over -> hand off.
		{"holder standby + reachable more-advanced peer -> release/handoff", Observation{HoldLease: true, Local: localStandby, Peers: []PeerState{standby("pg-2", 5, 5, 0x200)}}, ReleaseLease, "pg-2"},
		// A PRIMARY-state holder is a source on its timeline -- a same-timeline peer
		// (standby or gossip estimate) can never be ahead of it, so it resumes directly
		// (no LSN compare here). Only a NEWER-timeline peer (newer) or the highwater
		// guard can stop it; the standby-holder branch handles a less-advanced winner.
		{"holder primary-state stopped + same-tl gossip peer -> start (source not behind)", Observation{HoldLease: true, Local: dataStoppedLSN, Peers: []PeerState{gossipPeer("pg-2", 5, 5, 0x200)}}, StartLocal, ""},

		// --- PeersPending: cold-boot wait until peers' true positions are observable ---
		// A standby holder must not promote while a peer is still coming up (its true
		// position not yet in -- recovery-mode will make it reachable).
		{"holder standby + peers pending -> wait", Observation{HoldLease: true, Local: localStandby, PeersPending: true}, Wait, ""},
		// A primary-state holder waits too (a newer-timeline peer may still be booting).
		{"holder primary-state stopped + peers pending -> wait", Observation{HoldLease: true, Local: dataStopped, PeersPending: true}, Wait, ""},
		// But a known-ahead peer triggers an immediate handoff even while pending.
		{"holder standby + ahead peer wins over pending -> release", Observation{HoldLease: true, Local: localStandby, PeersPending: true, Peers: []PeerState{standby("pg-2", 5, 5, 0x200)}}, ReleaseLease, "pg-2"},

		// --- #181: a STARTING node (process alive, SQL not ready) must not be acted
		// on via its stale on-disk role. Right after a clone, controldata still shows
		// the source's primary state; without the guard this is the RejoinForward that
		// kills the freshly-started standby's walreceiver, and the StartLocal loop.
		// The race itself: non-holder, on-disk primary-state (stale), a same-timeline
		// primary peer, postmaster alive -> WAIT, not RejoinForward.
		{"#181 starting node, stale primary-state + same-tl primary -> wait (not rejoin)", Observation{HoldLease: false, LocalProcessAlive: true, Local: dataStopped, Peers: []PeerState{primary("pg-1", 5, 5, 0x100)}}, Wait, ""},
		// Non-holder starting standby -> wait, not the StartLocal loop.
		{"#181 starting standby (non-holder) -> wait (not StartLocal)", Observation{HoldLease: false, LocalProcessAlive: true, Local: dataStoppedStandby}, Wait, ""},
		// Holder primary-state resume that is still starting -> wait until SQL-ready.
		{"#181 holder primary-state starting -> wait", Observation{HoldLease: true, LocalProcessAlive: true, Local: dataStopped}, Wait, ""},
		// Contrast: with the postmaster NOT alive, the same observation still starts
		// (StartLocal) -- the guard only suppresses action while it is coming up.
		{"#181 contrast: holder primary-state stopped (process dead) -> StartLocal", Observation{HoldLease: true, LocalProcessAlive: false, Local: dataStopped}, StartLocal, ""},
		// Self-health is NOT pre-empted: a previously-ready primary now frozen
		// (LocalStuck) still fails over even though its postmaster is alive.
		{"#181 frozen primary (process alive + stuck) -> release for failover", Observation{HoldLease: true, LocalProcessAlive: true, LocalStuck: true, Local: dataStopped, Peers: []PeerState{standby("pg-1", 5, 5, 0x80)}}, ReleaseLease, ""},
	}

	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got := Decide(c.obs)
			if got.Action != c.wantAction {
				t.Fatalf("action = %v (%s), want %v", got.Action, got.Reason, c.wantAction)
			}
			if c.wantTarget != "" && got.Target != c.wantTarget {
				t.Errorf("target = %q, want %q (reason: %s)", got.Target, c.wantTarget, got.Reason)
			}
		})
	}
}

// A frozen primary (local read-write) that has lost the lease must always fence,
// regardless of peers — the core two-writer-prevention guarantee.
func TestDecideFenceIsUnconditional(t *testing.T) {
	o := Observation{
		HoldLease: false,
		Local:     LocalState{HasData: true, Running: true, InRecovery: false, Timeline: tl(9), TimelineOK: true, LSN: ls(9, 9), LSNOK: true},
		Peers:     []PeerState{primary("pg-1", 10, 10, 1)}, // a newer primary already exists
	}
	if got := Decide(o); got.Action != DemoteFence {
		t.Errorf("lost-lease read-write node must fence, got %v (%s)", got.Action, got.Reason)
	}
}

// #29: cascading replication. cascadeFollowTarget is a pure chooser; default off and
// every unsafe case falls back to the leader so a standby is never stranded.
func TestCascadeFollowTarget(t *testing.T) {
	localTL5 := LocalState{Timeline: tl(5), TimelineOK: true}
	// unreachable peer (not gossip): position unknown, never a cascade upstream.
	down := func(name string) PeerState { return PeerState{Name: name, Reachable: false} }

	cases := []struct {
		name   string
		o      Observation
		expect string
	}{
		// Off -> always the leader, even with perfectly good intermediate standbys.
		{"cascade off -> leader", Observation{Cascade: false, LeaderIdentity: "pg-0", LocalNode: "pg-3", Local: localTL5,
			Peers: []PeerState{standby("pg-1", 5, 5, 1), standby("pg-2", 5, 5, 1)}}, "pg-0"},
		// On: chain by ordinal toward the leader -> the immediate upstream (closest below self).
		{"on: pg-3 follows pg-2 (immediate upstream)", Observation{Cascade: true, LeaderIdentity: "pg-0", LocalNode: "pg-3", Local: localTL5,
			Peers: []PeerState{standby("pg-1", 5, 5, 1), standby("pg-2", 5, 5, 1)}}, "pg-2"},
		{"on: pg-2 follows pg-1", Observation{Cascade: true, LeaderIdentity: "pg-0", LocalNode: "pg-2", Local: localTL5,
			Peers: []PeerState{standby("pg-1", 5, 5, 1)}}, "pg-1"},
		// Adjacent to the leader -> nothing safe to interpose -> leader.
		{"on: pg-1 adjacent to leader -> leader", Observation{Cascade: true, LeaderIdentity: "pg-0", LocalNode: "pg-1", Local: localTL5,
			Peers: []PeerState{standby("pg-2", 5, 5, 1)}}, "pg-0"},
		// Leader elsewhere in ordinal space (post-failover): chain still works by distance.
		{"on: leader pg-2, pg-0 follows pg-1", Observation{Cascade: true, LeaderIdentity: "pg-2", LocalNode: "pg-0", Local: localTL5,
			Peers: []PeerState{standby("pg-1", 5, 5, 1)}}, "pg-1"},
		// No SAFE upstream -> leader (re-home). Intermediate down/divergent/primary/gossip excluded.
		{"on: only intermediate is down -> leader", Observation{Cascade: true, LeaderIdentity: "pg-0", LocalNode: "pg-3", Local: localTL5,
			Peers: []PeerState{down("pg-1"), down("pg-2")}}, "pg-0"},
		{"on: divergent-timeline intermediate excluded -> leader", Observation{Cascade: true, LeaderIdentity: "pg-0", LocalNode: "pg-3", Local: localTL5,
			Peers: []PeerState{standby("pg-2", 4, 5, 1)}}, "pg-0"},
		{"on: primary-role intermediate excluded -> leader", Observation{Cascade: true, LeaderIdentity: "pg-0", LocalNode: "pg-3", Local: localTL5,
			Peers: []PeerState{primary("pg-2", 5, 5, 1)}}, "pg-0"},
		{"on: gossip-only intermediate excluded -> leader", Observation{Cascade: true, LeaderIdentity: "pg-0", LocalNode: "pg-3", Local: localTL5,
			Peers: []PeerState{gossipPeer("pg-2", 5, 5, 1)}}, "pg-0"},
		// Mixed: pg-2 down, pg-1 healthy -> falls through to pg-1 (still a valid closer upstream).
		{"on: nearest down, next healthy -> next", Observation{Cascade: true, LeaderIdentity: "pg-0", LocalNode: "pg-3", Local: localTL5,
			Peers: []PeerState{standby("pg-1", 5, 5, 1), down("pg-2")}}, "pg-1"},
		// Defensive: unparseable ordinals / empty leader -> leader (never strand).
		{"on: unparseable local ordinal -> leader", Observation{Cascade: true, LeaderIdentity: "pg-0", LocalNode: "weird", Local: localTL5,
			Peers: []PeerState{standby("pg-1", 5, 5, 1)}}, "pg-0"},
		{"on: empty leader -> empty (no upstream yet)", Observation{Cascade: true, LeaderIdentity: "", LocalNode: "pg-3", Local: localTL5,
			Peers: []PeerState{standby("pg-1", 5, 5, 1)}}, ""},
		// local timeline not yet known -> never cascade (cannot verify same line).
		{"on: local timeline unknown -> leader", Observation{Cascade: true, LeaderIdentity: "pg-0", LocalNode: "pg-3", Local: LocalState{TimelineOK: false},
			Peers: []PeerState{standby("pg-2", 5, 5, 1)}}, "pg-0"},
		// Stickiness (#29 thrash fix): when the upstream we already follow still qualifies,
		// keep it -- do NOT flap to a closer peer. This is the tick-B half of the oscillation:
		// we follow pg-1 (re-homed when pg-2 flapped down); pg-2 is back, but pg-1 still
		// qualifies, so STAY on pg-1 rather than switching back to pg-2 (which would re-run
		// `repmgr standby follow` and, if pg-2 keeps flapping, every tick).
		{"sticky: current upstream still qualifies -> keep it (no flap to closer peer)", Observation{Cascade: true, LeaderIdentity: "pg-0", LocalNode: "pg-3", Local: localTL5, CurrentUpstream: "pg-1",
			Peers: []PeerState{standby("pg-1", 5, 5, 1), standby("pg-2", 5, 5, 1)}}, "pg-1"},
		// But re-home when the current upstream stops qualifying -- that is when re-homing
		// is actually needed (never strand on a dead/diverged upstream).
		{"sticky: current upstream down -> re-home to next qualifying", Observation{Cascade: true, LeaderIdentity: "pg-0", LocalNode: "pg-3", Local: localTL5, CurrentUpstream: "pg-2",
			Peers: []PeerState{standby("pg-1", 5, 5, 1), down("pg-2")}}, "pg-1"},
		{"sticky: current upstream diverged -> re-home to next qualifying", Observation{Cascade: true, LeaderIdentity: "pg-0", LocalNode: "pg-3", Local: localTL5, CurrentUpstream: "pg-2",
			Peers: []PeerState{standby("pg-1", 5, 5, 1), standby("pg-2", 4, 5, 1)}}, "pg-1"},
		// A stale current upstream no longer present as a peer -> ignored, normal closest pick.
		{"sticky: current upstream absent -> normal closest pick", Observation{Cascade: true, LeaderIdentity: "pg-0", LocalNode: "pg-3", Local: localTL5, CurrentUpstream: "pg-9",
			Peers: []PeerState{standby("pg-1", 5, 5, 1), standby("pg-2", 5, 5, 1)}}, "pg-2"},
	}
	for _, c := range cases {
		if got := cascadeFollowTarget(c.o); got != c.expect {
			t.Errorf("%s: got %q want %q", c.name, got, c.expect)
		}
	}
}

// #29: the chooser is wired into Decide -- a running standby with cascade on and a safe
// upstream returns Follow targeting that upstream (not the leader); off -> the leader.
func TestDecideCascadeWiring(t *testing.T) {
	local := LocalState{HasData: true, Running: true, InRecovery: true, Timeline: tl(5), TimelineOK: true, LSN: ls(5, 0x100), LSNOK: true}
	peers := []PeerState{standby("pg-1", 5, 5, 1), standby("pg-2", 5, 5, 1)}
	off := Decide(Observation{HoldLease: false, LeaderIdentity: "pg-0", LocalNode: "pg-3", Local: local, Peers: peers})
	if off.Action != Follow || off.Target != "pg-0" {
		t.Errorf("cascade off: want Follow pg-0, got %v %q", off.Action, off.Target)
	}
	on := Decide(Observation{HoldLease: false, Cascade: true, LeaderIdentity: "pg-0", LocalNode: "pg-3", Local: local, Peers: peers})
	if on.Action != Follow || on.Target != "pg-2" {
		t.Errorf("cascade on: want Follow pg-2 (immediate upstream), got %v %q", on.Action, on.Target)
	}
}

// #288 review: a standby whose history diverged BEFORE the primary's timeline forked -- the shape
// a PITR restore leaves -- can never converge by following. PostgreSQL logs "new timeline N forked
// off ... before current recovery point" and waits for WAL that does not exist, while Decide
// returned Follow on every tick forever. Verified live: the pgbackrest-restore-ha native leg sat
// in exactly that loop until the PVC was deleted by hand.
func TestDecideRejoinsAStalledStandbyOnAnOlderTimeline(t *testing.T) {
	o := Observation{
		LeaderIdentity: "pg-0",
		Local:          LocalState{HasData: true, Running: true, InRecovery: true, Timeline: 1, TimelineOK: true},
		Peers: []PeerState{
			{Name: "pg-0", Reachable: true, Role: pg.RolePrimary, Timeline: 2, TimelineOK: true},
		},
		StandbyStalled: true,
	}
	d := Decide(o)
	if d.Action != RejoinForward {
		t.Fatalf("got %v (%s), want RejoinForward", d.Action, d.Reason)
	}
	if d.Target != "pg-0" {
		t.Errorf("target = %q, want pg-0", d.Target)
	}
}

// The timeline gap ALONE must never escalate: a standby legitimately sits on an older timeline
// right after a failover and follows onto the new one by streaming. Escalating here would re-clone
// a healthy standby on every failover.
func TestDecideFollowsALaggingButStreamingStandby(t *testing.T) {
	o := Observation{
		LeaderIdentity: "pg-0",
		Local:          LocalState{HasData: true, Running: true, InRecovery: true, Timeline: 1, TimelineOK: true},
		Peers: []PeerState{
			{Name: "pg-0", Reachable: true, Role: pg.RolePrimary, Timeline: 2, TimelineOK: true},
		},
		StandbyStalled: false, // streaming, or not yet stalled long enough
	}
	if d := Decide(o); d.Action != Follow {
		t.Fatalf("got %v (%s), want Follow -- a lagging standby converges by streaming", d.Action, d.Reason)
	}
}

// A missing walreceiver ALONE must not escalate either: that is a standby whose upstream is
// merely down, and re-cloning would be both destructive and pointless.
func TestDecideDoesNotRejoinAStalledStandbyOnTheSameTimeline(t *testing.T) {
	o := Observation{
		LeaderIdentity: "pg-0",
		Local:          LocalState{HasData: true, Running: true, InRecovery: true, Timeline: 2, TimelineOK: true},
		Peers: []PeerState{
			{Name: "pg-0", Reachable: true, Role: pg.RolePrimary, Timeline: 2, TimelineOK: true},
		},
		StandbyStalled: true,
	}
	if d := Decide(o); d.Action == RejoinForward {
		t.Fatalf("re-cloned a same-timeline standby whose upstream is merely down: %s", d.Reason)
	}
}

// #288: restore authority. A PITR restore deliberately rewinds the cluster, so the restored node
// is BEHIND its un-restored peers in LSN terms -- and ranking on position alone let a stale peer
// win the lease and promote its pre-restore data, discarding the history the operator asked for.
// Observed live: after a restore the surviving standby promoted, the restored primary followed
// IT, and the cluster churned to a third timeline.
func TestMoreAdvancedPeerPrefersARestoredPeerOverAFartherAheadStaleOne(t *testing.T) {
	o := Observation{
		HoldLease: true,
		Local:     LocalState{HasData: true, Timeline: 1, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x9000}, LSNOK: true},
		Peers: []PeerState{{
			Name: "pg-1", Reachable: true, Role: pg.RolePrimary,
			// BEHIND on LSN -- that is what a PITR restore looks like -- but restored.
			Timeline: 1, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x1000}, LSNOK: true,
			RestoredAt: "2026-08-24T12:00:00Z",
		}},
	}
	got, _ := moreAdvancedPeer(o)
	if got != "pg-1" {
		t.Fatalf("got %q, want pg-1: a restored peer outranks a stale one that is farther ahead", got)
	}
}

// The inverse: this node was restored, a peer is far ahead but predates the restore. It must NOT
// outrank us, or the restore would be discarded from the other direction.
func TestMoreAdvancedPeerIgnoresAStalePeerWhenThisNodeWasRestored(t *testing.T) {
	o := Observation{
		HoldLease: true,
		Local:     LocalState{HasData: true, Timeline: 1, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x1000}, LSNOK: true, RestoredAt: "2026-08-24T12:00:00Z"},
		Peers: []PeerState{{
			Name: "pg-1", Reachable: true, Role: pg.RoleStandby,
			Timeline: 1, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x9000}, LSNOK: true,
		}},
	}
	if got, _ := moreAdvancedPeer(o); got != "" {
		t.Fatalf("got %q, want none: a peer predating this node's restore must not outrank it", got)
	}
}

// A peer that qualified with an UNKNOWN timeline (transient StandbyTimeline failure,
// LSN known) must not be displaced by a timeline-known peer with LESS WAL (#298
// review): the incumbent's zero timeline was compared "as known" (hardcoded true), so
// tl=1 beat tl=0 regardless of LSN and the holder handed the lease to the lower-WAL
// node -- invariant 8 inverted.
func TestMoreAdvancedPeerKeepsHigherWALPeerWithUnknownTimeline(t *testing.T) {
	o := Observation{
		HoldLease: true,
		Local:     LocalState{HasData: true, Running: true, InRecovery: true, Timeline: 1, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x1000}, LSNOK: true},
		Peers: []PeerState{
			// Iterated first: far ahead on LSN, timeline unknown.
			{Name: "pg-1", Reachable: true, Role: pg.RoleStandby, TimelineOK: false, LSN: pg.LSN{Hi: 0, Lo: 0x9000}, LSNOK: true},
			// Iterated second: timeline known, but LESS WAL than pg-1.
			{Name: "pg-2", Reachable: true, Role: pg.RoleStandby, Timeline: 1, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x2000}, LSNOK: true},
		},
	}
	if got, _ := moreAdvancedPeer(o); got != "pg-1" {
		t.Fatalf("got %q, want pg-1: a timeline-known peer with less WAL must not displace the higher-WAL incumbent", got)
	}
}

// With no restore records anywhere -- every ordinary cluster -- ranking must be byte-identical
// to before: pure position. This is what keeps the change from touching normal failover.
func TestMoreAdvancedPeerUnchangedWithoutRestoreRecords(t *testing.T) {
	o := Observation{
		HoldLease: true,
		Local:     LocalState{HasData: true, Timeline: 1, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x1000}, LSNOK: true},
		Peers: []PeerState{{
			Name: "pg-1", Reachable: true, Role: pg.RoleStandby,
			Timeline: 1, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x9000}, LSNOK: true,
		}},
	}
	if got, _ := moreAdvancedPeer(o); got != "pg-1" {
		t.Fatalf("got %q, want pg-1: without restore records the LSN ranking must be unchanged", got)
	}
}

// Two nodes from the SAME restore rank on position, as they always did -- the identity is equal,
// so it cannot be a tiebreak.
func TestMoreAdvancedPeerRanksOnPositionWithinTheSameRestore(t *testing.T) {
	const r = "2026-08-24T12:00:00Z"
	o := Observation{
		HoldLease: true,
		Local:     LocalState{HasData: true, Timeline: 1, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x1000}, LSNOK: true, RestoredAt: r},
		Peers: []PeerState{{
			Name: "pg-1", Reachable: true, Role: pg.RoleStandby, RestoredAt: r,
			Timeline: 1, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x9000}, LSNOK: true,
		}},
	}
	if got, _ := moreAdvancedPeer(o); got != "pg-1" {
		t.Fatalf("got %q, want pg-1: peers from the same restore rank on position", got)
	}
}

// A standby cloned FROM a restored primary has its own record dropped by design, so it reports
// none. Ranking (not a veto) is what keeps that from barring it forever: with the primary
// unreachable -- a real failover -- nothing outranks it and it can still be promoted.
func TestRestoreAuthorityDoesNotBarPromotionWhenTheRestoredPeerIsGone(t *testing.T) {
	o := Observation{
		HoldLease: true,
		Local:     LocalState{HasData: true, Timeline: 2, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x9000}, LSNOK: true},
		Peers: []PeerState{{
			Name: "pg-1", Reachable: false, Gossip: false, RestoredAt: "2026-08-24T12:00:00Z",
		}},
	}
	if got, _ := moreAdvancedPeer(o); got != "" {
		t.Fatalf("got %q: an unreachable, un-gossiping peer must not block promotion", got)
	}
}

// Three nodes: local un-restored, one peer restored, one peer un-restored but AHEAD of local.
// The restored peer must win regardless of the order peers are iterated in. Before the
// bestRestoredAt guard the position branch overwrote the provenance winner, so pg-2 won when it
// was visited second -- the exact "stale peer promotes pre-restore data" failure this rule
// exists to prevent, invisible to the 2-node suite because it needs a THIRD node (#288).
func TestMoreAdvancedPeerRestoredPeerSurvivesAFartherAheadStalePeer(t *testing.T) {
	restored := PeerState{
		Name: "pg-1", Reachable: true, Role: pg.RolePrimary,
		Timeline: 1, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x1000}, LSNOK: true,
		RestoredAt: "2026-08-24T12:00:00Z",
	}
	stale := PeerState{
		Name: "pg-2", Reachable: true, Role: pg.RoleStandby,
		Timeline: 1, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x9000}, LSNOK: true,
	}
	for _, tc := range []struct {
		name  string
		peers []PeerState
	}{
		{"restored first", []PeerState{restored, stale}},
		{"stale first", []PeerState{stale, restored}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			o := Observation{
				HoldLease: true,
				Local:     LocalState{HasData: true, Timeline: 1, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x5000}, LSNOK: true},
				Peers:     tc.peers,
			}
			if got, _ := moreAdvancedPeer(o); got != "pg-1" {
				t.Fatalf("got %q, want pg-1: provenance must outrank position for both orders", got)
			}
		})
	}
}

// #288 review: a gossip-only restored peer must NOT suppress a reachable, position-ahead peer.
// It used to win on provenance, which skipped the position ranking and returned an unreachable
// winner -- the caller's gossip-only branch then fell through to a local promote, so this node
// promoted with less WAL than a live peer (invariant 8) AND lost the restore. Expect the
// reachable peer to be chosen for hand-off instead.
func TestMoreAdvancedPeerUnreachableRestoredPeerDoesNotSuppressReachableAheadPeer(t *testing.T) {
	o := Observation{
		HoldLease: true,
		Local:     LocalState{HasData: true, Timeline: 1, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x5000}, LSNOK: true},
		Peers: []PeerState{
			{ // restored, but only gossiping -- cannot serve
				Name: "pg-0", Reachable: false, Gossip: true, Role: pg.RolePrimary,
				Timeline: 1, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x1000}, LSNOK: true,
				RestoredAt: "2026-08-24T12:00:00Z",
			},
			{ // live and ahead of us on the same timeline
				Name: "pg-2", Reachable: true, Role: pg.RoleStandby,
				Timeline: 1, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x9000}, LSNOK: true,
			},
		},
	}
	got, reachable := moreAdvancedPeer(o)
	if got != "pg-2" || !reachable {
		t.Fatalf("got (%q, %v), want (pg-2, true): an unreachable restored peer must not suppress a live ahead peer", got, reachable)
	}
}

// #298 review: the POSITION ranking has the same masking hazard the provenance ranking had
// above. Steady state, primary just died: its gossip annotation (fresh for ~4x the reconcile
// interval, exactly the failover window) reports the highest LSN; a REACHABLE standby is also
// ahead of the lease-holding local standby. A single-best ranking returned the corpse
// (reachable=false) and the caller's steady-state branch promoted LOCALLY -- discarding the
// reachable standby's extra committed WAL on rewind. The reachable ahead peer must win.
func TestMoreAdvancedPeerGossipOnlyPeerDoesNotMaskReachableAheadPeer(t *testing.T) {
	o := Observation{
		HoldLease: true,
		Local:     LocalState{HasData: true, Timeline: 5, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x100}, LSNOK: true},
		Peers: []PeerState{
			{ // the just-dead primary: gossip-only, furthest ahead
				Name: "pg-0", Reachable: false, Gossip: true, Role: pg.RolePrimary,
				Timeline: 5, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x200}, LSNOK: true,
			},
			{ // live standby, ahead of local, behind the corpse
				Name: "pg-2", Reachable: true, Role: pg.RoleStandby,
				Timeline: 5, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x150}, LSNOK: true,
			},
		},
	}
	got, reachable := moreAdvancedPeer(o)
	if got != "pg-2" || !reachable {
		t.Fatalf("got (%q, %v), want (pg-2, true): a gossip-only corpse must not mask the live handoff target", got, reachable)
	}
	// And end to end: the holder-standby branch must hand off, not promote.
	o.Local.Running, o.Local.InRecovery = true, true
	if d := Decide(o); d.Action != ReleaseLease || d.Target != "pg-2" {
		t.Fatalf("Decide = %v target %q, want ReleaseLease to pg-2 (invariant 8)", d.Action, d.Target)
	}
}

// Action.String indexes a literal array by the Action's own value, so a new action
// appended to the const block without a matching entry PANICS the reconcile loop the
// first time it is decided -- in the audit log line, after the decision, on the path
// that was about to promote or fence. Assert the two lists line up.
func TestEveryActionRendersItsOwnName(t *testing.T) {
	want := []string{"NoOp", "Wait", "BootstrapInitdb", "BootstrapClone", "Promote",
		"StayPrimary", "Follow", "DemoteFence", "RejoinForward", "ReleaseLease",
		"StartLocal", "RestartLocal", "StartRecovery", "Switchover", "RecloneLocal"}
	// RecloneLocal is the last declared action; anything added after it must extend the
	// table above and the one in String().
	if int(RecloneLocal) != len(want)-1 {
		t.Fatalf("RecloneLocal = %d but the name table holds %d entries: String() will panic on the new action", RecloneLocal, len(want))
	}
	seen := map[string]bool{}
	for i, w := range want {
		got := Action(i).String()
		if got != w {
			t.Errorf("Action(%d) = %q, want %q", i, got, w)
		}
		if seen[got] {
			t.Errorf("duplicate action name %q: the audit trail cannot distinguish them", got)
		}
		seen[got] = true
	}
	// The named constants must agree with their positions, not just the count -- a
	// reordered const block silently remaps every persisted decision string.
	for _, c := range []struct {
		a    Action
		name string
	}{
		{NoOp, "NoOp"}, {Promote, "Promote"}, {DemoteFence, "DemoteFence"},
		{RejoinForward, "RejoinForward"}, {Switchover, "Switchover"},
	} {
		if c.a.String() != c.name {
			t.Errorf("%s renders as %q", c.name, c.a.String())
		}
	}
}

// #273: the RPO gate on automatic promotion. The lease-holding standby is the most-advanced
// reachable node (every earlier branch has passed); the gate asks whether even that is close
// enough to where the primary was, as recorded on the marker.
func TestLagGateRefusesAFarBehindHolder(t *testing.T) {
	local := LocalState{HasData: true, Running: true, InRecovery: true, Timeline: tl(5), TimelineOK: true, LSN: ls(0, 0x1000), LSNOK: true}
	marker := MarkerState{Present: true, Timeline: tl(5), Primary: "pg-0", LSN: ls(0, 0x1000+2<<20), LSNOK: true} // 2 MiB ahead
	cases := []struct {
		name       string
		obs        Observation
		wantAction Action
		wantInWhy  string
	}{
		{"gate off (0) promotes", Observation{HoldLease: true, LocalNode: "pg-1", Local: local, Marker: marker, MaxLagBytes: 0}, Promote, ""},
		{"lag above the limit releases, naming the gate", Observation{HoldLease: true, LocalNode: "pg-1", Local: local, Marker: marker, MaxLagBytes: 1 << 20}, ReleaseLease, LagGateReason},
		{"lag exactly at the limit promotes", Observation{HoldLease: true, LocalNode: "pg-1", Local: local, Marker: marker, MaxLagBytes: 2 << 20}, Promote, ""},
		{"caught-up standby promotes under a tight limit", Observation{HoldLease: true, LocalNode: "pg-1", Local: LocalState{HasData: true, Running: true, InRecovery: true, Timeline: tl(5), TimelineOK: true, LSN: ls(0, 0x1000+2<<20), LSNOK: true}, Marker: marker, MaxLagBytes: 1}, Promote, ""},
		{"standby ahead of the recorded position promotes", Observation{HoldLease: true, LocalNode: "pg-1", Local: LocalState{HasData: true, Running: true, InRecovery: true, Timeline: tl(5), TimelineOK: true, LSN: ls(0, 0x1000+3<<20), LSNOK: true}, Marker: marker, MaxLagBytes: 1}, Promote, ""},
		{"no recorded position: the gate steps aside", Observation{HoldLease: true, LocalNode: "pg-1", Local: local, Marker: MarkerState{Present: true, Timeline: tl(5), Primary: "pg-0"}, MaxLagBytes: 1}, Promote, ""},
		{"unknown local LSN: the gate steps aside", Observation{HoldLease: true, LocalNode: "pg-1", Local: LocalState{HasData: true, Running: true, InRecovery: true, Timeline: tl(5), TimelineOK: true}, Marker: marker, MaxLagBytes: 1}, Promote, ""},
		{"recorded position from another timeline is not compared", Observation{HoldLease: true, LocalNode: "pg-1", Local: LocalState{HasData: true, Running: true, InRecovery: true, Timeline: tl(6), TimelineOK: true, LSN: ls(0, 0x1000), LSNOK: true}, Marker: MarkerState{Present: true, Timeline: tl(5), LSN: ls(0, 0x1000+2<<20), LSNOK: true}, MaxLagBytes: 1}, Promote, ""},
		{"operator acceptance naming this node promotes despite the lag", Observation{HoldLease: true, LocalNode: "pg-1", AcceptLagTarget: "pg-1", Local: local, Marker: marker, MaxLagBytes: 1 << 20}, Promote, ""},
		{"a pending switchover-target is NOT an acceptance of the loss", Observation{HoldLease: true, LocalNode: "pg-1", SwitchoverTarget: "pg-1", Local: local, Marker: marker, MaxLagBytes: 1 << 20}, ReleaseLease, LagGateReason},
		{"acceptance naming a further-behind node is ignored and the refusal names this node", Observation{HoldLease: true, LocalNode: "pg-1", AcceptLagTarget: "pg-2", Local: local, Marker: marker, MaxLagBytes: 1 << 20,
			Peers: []PeerState{standby("pg-2", 5, 0, 0x800)}}, ReleaseLease, "annotate pg-1 instead"},
		{"the refusal tells the operator which node to annotate", Observation{HoldLease: true, LocalNode: "pg-1", Local: local, Marker: marker, MaxLagBytes: 1 << 20}, ReleaseLease, "pg-ha/accept-failover-lag=pg-1"},
		{"acceptance is inert while the gate is off", Observation{HoldLease: true, LocalNode: "pg-1", AcceptLagTarget: "pg-2", Local: local, Marker: marker, MaxLagBytes: 0,
			Peers: []PeerState{standby("pg-2", 5, 0, 0x800)}}, Promote, ""},
		// A recorded position that does not parse fails CLOSED, like every malformed marker
		// field: the gate cannot measure, so it refuses rather than promoting blind.
		{"a malformed recorded position refuses (fail closed)", Observation{HoldLease: true, LocalNode: "pg-1", Local: local, Marker: MarkerState{Present: true, Timeline: tl(5), Primary: "pg-0", LSNMalformed: true}, MaxLagBytes: 1 << 20}, ReleaseLease, "does not parse"},
		{"a malformed recorded position is inert while the gate is off", Observation{HoldLease: true, LocalNode: "pg-1", Local: local, Marker: MarkerState{Present: true, Timeline: tl(5), Primary: "pg-0", LSNMalformed: true}, MaxLagBytes: 0}, Promote, ""},
		{"operator acceptance waives a malformed recorded position too", Observation{HoldLease: true, LocalNode: "pg-1", AcceptLagTarget: "pg-1", Local: local, Marker: MarkerState{Present: true, Timeline: tl(5), Primary: "pg-0", LSNMalformed: true}, MaxLagBytes: 1 << 20}, Promote, ""},
		// The refusal prints the real marker name when the observation carries it, so the
		// command in the ERROR line and /v1/cluster can be pasted as is.
		{"the refusal prints the exact marker name", Observation{HoldLease: true, LocalNode: "pg-1", MarkerName: "db-pg-primary", Local: local, Marker: marker, MaxLagBytes: 1 << 20}, ReleaseLease, "kubectl annotate configmap db-pg-primary pg-ha/accept-failover-lag=pg-1"},
		{"... and the documented placeholder without one", Observation{HoldLease: true, LocalNode: "pg-1", Local: local, Marker: marker, MaxLagBytes: 1 << 20}, ReleaseLease, "configmap <fullname>-primary"},
	}
	for _, c := range cases {
		got := Decide(c.obs)
		if got.Action != c.wantAction {
			t.Errorf("%s: action = %s (%s), want %s", c.name, got.Action, got.Reason, c.wantAction)
		}
		if c.wantInWhy != "" && !strings.Contains(got.Reason, c.wantInWhy) {
			t.Errorf("%s: reason %q lacks %q", c.name, got.Reason, c.wantInWhy)
		}
	}
}

// The gate ranks AFTER the handoff to a more-advanced reachable peer and after the highwater
// guard: a holder that must release for either of those reasons never reaches it, so the lag
// reason only ever describes a node that would otherwise have promoted.
// The acceptance never jumps the most-advanced ranking (invariant 8): a further-behind node
// that was named still hands the lease to the more-advanced standby, which then refuses on
// lag and tells the operator to annotate IT instead -- no livelock, no extra WAL discarded.
func TestLagAcceptanceDoesNotJumpTheMostAdvancedRanking(t *testing.T) {
	marker := MarkerState{Present: true, Timeline: tl(5), LSN: ls(0, 0x1000+2<<20), LSNOK: true}
	named := Observation{HoldLease: true, LocalNode: "pg-2", AcceptLagTarget: "pg-2", Marker: marker, MaxLagBytes: 1 << 20,
		Local: LocalState{HasData: true, Running: true, InRecovery: true, Timeline: tl(5), TimelineOK: true, LSN: ls(0, 0x100), LSNOK: true},
		Peers: []PeerState{standby("pg-1", 5, 0, 0x1000)}}
	if got := Decide(named); got.Action != ReleaseLease || got.Target != "pg-1" || strings.Contains(got.Reason, LagGateReason) {
		t.Errorf("the named but further-behind node must still hand off to the most-advanced one: %+v", got)
	}
	ahead := Observation{HoldLease: true, LocalNode: "pg-1", AcceptLagTarget: "pg-2", Marker: marker, MaxLagBytes: 1 << 20,
		Local: LocalState{HasData: true, Running: true, InRecovery: true, Timeline: tl(5), TimelineOK: true, LSN: ls(0, 0x1000), LSNOK: true},
		Peers: []PeerState{standby("pg-2", 5, 0, 0x100)}}
	if got := Decide(ahead); got.Action != ReleaseLease || !strings.Contains(got.Reason, "annotate pg-1 instead") {
		t.Errorf("the most-advanced node must refuse and name itself: %+v", got)
	}
}

func TestLagGateDoesNotPreemptEarlierGuards(t *testing.T) {
	local := LocalState{HasData: true, Running: true, InRecovery: true, Timeline: tl(5), TimelineOK: true, LSN: ls(0, 0x1000), LSNOK: true}
	marker := MarkerState{Present: true, Timeline: tl(5), LSN: ls(0, 0x1000+2<<20), LSNOK: true}
	ahead := Observation{HoldLease: true, LocalNode: "pg-1", Local: local, Marker: marker, MaxLagBytes: 1,
		Peers: []PeerState{standby("pg-2", 5, 0, 0x1000+1<<20)}}
	if got := Decide(ahead); got.Action != ReleaseLease || got.Target != "pg-2" || strings.Contains(got.Reason, LagGateReason) {
		t.Errorf("more-advanced peer should win the handoff before the gate speaks: %+v", got)
	}
	below := Observation{HoldLease: true, LocalNode: "pg-1", Local: local, Marker: MarkerState{Present: true, Timeline: tl(7), LSN: ls(0, 0x1000+2<<20), LSNOK: true}, MaxLagBytes: 1}
	if got := Decide(below); got.Action != ReleaseLease || strings.Contains(got.Reason, LagGateReason) || !strings.Contains(got.Reason, "highwater") {
		t.Errorf("highwater guard should speak before the gate: %+v", got)
	}
}

// A peer refusing connections at max_connections is alive with an unknown position. Within
// its grace a lease-holding standby waits rather than promote past it, unless fresh gossip
// shows it is not ahead; past the grace the ordinary unreachable-peer logic applies.
func TestDecideSaturation(t *testing.T) {
	localStandby := LocalState{HasData: true, Running: true, InRecovery: true, Timeline: tl(5), TimelineOK: true, LSN: ls(5, 0x100), LSNOK: true}
	saturated := func(p PeerState, wait bool) PeerState {
		p.Reachable, p.Saturated, p.SaturatedWait = false, true, wait
		return p
	}
	cases := []struct {
		name string
		obs  Observation
		want Action
	}{
		{"saturated local primary, process alive, holder -> wait, never a step-down",
			Observation{HoldLease: true, LocalProcessAlive: true, Local: LocalState{HasData: true, Saturated: true, Timeline: tl(5), TimelineOK: true}}, Wait},
		{"saturated peer without gossip inside grace -> wait",
			Observation{HoldLease: true, Local: localStandby, Peers: []PeerState{saturated(PeerState{Name: "pg-2"}, true)}}, Wait},
		{"saturated peer whose gossip is ahead, inside grace -> wait",
			Observation{HoldLease: true, Local: localStandby, Peers: []PeerState{saturated(gossipPeer("pg-2", 5, 5, 0x200), true)}}, Wait},
		{"saturated peer whose gossip is behind -> promote",
			Observation{HoldLease: true, Local: localStandby, Peers: []PeerState{saturated(gossipPeer("pg-2", 5, 5, 0x80), true)}}, Promote},
		{"saturated peer whose gossip carries no LSN, inside grace -> wait",
			Observation{HoldLease: true, Local: localStandby, Peers: []PeerState{saturated(func() PeerState {
				p := gossipPeer("pg-2", 5, 5, 0x80)
				p.LSNOK = false
				return p
			}(), true)}}, Wait},
		{"saturated peer past its grace -> promote",
			Observation{HoldLease: true, Local: localStandby, Peers: []PeerState{saturated(PeerState{Name: "pg-2"}, false)}}, Promote},
		{"reachable peer ahead still wins the handoff over a saturated one",
			Observation{HoldLease: true, Local: localStandby, Peers: []PeerState{standby("pg-1", 5, 5, 0x200), saturated(PeerState{Name: "pg-2"}, true)}}, ReleaseLease},
		{"saturated local standby holder inside the grace -> wait",
			Observation{HoldLease: true, LocalProcessAlive: true, Local: LocalState{HasData: true, Saturated: true, InRecovery: true}}, Wait},
		{"saturated local standby holder past the grace -> release the lease",
			Observation{HoldLease: true, LocalProcessAlive: true, LocalSaturationExpired: true, Local: LocalState{HasData: true, Saturated: true, InRecovery: true}}, ReleaseLease},
		{"local standby holder past the grace on a timeout tick -> release the lease",
			Observation{HoldLease: true, LocalProcessAlive: true, LocalSaturationExpired: true, Local: LocalState{HasData: true, InRecovery: true}}, ReleaseLease},
		{"saturated local standby past the grace without the lease -> wait",
			Observation{LocalProcessAlive: true, LocalSaturationExpired: true, Local: LocalState{HasData: true, Saturated: true, InRecovery: true}}, Wait},
		{"saturated local primary holder past the grace, not yet stuck -> wait for self-health",
			Observation{HoldLease: true, LocalProcessAlive: true, LocalSaturationExpired: true, Local: LocalState{HasData: true, Saturated: true}}, Wait},
	}
	for _, c := range cases {
		if got := Decide(c.obs); got.Action != c.want {
			t.Errorf("%s: got %v (%s), want %v", c.name, got.Action, got.Reason, c.want)
		}
	}
}

// #275: member tags. A nofailover member is never promoted automatically and never a
// handoff or switchover target, but keeps the primary role it already holds.
func TestDecideNoFailover(t *testing.T) {
	localStandby := LocalState{HasData: true, Running: true, InRecovery: true, Timeline: tl(5), TimelineOK: true, LSN: ls(5, 0x100), LSNOK: true}
	localPrimary := LocalState{HasData: true, Running: true, Timeline: tl(5), TimelineOK: true, LSN: ls(5, 0x100), LSNOK: true}
	dataStopped := LocalState{HasData: true, Timeline: tl(5), TimelineOK: true}
	tagged := func(names ...string) map[string]bool {
		m := map[string]bool{}
		for _, n := range names {
			m[n] = true
		}
		return m
	}
	cases := []struct {
		name       string
		obs        Observation
		wantAction Action
		wantTarget string
		wantReason string
	}{
		{"tagged holder standby, caught up and most-advanced -> release, never promote",
			Observation{HoldLease: true, LocalNode: "pg-1", Local: localStandby, NoFailover: tagged("pg-1"), Peers: []PeerState{standby("pg-2", 5, 5, 0x80)}},
			ReleaseLease, "", NoFailoverReason},
		{"tagged holder standby, alone -> release (no failover onto it, even with nobody else)",
			Observation{HoldLease: true, LocalNode: "pg-1", Local: localStandby, NoFailover: tagged("pg-1")},
			ReleaseLease, "", NoFailoverReason},
		{"tag on a different node does not stop this holder promoting",
			Observation{HoldLease: true, LocalNode: "pg-1", Local: localStandby, NoFailover: tagged("pg-2"), Peers: []PeerState{standby("pg-2", 5, 5, 0x80)}},
			Promote, "", ""},
		{"a tagged peer further ahead is no handoff target -> promote locally",
			Observation{HoldLease: true, LocalNode: "pg-1", Local: localStandby, NoFailover: tagged("pg-2"), Peers: []PeerState{standby("pg-2", 5, 5, 0x200)}},
			Promote, "", ""},
		{"untagged, the same peer further ahead -> hand off to it (control)",
			Observation{HoldLease: true, LocalNode: "pg-1", Local: localStandby, Peers: []PeerState{standby("pg-2", 5, 5, 0x200)}},
			ReleaseLease, "pg-2", ""},
		{"a tagged peer ahead does not mask an eligible one also ahead",
			Observation{HoldLease: true, LocalNode: "pg-1", Local: localStandby, NoFailover: tagged("pg-2"), Peers: []PeerState{standby("pg-2", 5, 5, 0x300), standby("pg-3", 5, 5, 0x200)}},
			ReleaseLease, "pg-3", ""},
		{"a saturated tagged peer does not hold the promote",
			Observation{HoldLease: true, LocalNode: "pg-1", Local: localStandby, NoFailover: tagged("pg-2"), Peers: []PeerState{{Name: "pg-2", Saturated: true, SaturatedWait: true}}},
			Promote, "", ""},
		{"tagged running primary keeps serving",
			Observation{HoldLease: true, LocalNode: "pg-0", Local: localPrimary, NoFailover: tagged("pg-0"), Peers: []PeerState{standby("pg-1", 5, 5, 0x100)}},
			StayPrimary, "", ""},
		{"tagged stopped standby-state holder releases before starting",
			Observation{HoldLease: true, LocalNode: "pg-1", Local: LocalState{HasData: true, InRecovery: true, Timeline: tl(5), TimelineOK: true}, NoFailover: tagged("pg-1")},
			ReleaseLease, "", NoFailoverReason},
		{"tagged starting standby holder releases instead of waiting",
			Observation{HoldLease: true, LocalProcessAlive: true, LocalNode: "pg-1", Local: LocalState{HasData: true, InRecovery: true}, NoFailover: tagged("pg-1")},
			ReleaseLease, "", NoFailoverReason},
		{"tagged stopped primary-state holder the marker does not record releases (a fresh clone reads in production)",
			Observation{HoldLease: true, LocalNode: "pg-0", Local: dataStopped, NoFailover: tagged("pg-0"), Marker: MarkerState{Present: true, Timeline: tl(5), Primary: "pg-1"}},
			ReleaseLease, "", NoFailoverReason},
		{"tagged stopped primary-state holder the marker records resumes",
			Observation{HoldLease: true, LocalNode: "pg-0", Local: dataStopped, NoFailover: tagged("pg-0"), Marker: MarkerState{Present: true, Timeline: tl(5), Primary: "pg-0"}},
			StartLocal, "", ""},
		{"switchover to a tagged, caught-up standby is not acted on, and says why",
			Observation{HoldLease: true, LocalNode: "pg-0", Local: localPrimary, SwitchoverTarget: "pg-1", NoFailover: tagged("pg-1"), Peers: []PeerState{standby("pg-1", 5, 5, 0x100)}},
			StayPrimary, "", "pg-ha/nofailover"},
		{"tagged non-holder standby still follows the leader",
			Observation{LocalNode: "pg-1", LeaderIdentity: "pg-0", Local: localStandby, NoFailover: tagged("pg-1"), Peers: []PeerState{primary("pg-0", 5, 5, 0x100)}},
			Follow, "pg-0", ""},
		// The marker's recorded primary is exempt: at a full restart it was started read-only
		// (StartRecovery) and must still win the ranking and promote, or its unstreamed tail
		// is discarded.
		{"tagged peer that the marker records as primary, ahead -> hand off to it",
			Observation{HoldLease: true, LocalNode: "pg-1", Local: localStandby, NoFailover: tagged("pg-0"), Marker: MarkerState{Present: true, Timeline: tl(5), Primary: "pg-0"}, Peers: []PeerState{standby("pg-0", 5, 5, 0x200)}},
			ReleaseLease, "pg-0", ""},
		{"tagged holder that the marker records as primary, read-only after a restart -> promote",
			Observation{HoldLease: true, LocalNode: "pg-0", Local: localStandby, NoFailover: tagged("pg-0"), Marker: MarkerState{Present: true, Timeline: tl(5), Primary: "pg-0"}, Peers: []PeerState{standby("pg-1", 5, 5, 0x80)}},
			Promote, "", ""},
		{"a malformed marker grants no exemption",
			Observation{HoldLease: true, LocalNode: "pg-0", Local: localStandby, NoFailover: tagged("pg-0"), Marker: MarkerState{Present: true, Malformed: true, Primary: "pg-0"}},
			ReleaseLease, "", NoFailoverReason},
		{"pause outranks the tag",
			Observation{Paused: true, HoldLease: true, LocalNode: "pg-1", Local: localStandby, NoFailover: tagged("pg-1")},
			NoOp, "", ""},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got := Decide(c.obs)
			if got.Action != c.wantAction || got.Target != c.wantTarget {
				t.Fatalf("Decide = %v(%q) %q; want %v(%q)", got.Action, got.Target, got.Reason, c.wantAction, c.wantTarget)
			}
			if c.wantReason != "" && !strings.Contains(got.Reason, c.wantReason) {
				t.Fatalf("reason %q does not mention %q", got.Reason, c.wantReason)
			}
		})
	}
}

// A standby whose history diverged on the SAME timeline number -- two nodes promoted from one
// timeline at one LSN, so both wrote "timeline 3" -- cannot start: archive recovery restores the
// primary's copy of a segment, finds no checkpoint record where the local control file points,
// and the startup process PANICs. Nothing else catches it: newestPrimaryAbove sees no newer
// timeline, StandbyStalled needs a RUNNING standby, and pg_rewind sees one timeline and reports
// nothing to rewind. StartLocal on every tick was a crash loop with no exit. Observed live: a
// standby restarted for two days with "could not locate a valid checkpoint record".
func TestDecideReclonesAStandbyThatKeepsFailingToStart(t *testing.T) {
	o := Observation{
		LeaderIdentity:     "pg-0",
		Local:              LocalState{HasData: true, InRecovery: true, Timeline: 3, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x5000000}, LSNOK: true},
		Peers:              []PeerState{{Name: "pg-0", Reachable: true, Role: pg.RolePrimary, Timeline: 3, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x9000000}, LSNOK: true}},
		StandbyUnstartable: true,
	}
	d := Decide(o)
	if d.Action != RecloneLocal || d.Target != "pg-0" {
		t.Fatalf("got %v %q (%s), want RecloneLocal pg-0", d.Action, d.Target, d.Reason)
	}
}

// #404 review: after a dual promotion the losing standby's control file can still read the OLD
// timeline while the leader is on the new one, so it has a newer peer. Rejoining it rewinds
// nothing and the start PANICs again; once its starts keep failing, the re-clone must win over
// the older-timeline rejoin. With the re-clone spent, the rejoin runs as before.
func TestDecideReclonesAnUnstartableStandbyAheadOfTheOlderTimelineRejoin(t *testing.T) {
	o := Observation{
		LeaderIdentity:     "pg-0",
		Local:              LocalState{HasData: true, InRecovery: true, Timeline: 3, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x5000000}, LSNOK: true},
		Peers:              []PeerState{{Name: "pg-0", Reachable: true, Role: pg.RolePrimary, Timeline: 4, TimelineOK: true, LSN: pg.LSN{Hi: 0, Lo: 0x9000000}, LSNOK: true}},
		StandbyUnstartable: true,
		LocalWALTimeline:   4,
	}
	// #404 review: a newer-timeline peer gets one rejoin first; pg_rewind repairs a fork in
	// seconds where a re-clone costs a base backup and the one attempt.
	if d := Decide(o); d.Action != RejoinForward || d.Target != "pg-0" {
		t.Fatalf("got %v %q (%s), want RejoinForward pg-0 before any re-clone", d.Action, d.Target, d.Reason)
	}
	o.UnstartableRejoinTried = true
	if d := Decide(o); d.Action != RecloneLocal || d.Target != "pg-0" {
		t.Fatalf("got %v %q (%s), want RecloneLocal pg-0 once the rejoin did not converge", d.Action, d.Target, d.Reason)
	}
	o.UnstartableRecloneSpent = true
	if d := Decide(o); d.Action != RejoinForward {
		t.Fatalf("got %v (%s), want RejoinForward once the re-clone is spent", d.Action, d.Reason)
	}
	o.UnstartableRecloneSpent, o.StandbyUnstartable = false, false
	if d := Decide(o); d.Action != RejoinForward {
		t.Fatalf("got %v (%s), want RejoinForward without repeated failed starts", d.Action, d.Reason)
	}
}

// Without the repeated failure the ordinary start stands: one failed start is a crash, a restart,
// a full disk -- not evidence that the data directory is beyond use.
func TestDecideStartsAStoppedStandbyThatIsNotKnownUnstartable(t *testing.T) {
	o := Observation{
		LeaderIdentity: "pg-0",
		Local:          LocalState{HasData: true, InRecovery: true, Timeline: 3, TimelineOK: true},
		Peers:          []PeerState{{Name: "pg-0", Reachable: true, Role: pg.RolePrimary, Timeline: 3, TimelineOK: true}},
	}
	if d := Decide(o); d.Action != StartLocal {
		t.Fatalf("got %v (%s), want StartLocal", d.Action, d.Reason)
	}
}

// The re-clone runs once. A start that still fails on a fresh clone has a cause a re-clone cannot
// fix (configuration, disk, the image), and each re-clone is a full base backup, so repeating it
// would only load the primary and the network for nothing.
func TestDecideDoesNotRecloneAgainOnceTheRecloneIsSpent(t *testing.T) {
	o := Observation{
		LeaderIdentity:          "pg-0",
		Local:                   LocalState{HasData: true, InRecovery: true, Timeline: 3, TimelineOK: true},
		Peers:                   []PeerState{{Name: "pg-0", Reachable: true, Role: pg.RolePrimary, Timeline: 3, TimelineOK: true}},
		StandbyUnstartable:      true,
		UnstartableRecloneSpent: true,
	}
	if d := Decide(o); d.Action != StartLocal {
		t.Fatalf("got %v (%s), want StartLocal (re-clone already spent)", d.Action, d.Reason)
	}
}

// Clone only from the lease holder serving as primary, for the reason BootstrapClone gives: a
// read-write node that is not the leader is an old primary about to be fenced.
func TestDecideDoesNotRecloneFromANonLeaderPrimary(t *testing.T) {
	o := Observation{
		LeaderIdentity:     "pg-2",
		Local:              LocalState{HasData: true, InRecovery: true, Timeline: 3, TimelineOK: true},
		Peers:              []PeerState{{Name: "pg-0", Reachable: true, Role: pg.RolePrimary, Timeline: 3, TimelineOK: true}},
		StandbyUnstartable: true,
	}
	if d := Decide(o); d.Action == RecloneLocal {
		t.Fatalf("re-cloned from %q, which does not hold the lease: %s", d.Target, d.Reason)
	}
}

// #404 review: primary-state data is never re-cloned by this path, even behind the leader by its
// checkpoint: WAL past that checkpoint can hold acknowledged commits the comparison cannot see,
// and a successful re-clone deletes the only copy. Its failed starts page instead.
func TestDecideNeverReclonesPrimaryStateData(t *testing.T) {
	o := Observation{
		LeaderIdentity:     "pg-0",
		Local:              LocalState{HasData: true, InRecovery: false, Timeline: 3, TimelineOK: true, LSN: pg.LSN{Lo: 0x5000000}, LSNOK: true},
		Peers:              []PeerState{{Name: "pg-0", Reachable: true, Role: pg.RolePrimary, Timeline: 3, TimelineOK: true, LSN: pg.LSN{Lo: 0x9000000}, LSNOK: true}},
		StandbyUnstartable: true,
	}
	if d := Decide(o); d.Action == RecloneLocal {
		t.Fatalf("re-cloned primary-state data: %s", d.Reason)
	}
}

// #404 review: an old primary's StartRecovery start writes "in archive recovery" to pg_control
// once it finds its checkpoint, so a later PANIC in redo leaves it reading as standby-state.
// The agent's record that the volume carried primary history keeps it out of RecloneLocal.
func TestDecideNeverReclonesAVolumeWithPrimaryHistory(t *testing.T) {
	o := Observation{
		LeaderIdentity:       "pg-0",
		Local:                LocalState{HasData: true, InRecovery: true, Timeline: 3, TimelineOK: true, LSN: pg.LSN{Lo: 0x5000000}, LSNOK: true},
		Peers:                []PeerState{{Name: "pg-0", Reachable: true, Role: pg.RolePrimary, Timeline: 3, TimelineOK: true, LSN: pg.LSN{Lo: 0x9000000}, LSNOK: true}},
		StandbyUnstartable:   true,
		LocalStandbyUnproven: true,
	}
	if d := Decide(o); d.Action == RecloneLocal {
		t.Fatalf("re-cloned a volume with primary history: %s", d.Reason)
	}
}

// Primary-state data ahead of the leader may be the only copy of committed writes: never re-cloned
// by this path, whatever its starts do.
func TestDecideNeverReclonesPrimaryStateDataAheadOfTheLeader(t *testing.T) {
	o := Observation{
		LeaderIdentity:     "pg-0",
		Local:              LocalState{HasData: true, InRecovery: false, Timeline: 3, TimelineOK: true, LSN: pg.LSN{Lo: 0x9000001}, LSNOK: true},
		Peers:              []PeerState{{Name: "pg-0", Reachable: true, Role: pg.RolePrimary, Timeline: 3, TimelineOK: true, LSN: pg.LSN{Lo: 0x9000000}, LSNOK: true}},
		StandbyUnstartable: true,
	}
	if d := Decide(o); d.Action == RecloneLocal {
		t.Fatalf("re-cloned primary-state data ahead of the leader: %s", d.Reason)
	}
}

// An ex-primary started read-only by StartRecovery on a NEWER timeline than the leader reads
// InRecovery once archive recovery began. Re-cloning it would delete history no other node has.
func TestDecideDoesNotRecloneDataOnANewerTimelineThanTheLeader(t *testing.T) {
	o := Observation{
		LeaderIdentity:     "pg-0",
		Local:              LocalState{HasData: true, InRecovery: true, Timeline: 4, TimelineOK: true},
		Peers:              []PeerState{{Name: "pg-0", Reachable: true, Role: pg.RolePrimary, Timeline: 3, TimelineOK: true}},
		StandbyUnstartable: true,
	}
	if d := Decide(o); d.Action == RecloneLocal {
		t.Fatalf("re-cloned TL4 data from a TL3 leader: %s", d.Reason)
	}
}

// An unknown local timeline cannot prove the leader is not behind: no re-clone.
func TestDecideDoesNotRecloneWhenTheLocalTimelineIsUnknown(t *testing.T) {
	o := Observation{
		LeaderIdentity:     "pg-0",
		Local:              LocalState{HasData: true, InRecovery: true},
		Peers:              []PeerState{{Name: "pg-0", Reachable: true, Role: pg.RolePrimary, Timeline: 3, TimelineOK: true}},
		StandbyUnstartable: true,
	}
	if d := Decide(o); d.Action == RecloneLocal {
		t.Fatalf("re-cloned with an unknown local timeline: %s", d.Reason)
	}
}

// The control file can still read the old checkpoint timeline after a promotion; a newer
// timeline in the local pg_wal blocks the re-clone just the same.
func TestDecideDoesNotRecloneWhenLocalWALIsOnANewerTimeline(t *testing.T) {
	o := Observation{
		LeaderIdentity:     "pg-0",
		Local:              LocalState{HasData: true, InRecovery: true, Timeline: 3, TimelineOK: true},
		Peers:              []PeerState{{Name: "pg-0", Reachable: true, Role: pg.RolePrimary, Timeline: 3, TimelineOK: true}},
		StandbyUnstartable: true,
		LocalWALTimeline:   4,
	}
	if d := Decide(o); d.Action == RecloneLocal {
		t.Fatalf("re-cloned with TL4 WAL locally and a TL3 leader: %s", d.Reason)
	}
}

// #404 review: the re-clone deletes the old copy once the clone succeeds, so it must never
// discard history the leader does not have. Each case starts from a re-cloneable observation and
// changes one fact.
func TestDecideDoesNotRecloneHistoryTheLeaderLacks(t *testing.T) {
	base := func() Observation {
		return Observation{
			LeaderIdentity:     "pg-0",
			Local:              LocalState{HasData: true, InRecovery: true, Timeline: 3, TimelineOK: true, LSN: pg.LSN{Lo: 0x5000000}, LSNOK: true},
			Peers:              []PeerState{{Name: "pg-0", Reachable: true, Role: pg.RolePrimary, Timeline: 3, TimelineOK: true, LSN: pg.LSN{Lo: 0x9000000}, LSNOK: true}},
			StandbyUnstartable: true,
		}
	}
	if d := Decide(base()); d.Action != RecloneLocal {
		t.Fatalf("base: got %v (%s), want RecloneLocal", d.Action, d.Reason)
	}
	cases := map[string]func(*Observation){
		// An ex-primary with WAL the leader never received, on the same timeline.
		"local checkpoint ahead of the leader": func(o *Observation) { o.Local.LSN = pg.LSN{Lo: 0xA000000} },
		"local LSN unknown":                    func(o *Observation) { o.Local.LSNOK = false },
		"leader LSN unknown":                   func(o *Observation) { o.Peers[0].LSNOK = false },
		// A fresh PITR restore is the history the operator asked for (#288).
		"local restored after the leader": func(o *Observation) {
			o.Local.RestoredAt = "2026-12-04T10:00:00Z"
			o.Peers[0].RestoredAt = "2026-12-01T10:00:00Z"
		},
		"local restored, leader never": func(o *Observation) { o.Local.RestoredAt = "2026-12-04T10:00:00Z" },
	}
	for name, mutate := range cases {
		t.Run(name, func(t *testing.T) {
			o := base()
			mutate(&o)
			if d := Decide(o); d.Action == RecloneLocal {
				t.Fatalf("re-cloned: %s", d.Reason)
			}
		})
	}
	// Equal positions, and a leader restored at the same time as this volume, still re-clone.
	o := base()
	o.Local.LSN = o.Peers[0].LSN
	o.Local.RestoredAt, o.Peers[0].RestoredAt = "2026-12-01T10:00:00Z", "2026-12-01T10:00:00Z"
	if d := Decide(o); d.Action != RecloneLocal {
		t.Fatalf("equal LSN and restore: got %v (%s), want RecloneLocal", d.Action, d.Reason)
	}
}
