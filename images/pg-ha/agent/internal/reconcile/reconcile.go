// Package reconcile is the agent's brain: a pure function from an Observation of
// the world to a single Decision. It holds no state and performs no I/O, so it is
// exhaustively unit-testable and an agent crash mid-action recovers by simply
// re-observing and re-deciding (the crash-consistency property, Part H3).
//
// The Lease is the sole authority for who MAY be primary; these rules add the
// data-safety gates the Lease cannot express (most-advanced election, forward-only
// rewind, the stale-winner/highwater guard) so a node never serves or discards
// committed data incorrectly.
package reconcile

import (
	"fmt"
	"github.com/cagriekin/pg-ha-agent/internal/pg"

	"github.com/cagriekin/pg-ha-agent/internal/podname"
)

// Action is what the agent should do this tick.
type Action int

const (
	NoOp            Action = iota
	Wait                   // observe again; take no destructive action
	BootstrapInitdb        // empty data + lease + no live primary: initdb as primary
	BootstrapClone         // empty data + not the chosen primary: clone from Target
	Promote                // standby holds lease, caught up & most-advanced: promote
	StayPrimary            // holds lease, already a current primary: assert routing only
	Follow                 // not holder, standby: follow Target (the leader)
	DemoteFence            // read-write without the lease: demote now (soft fence)
	RejoinForward          // local data behind Target's newer timeline: rewind forward
	ReleaseLease           // holds lease but must not serve (stale/behind/unhealthy): release + step down
	StartLocal             // initialized but stopped, and safe to start in its on-disk role
	RestartLocal           // stuck single-node primary: force-restart postgres in place (no peer to fail over to)
	StartRecovery          // non-holder primary-state data: start READ-ONLY (standby.signal) so its true position is observable
	Switchover             // operator-requested handoff: a caught-up target standby exists; clear the request + step down so it promotes
	RecloneLocal           // standby-state data that keeps failing to start: re-clone from Target, preserving the old copy
)

func (a Action) String() string {
	return [...]string{"NoOp", "Wait", "BootstrapInitdb", "BootstrapClone", "Promote",
		"StayPrimary", "Follow", "DemoteFence", "RejoinForward", "ReleaseLease", "StartLocal", "RestartLocal", "StartRecovery", "Switchover", "RecloneLocal"}[a]
}

// Decision is the chosen action plus the peer it targets and a human reason for
// the audit trail (Part H6).
type Decision struct {
	Action Action
	Target string
	Reason string
}

func d(a Action, target, reason string) Decision {
	return Decision{Action: a, Target: target, Reason: reason}
}

// LocalState is the local node's state. Timeline comes from pg_controldata when the
// node is not a running primary (so it is meaningful even for a stopped/standby node).
type LocalState struct {
	// RestoredAt is the FinishedAt of the last successful pgBackRest restore on this node's
	// volume, "" if none (#288). See PeerState.RestoredAt for why it ranks.
	RestoredAt string
	HasData    bool
	Running    bool
	// Saturated: postgres refused the agent's connection with too_many_connections, so
	// Running is false but the postmaster is provably alive (see pg.NodeState.Saturated).
	Saturated  bool
	InRecovery bool
	Timeline   pg.Timeline
	TimelineOK bool
	LSN        pg.LSN
	LSNOK      bool
}

// PeerState is a sibling's observed state. Position (Timeline/LSN) comes from a
// live SQL probe when Reachable, or from the peer's gossiped pod annotation when
// not (Gossip=true) -- the latter lets the most-advanced election rank a
// stopped/unreachable peer at cold boot. A gossip-only peer is never a rewind or
// follow target (it is unreachable); it only informs the release/handoff decision.
type PeerState struct {
	Name       string
	Reachable  bool
	Gossip     bool // position is from gossip (peer not SQL-reachable)
	Role       pg.Role
	Timeline   pg.Timeline
	TimelineOK bool
	LSN        pg.LSN
	LSNOK      bool
	// Saturated: the peer refused the probe with too_many_connections -- alive, but its
	// live role and position are unreadable (it is not Reachable).
	Saturated bool
	// SaturatedWait: the peer is in a saturation episode -- started by a
	// too_many_connections refusal, not yet ended by a successful probe -- and within the
	// grace the observer allows (SaturationGrace from the first refusal). It stays set on
	// a tick whose probe timed out: the peer may still be alive and ahead. While set, a
	// lease-holding standby does not promote past this peer unless its fresh gossip shows
	// it is not ahead.
	SaturatedWait bool
	// RestoredAt is this peer's last successful restore, gossiped (#288). A peer that was
	// restored more recently than this node carries the cluster's intended history even though
	// a PITR restore leaves it BEHIND in LSN terms -- so it outranks on provenance, not
	// position. Compared as an opaque string identity, newest-wins by lexical order because it
	// is an RFC3339 timestamp.
	RestoredAt string
}

// MarkerState is the durable highwater marker (<fullname>-primary).
type MarkerState struct {
	Present   bool
	Malformed bool // #174: present but unparseable -> fail closed
	Timeline  pg.Timeline
	// Primary is the node the marker records as the last-known primary. Used to
	// decide that an empty-data lease holder which is NOT this primary must release
	// the lease so the data-bearing primary can acquire and serve (#186); "" when
	// the marker is absent or carries no primary.
	Primary string
	// LSN is the last write position the serving primary recorded on the marker (#273),
	// LSNOK false when none was recorded. The lag gate's reference: it survives the
	// primary's pod, unlike gossip, so it still says where the primary was after the
	// primary is gone. Written on every tick the holder serves read-write while the gate
	// is enabled (paused or not), so barring apiserver errors it trails the true position
	// by at most one reconcile interval -- the lag computed from it is a floor on the real
	// loss, never an overestimate. LSNMalformed is set when a value is present but does
	// not parse: the gate then REFUSES (fail closed), the stance every reader of the
	// marker takes on malformed data (#174), rather than measuring nothing. The marker is
	// a ConfigMap any namespace writer can edit, like the highwater beside it (#298): a
	// writer there can lower or clear the position and so waive the bound, exactly as they
	// can set the acceptance annotation or delete the marker outright -- the gate bounds
	// accidents, not an adversary who already holds write on the marker.
	LSN          pg.LSN
	LSNOK        bool
	LSNMalformed bool
}

// Observation is the full input to a decision.
type Observation struct {
	HoldLease bool
	Paused    bool // maintenance mode (Part H1): suspend automatic promote/demote/fence
	// MarkerUnreadable is set by the agent when the marker ConfigMap could not be read
	// at all AND no earlier read is available to carry forward (#298 review). Every
	// other field the marker feeds -- Paused, Marker.Present/Timeline, SwitchoverTarget
	// -- would otherwise arrive as its ZERO value, which is indistinguishable from
	// "not paused, no highwater recorded, no switchover pending": a single apiserver
	// hiccup would run a full automatic-failover tick against a cluster an operator had
	// deliberately paused, and disarm the #125 highwater guard while doing it. Every
	// other "could not look" in this agent fails closed; so does this one.
	MarkerUnreadable bool
	LeaderIdentity   string // current lease holder (for followers); "" if unknown
	Local            LocalState
	Peers            []PeerState
	Marker           MarkerState
	// MarkerName is the marker ConfigMap's name, so a refusal can print the exact kubectl
	// command to accept the loss (#273); "" falls back to the documented placeholder.
	MarkerName string
	// LocalNode is this pod's name, compared against Marker.Primary so an empty-data
	// lease holder can tell it is NOT the recorded primary and step aside (#186).
	LocalNode string
	// LocalStuck is set by the agent (a stateful, time-based signal) when a
	// previously-running local primary has been unreachable past the self-health
	// grace -- a frozen/wedged postmaster that Start cannot recover and the
	// reconcile-loop liveness probe won't catch. It drives self-health failover.
	LocalStuck bool
	// LocalSaturationExpired is set by the agent when the local node has been in a
	// saturation episode (refusing new connections with too_many_connections, possibly
	// interleaved with failed probes) for longer than the saturation grace. A lease holder
	// that is a standby uses it to release the Lease instead of waiting forever for a free
	// slot it needs before it can promote.
	LocalSaturationExpired bool
	// StandbyStalled is set by the agent (a stateful, time-based signal, like LocalStuck) when
	// this node has been a RUNNING standby with NO walreceiver for several consecutive ticks.
	//
	// It exists to catch a standby whose history diverged before the primary's fork point --
	// after a PITR restore, say -- which can never catch up by streaming: PostgreSQL logs
	// "new timeline N forked off current database system timeline M before current recovery
	// point" and then waits for WAL that will never arrive. Following it forever is the wrong
	// answer; it needs a rewind or re-clone.
	//
	// Not derivable from a newer-timeline peer alone. A standby legitimately sits on an older
	// timeline right after a failover and follows onto the new one BY STREAMING, so escalating
	// on the timeline gap by itself would re-clone a healthy standby on every failover. The
	// absent walreceiver is what separates "lagging, will converge" from "stalled, cannot".
	// The agent requires it to persist so a routine reconnect blip does not trip it.
	StandbyStalled bool
	// StandbyUnstartable is set by the agent (stateful, like StandbyStalled) when standby-state
	// data has been started repeatedly and each start failed with a recovery-specific error before
	// it had served for the agent's proof window.
	//
	// It catches a standby whose history diverged on the SAME timeline number: two nodes promoted
	// from one timeline at one LSN, so both wrote the same next timeline. Archive recovery then
	// restores the primary's copy of a segment, finds no checkpoint record where the local control
	// file points, and the startup process PANICs. Nothing else sees it: there is no newer-timeline
	// peer, StandbyStalled needs a running standby, and pg_rewind compares timelines and reports
	// nothing to rewind. Only a re-clone converges.
	StandbyUnstartable bool
	// UnstartableRecloneSpent: this volume was already re-cloned for StandbyUnstartable and the
	// node has not served since. A start that fails on a fresh clone has a cause a re-clone cannot
	// fix, and every re-clone is a full base backup (a failed one also leaves a .diverged.<ts> copy
	// on the PVC), so the re-clone runs once.
	UnstartableRecloneSpent bool
	// UnstartableRejoinTried: a rejoin already ran while StandbyUnstartable held, so a newer-
	// timeline peer no longer defers the re-clone (#404 review).
	UnstartableRejoinTried bool
	// LocalStandbyUnproven: this volume has no proof that its data is a standby of the cluster's
	// history: the agent records that proof only for a completed clone from the lease holder, and
	// drops it whenever the data is replaced, started read-only as primary-state data, rejoined or
	// rewound onto a non-holder, or promoted (#404 review). Serving and streaming never prove it.
	// An old primary's control file can read "in archive recovery" once such a start found its
	// checkpoint, so InRecovery alone does not tell it from a standby; RecloneLocal refuses it.
	// Unproven is the default, so a volume cloned or demoted by an earlier agent version is never
	// re-cloned automatically.
	LocalStandbyUnproven bool
	// LocalWALTimeline is the highest timeline named by a file in the local pg_wal (a .history
	// file or a segment), read only for a stopped standby the agent flags StandbyUnstartable. The
	// control file's checkpoint timeline lags a promotion until the post-promotion checkpoint
	// completes, but the promotion writes its .history file at once, so this is the floor of
	// what the data directory may hold.
	LocalWALTimeline pg.Timeline
	// PeersPending is set by the agent only during the cold-boot window (shortly
	// after agent start) while some peer is not yet SQL-reachable. The holder waits
	// rather than promoting/resuming, so the most-advanced election runs against
	// peers' TRUE positions (recovery-mode brings stopped primary-state peers up
	// read-only and observable) instead of a checkpoint estimate or an empty set.
	// It is false in steady state, so a real failover is never delayed.
	PeersPending bool
	// SwitchoverTarget is the pod an operator requested a controlled handoff to
	// (the pg-ha/switchover-target marker annotation, Part H2); "" when none. The
	// serving primary steps down for it only once the target is a caught-up,
	// same-timeline standby (switchoverTargetReady) -- otherwise it keeps serving.
	SwitchoverTarget string
	// HandoffToLocal: a controlled switchover's handoff stamp names this node and is still
	// fresh (#389), so every other member is parked out of the election. A lease-holding
	// standby that sees a peer with more WAL then waits rather than releasing: the peer
	// cannot take the lease until the stamp expires, so a release would only leave the
	// cluster without a primary for the rest of the window. After a graceful demote both
	// standbys end on the primary's shutdown checkpoint, so the gap is a measurement taken
	// mid-stream and closes on the next tick; a gap that does not close is honoured once the
	// stamp expires, by the ordinary hand-off below.
	HandoffToLocal bool
	// HandoffToOther: a fresh handoff stamp names another node (#389), so this node is out of
	// the election. A holder that is not serving -- one that won the lease before it read the
	// stamp (a long clone or rewind, a reused marker) -- releases it at once rather than
	// keeping it, whatever else it was about to do: the target cannot take a lease this node
	// holds, and nobody else may.
	HandoffToOther bool
	// SwitchoverStamped: the serving primary has stamped a fresh handoff for SwitchoverTarget
	// (#389). The catch-up check started the handoff; past it, a target that is a reachable
	// same-timeline standby keeps it going even when one sample shows it a few bytes behind
	// under write load. The graceful demote then flushes the rest before the lease is freed.
	SwitchoverStamped bool
	// LocalProcessAlive is process liveness of the agent's supervised postmaster
	// (alive, distinct from Local.Running which is SQL reachability). A postmaster
	// replaying WAL toward consistency is alive but not yet SQL-ready. The agent
	// must not act on a starting node's stale on-disk role (#181).
	LocalProcessAlive bool
	// Cascade enables cascading replication (#29): a standby may follow another
	// standby instead of the primary, to offload the primary's WAL senders. Default
	// false -> every standby follows the lease holder (byte-stable). Even when true,
	// cascadeFollowTarget only picks an upstream that is verifiably safe and otherwise
	// falls back to the leader, so a broken/missing/promoted upstream never strands a
	// standby (it re-homes on the next tick via the Follow target change).
	Cascade bool
	// CurrentUpstream is the node this standby currently follows (the agent's
	// followUpstream). cascadeFollowTarget is STICKY on it: when cascade is on and the
	// upstream we already follow still qualifies, keep it instead of re-homing to a
	// different node. Without this, a transient reachability flap of a CLOSER peer
	// oscillates the chosen upstream and re-runs `repmgr standby follow` every tick
	// (the #182 no-thrash invariant). "" before the first follow.
	CurrentUpstream string
	// MaxLagBytes is the RPO gate on AUTOMATIC promotion (#273; Patroni's
	// maximum_lag_on_failover): a lease-holding standby whose write position trails the
	// marker's recorded primary position by more than this many bytes refuses to promote
	// and releases the lease instead. 0 disables the gate. Without it the election
	// promotes the most-advanced REACHABLE standby whatever its distance from the lost
	// primary, so an asymmetric outage can accept unbounded data loss.
	MaxLagBytes uint64
	// AcceptLagTarget is the pod an operator named with the pg-ha/accept-failover-lag
	// annotation (#273): their explicit acceptance of the loss the gate would refuse. It
	// waives the gate for that node only, and only once that node is the holder the ranking
	// settled on -- the most-advanced reachable standby, which is also the node whose
	// refusal is being logged. Naming a further-behind node is ignored, and the refusal says
	// which node to name instead: letting it jump the ranking would discard even more WAL
	// than the gate refused, and hand-offs in both directions would livelock. "" when none.
	AcceptLagTarget string
	// NoFailover is the set of members tagged pg-ha/nofailover on the marker (#275;
	// Patroni's nofailover tag). Such a member is never promoted automatically: as a
	// lease-holding standby it releases instead, it is not ranked as a handoff target, and
	// it is not a switchover target. It does NOT stop a member that is already the primary
	// from serving, nor one whose on-disk data is primary-state from resuming it -- the
	// tag says "do not fail over ONTO this node", and resuming the role a node already
	// holds is not a failover. Moving the primary off a tagged node is a switchover. The
	// node the marker records as primary stays eligible even once it is read-only
	// (FailoverEligible).
	//
	// The cost is the one Patroni's tag carries: when a tagged member holds the most WAL,
	// the election promotes the most-advanced ELIGIBLE standby, and the tagged member's
	// extra WAL is discarded when it rewinds onto the new timeline. The lag gate
	// (MaxLagBytes) bounds that against the marker's recorded position exactly as it bounds
	// any other failover. nil == nobody tagged.
	NoFailover map[string]bool
	// NoLoadBalance is the set of members tagged pg-ha/noloadbalance (#275). Decide never
	// reads it: it is a routing input, carried here so the primary's role labeling sees
	// the same marker read as the decision it follows.
	NoLoadBalance map[string]bool
}

// FailoverEligible reports whether member name may be promoted automatically (#275): it is
// not tagged nofailover, or it is the primary the marker records. The exemption is what
// "resuming is not a failover" means once the node is no longer read-write: at a full-cluster
// restart a non-holder primary-state node is started READ-ONLY (StartRecovery) so the holder
// can rank it, and from then on it looks like any standby. Without the exemption the holder
// would skip it in the ranking and promote past the former primary, discarding the tail of
// WAL it never streamed -- the most valuable data in the cluster, lost to a tag meant to keep
// the node from being failed OVER TO. A malformed or absent marker grants no exemption.
func FailoverEligible(o Observation, name string) bool {
	if !o.NoFailover[name] {
		return true
	}
	return o.Marker.Present && !o.Marker.Malformed && o.Marker.Primary != "" && o.Marker.Primary == name
}

// NoFailoverReason is the fixed prefix of the Decision.Reason a nofailover-tagged lease
// holder releases with (#275).
const NoFailoverReason = "nofailover (#275)"

// LagGateReason is the fixed prefix of the Decision.Reason a lag-refused promotion
// carries, so the agent can count and alert on it without parsing prose.
const LagGateReason = "lag gate (#273)"

// Decide maps an Observation to the single action to take.
func Decide(o Observation) Decision {
	// Checked BEFORE Paused, because an unreadable marker is exactly the case in which
	// Paused cannot be trusted to be accurate (#298 review): both of them come out of the
	// same ConfigMap read.
	if o.MarkerUnreadable {
		return d(NoOp, "", "primary marker unreadable and no earlier read to fall back on; skipping this tick rather than acting on defaults (pause and the timeline highwater both live there)")
	}
	if o.Paused {
		return d(NoOp, "", "paused: automatic failover suspended (maintenance mode)")
	}
	// A holder parked by another member's handoff (#389) hands the lease on -- but only from a
	// state where releasing cannot leave a writer behind: a confirmed standby, or nothing
	// running at all. A postmaster that is up but not yet answering may still be coming up
	// read-write, which the release paths never touch (see ReleaseLease in the agent).
	// Not the recorded primary's own stopped primary-state data either: that is the handing-
	// off primary whose postmaster went down mid-settle, and it resumes (StartLocal) rather
	// than hand the lease to a target missing the WAL it never streamed.
	recordedPrimaryData := o.Local.HasData && !o.Local.InRecovery && o.Marker.Primary != "" && o.Marker.Primary == o.LocalNode
	if o.HoldLease && o.HandoffToOther && !o.LocalStuck && !recordedPrimaryData && (!o.LocalProcessAlive && !o.Local.Running || o.Local.Running && o.Local.InRecovery) {
		return d(ReleaseLease, "", "a switchover handoff names another member; this node is out of the election, so release the lease to the target (#389)")
	}

	// The agent's own postmaster is running but not yet accepting SQL connections:
	// the node is STARTING (e.g. a freshly-cloned standby replaying WAL to a
	// consistent point). Do not act on its on-disk role -- right after pg_basebackup
	// the control file still carries the source primary's "in production" state,
	// which would misread a starting standby as a stopped primary and trigger a
	// RejoinForward that kills its walreceiver mid-stream (#181). Wait for SQL to
	// confirm the role. A previously-ready node now frozen is caught by LocalStuck
	// below (self-health failover), so exclude that case.
	if o.LocalProcessAlive && !o.Local.Running && !o.LocalStuck {
		// A nofailover holder still starting as a standby (#275) will release the moment it is
		// ready anyway (the Running && InRecovery branch below); holding the lock through a
		// replay that can run for minutes only keeps an eligible peer from taking over.
		if o.HoldLease && o.Local.HasData && o.Local.InRecovery && !FailoverEligible(o, o.LocalNode) {
			return d(ReleaseLease, "", NoFailoverReason+": this starting standby is tagged pg-ha/nofailover on the marker, so it never promotes automatically; releasing the lease for an eligible peer")
		}
		if o.HoldLease && o.Local.HasData && o.Local.InRecovery && o.LocalSaturationExpired {
			return d(ReleaseLease, "", "lease holder is a standby that has refused new connections past the saturation grace; releasing the lease so a peer can take over")
		}
		if o.Local.Saturated {
			return d(Wait, "", "postgres is running but refusing new connections (max_connections exhausted); waiting for a free slot")
		}
		return d(Wait, "", "postgres is running but not yet accepting connections; waiting for it to reach a ready state")
	}

	newer := newestPrimaryAbove(o) // reachable live primary on a strictly newer timeline than local

	if o.HoldLease {
		switch {
		case !o.Local.HasData && !o.Local.Running:
			if p := anyReachablePrimary(o.Peers); p != nil {
				return d(BootstrapClone, p.Name, "hold lease but a live primary exists; clone, never initdb (avoids a divergent cluster)")
			}
			// Empty PGDATA while holding the lease and the marker names a DIFFERENT
			// node as primary: this node cannot serve (it has no data and must not
			// initdb over the marker), and holding the lease blocks the data-bearing
			// primary from acquiring and promoting -- the #186 rolling-restart deadlock
			// (an interrupted clone left this node empty while it held the lease).
			// Release so the recorded primary takes over; the step-down cooldown lets it
			// win before this node could re-contend. Only when the marker names a
			// different node -- if it is malformed, has no primary, or names THIS node
			// (its own data was lost), fall through to the #170 settle below.
			if o.Marker.Present && !o.Marker.Malformed && o.Marker.Primary != "" && o.Marker.Primary != o.LocalNode {
				return d(ReleaseLease, o.Marker.Primary, "empty data holding the lease, but the marker names a different primary; release so the data-bearing primary can acquire and serve (#186)")
			}
			if o.Marker.Present || o.Marker.Malformed {
				return d(Wait, "", "empty data with a marker present; settle before initdb (PVC-loss recreate, #170)")
			}
			return d(BootstrapInitdb, "", "empty data, lease holder, fresh install: initdb as primary")

		case o.Local.Running && o.Local.InRecovery:
			// First, before anything that could lead to Promote (#275). The agent stops
			// contending once it sees the tag, so this is reached only when the lock was won
			// before that -- the tag set while this node was already queued -- or the tag is
			// newer than the last tick. Release rather than Wait: holding the lock as a node
			// that will never promote blocks every eligible peer for as long as it is held.
			if !FailoverEligible(o, o.LocalNode) {
				return d(ReleaseLease, "", NoFailoverReason+": this standby is tagged pg-ha/nofailover on the marker, so it never promotes automatically; releasing the lease for an eligible peer")
			}
			if newer != nil {
				return d(RejoinForward, newer.Name, "standby holds lease but a peer is on a newer timeline; rejoin forward before promoting")
			}
			if bad, why := unsafeToServe(o); bad {
				return d(ReleaseLease, "", "refuse to promote: "+why)
			}
			if t, reachable := moreAdvancedPeer(o); t != "" {
				if reachable && o.HandoffToLocal {
					return d(Wait, "", "switchover handoff to this node: peer "+t+" reports more WAL, but it is parked until the handoff ends; wait for the positions to settle rather than leave the cluster without a primary (#389)")
				}
				if reachable {
					// A live peer is ahead and can take over: hand off (invariant 8).
					return d(ReleaseLease, t, "a reachable peer has more WAL on the same timeline; release so the most-advanced node promotes (invariant 8)")
				}
				// Gossip-only (unreachable) peer is "ahead": at cold boot it may be a
				// stopped primary-state peer that will become observable via recovery
				// mode, so wait for it. In steady state it is almost always the
				// just-dead primary whose annotation is still fresh -- a corpse that can
				// never reacquire, so handing off to it would only flap the lease and
				// delay failover. Do not hand off; fall through to promote. Safe only
				// because moreAdvancedPeer prefers a reachable ahead peer over the
				// gossip-only one (#298 review): this promote runs solely when local is
				// the most-advanced node that can actually serve.
				if o.PeersPending {
					return d(Wait, "", "cold boot: a gossip-only peer reports more WAL; wait for it to become observable before promoting (it may promote to a newer timeline)")
				}
			}
			if p := saturatedPeerBlockingPromote(o); p != "" {
				return d(Wait, "", "peer "+p+" is alive but refusing connections (max_connections exhausted), so its WAL position is unknown; wait before promoting past it")
			}
			if o.PeersPending {
				return d(Wait, "", "cold boot: waiting for peers to report their position before promoting (recovery-mode makes stopped primary-state peers observable)")
			}
			// RPO gate (#273), last before the promote: everything above has established that
			// this node is the most-advanced one that can serve; this asks whether even that is
			// close enough to where the primary was. Release rather than Wait, for the same
			// reason the empty-data branch releases (#186): holding the lease while refusing
			// would DemoteFence the former primary the moment it comes back read-write -- the
			// one node whose data this gate exists to keep -- whereas a free lease lets it
			// reacquire and resume through StartLocal/StayPrimary with nothing discarded.
			if blocked, why := lagExceedsFailoverLimit(o); blocked {
				return d(ReleaseLease, "", "refuse to promote: "+why)
			}
			// #297's "unregistered holder must not promote" gate stood here until #298's
			// review. It read repmgr.nodes to refuse promoting a node no survivor could
			// `repmgr standby follow`, a constraint of resolving a follow target by node_id
			// out of that table. Follows resolve by conninfo instead -- the lease holder's
			// identity plus the headless FQDN -- so a primary is followable the moment it
			// promotes, and no registration gates the promote branch.
			return d(Promote, "", "standby holds lease, caught up and most-advanced: promote")

		case o.Local.Running && !o.Local.InRecovery:
			if newer != nil {
				return d(RejoinForward, newer.Name, "primary holds lease but a peer is on a newer timeline (anomaly); demote and rejoin")
			}
			if bad, why := unsafeToServe(o); bad {
				return d(ReleaseLease, "", "primary must not serve: "+why)
			}
			// A nofailover target would release the lease the moment it won it (#275), leaving
			// the cluster without a primary: the request stays pending, and the reason names
			// the tag so it is not mistaken for lag.
			if o.SwitchoverTarget != "" && !FailoverEligible(o, o.SwitchoverTarget) {
				return d(StayPrimary, "", "primary holds lease; switchover to "+o.SwitchoverTarget+" requested but the target is tagged pg-ha/nofailover (#275), so it would never promote; remove the tag or cancel the request")
			}
			if t := switchoverTargetReady(o); t != "" {
				return d(Switchover, t, "controlled switchover: target "+t+" is a caught-up same-timeline standby; clear the request and step down so it promotes")
			}
			if o.SwitchoverTarget != "" {
				// Requested but not yet actionable: keep serving and surface why in the
				// audit trail (the target is lagging, unreachable, divergent, not a
				// standby, or names self/an unknown pod) so the stuck request is
				// diagnosable rather than a silent no-op.
				return d(StayPrimary, "", "primary holds lease; switchover to "+o.SwitchoverTarget+" requested but the target is not yet a caught-up, reachable, same-timeline standby")
			}
			return d(StayPrimary, "", "primary holds lease and is current")

		default: // has data, not running
			// A nofailover holder (#275) releases before starting or rejoining. Standby-state
			// data would hold the lock for the whole start only to release it once running;
			// primary-state data would StartLocal read-write, a promotion -- and pg_control
			// says "in production" on a fresh clone too (#181). Only the primary the marker
			// records resumes (FailoverEligible). As a non-holder it starts read-only or
			// rejoins next tick.
			if !FailoverEligible(o, o.LocalNode) {
				return d(ReleaseLease, "", NoFailoverReason+": this stopped node is tagged pg-ha/nofailover on the marker, so it never promotes automatically; releasing the lease for an eligible peer")
			}
			if newer != nil {
				return d(RejoinForward, newer.Name, "lease holder has data on an older timeline; rejoin forward before starting (never start stale data read-write)")
			}
			if !o.Local.InRecovery {
				// On-disk primary state: starting comes up read-write, so apply the
				// highwater guard first (#125/#171/#173/#174) -- never start stale data
				// read-write even as the lease holder.
				if bad, why := unsafeToServe(o); bad {
					return d(ReleaseLease, "", "stopped primary-state data must not start read-write: "+why)
				}
				// Self-health: a previously-running primary stuck unreachable past the
				// grace (frozen/wedged) cannot be recovered by Start. Fail over to a
				// standby if one exists; on a single node force-restart in place (no
				// peer to take over -- releasing would strand the only node).
				if o.LocalStuck {
					if len(o.Peers) == 0 {
						return d(RestartLocal, "", "single-node primary stuck unhealthy; force-restart postgres in place")
					}
					return d(ReleaseLease, "", "primary stuck unhealthy and standbys exist; release the lease for failover (self-health)")
				}
				// At cold boot, wait until peers are observable before resuming as
				// primary: a peer that promoted to a NEWER timeline may still be coming
				// up (recovery-mode), and `newer` only sees reachable peers. A primary
				// source is never behind its own same-timeline peers, so no LSN compare
				// is needed here once no newer-timeline peer exists.
				if o.PeersPending {
					return d(Wait, "", "cold boot: waiting for peers before resuming as primary (a newer-timeline peer may still be coming up)")
				}
			}
			return d(StartLocal, "", "lease holder, initialized but stopped: start (role per on-disk data)")
		}
	}

	// Non-holder.
	switch {
	case o.Local.Running && !o.Local.InRecovery:
		return d(DemoteFence, "", "read-write without the lease; demote now (soft fence)")

	case o.Local.Running && o.Local.InRecovery:
		if o.LeaderIdentity == "" {
			return d(Wait, "", "standby but no known leader; keep the current upstream")
		}
		// Cascading replication (#29): a standby may follow another standby to offload
		// the primary's WAL senders. cascadeFollowTarget returns the leader unless a
		// verifiably-safe upstream standby qualifies, so this is byte-identical to
		// following the lease holder when cascade is off or no safe upstream exists.
		// A stalled standby on an older timeline cannot converge by following (see
		// StandbyStalled): its history diverged before the newer timeline forked, so the WAL it
		// is waiting for does not exist. Rejoin instead -- pg_rewind if the histories allow,
		// re-clone otherwise. Both conditions are required: the timeline gap alone is the
		// ordinary post-failover case, and a missing walreceiver alone is a standby whose
		// upstream is merely down.
		if newer != nil && o.StandbyStalled {
			return d(RejoinForward, newer.Name, "standby stalled on an older timeline with no walreceiver; its history diverged before the newer timeline forked, so following can never converge -- rejoin")
		}
		if up := cascadeFollowTarget(o); up != o.LeaderIdentity {
			return d(Follow, up, "standby; cascade-follow upstream "+up+" (offload primary)")
		}
		return d(Follow, o.LeaderIdentity, "standby; follow the lease holder")

	case !o.Local.HasData && !o.Local.Running:
		if p := primaryNamed(o, o.LeaderIdentity); p != nil {
			return d(BootstrapClone, p.Name, "empty data; clone from the lease holder")
		}
		// Fall back to ANY reachable primary only when there is no leader at all (#298
		// review). While a leader exists but is not yet a reachable primary -- the standby
		// that just won the lease and has not promoted -- a read-write node that is NOT the
		// leader is the OLD primary, about to be DemoteFenced. Cloning from it latches it as
		// the upstream and creates this node's slot there, and the fence's Immediate stop then
		// kills the walsender mid-pg_basebackup: a torn multi-hour clone, or one that
		// completes and comes up streaming the old timeline from a node fenced seconds later.
		// The leader will be a reachable primary within a tick or two; waiting costs that and
		// nothing else.
		if o.LeaderIdentity == "" {
			if p := anyReachablePrimary(o.Peers); p != nil {
				return d(BootstrapClone, p.Name, "empty data, no leader known; clone from the live primary")
			}
		}
		return d(Wait, "", "empty data, no reachable primary to clone from yet; wait (never initdb as a non-holder)")

	default: // has data, not running
		// Ahead of the older-timeline rejoin (#404 review). Data that diverged on the same timeline
		// number can still read an OLDER checkpoint timeline than the leader (the control file
		// lags its own promotion), so it lands in RejoinForward; pg_rewind finds nothing to rewind,
		// succeeds, and the start PANICs again -- every tick, forever, since a successful rewind
		// also clears the rewind-failure escalation. Repeated failed starts are the evidence that
		// rejoining does not converge. Once the re-clone is spent, the older-timeline rejoin runs
		// as before.
		//
		// The lease holder only, for BootstrapClone's reason: a read-write node that is not the
		// leader is an old primary about to be fenced. And only when nothing local is ahead of
		// the leader (recloneKeepsNoNewerHistory), because a successful re-clone deletes the old
		// copy.
		//
		// Standby-state data only (#404 review). An old primary that diverged on the same
		// timeline also PANICs in its StartRecovery starts, but its WAL past the last checkpoint
		// can hold commits acknowledged to clients, which the checkpoint comparison cannot see,
		// and a successful re-clone deletes the only copy. Those starts are still counted, so
		// pg_ha_agent_standby_unstartable pages and an operator decides.
		//
		// A newer-timeline peer gets one rejoin first (#404 review): a standby past the new
		// timeline's fork point also fails its starts, and pg_rewind repairs that in seconds where
		// a re-clone costs a base backup and the one attempt. The rejoin keeps the count, so if it
		// does not converge the next unstartable verdict re-clones.
		if o.StandbyUnstartable && o.Local.InRecovery && !o.LocalStandbyUnproven && !o.UnstartableRecloneSpent && (newer == nil || o.UnstartableRejoinTried) {
			if p := primaryNamed(o, o.LeaderIdentity); p != nil && recloneKeepsNoNewerHistory(o, p) {
				return d(RecloneLocal, p.Name, "standby-state data keeps failing to start (diverged on the same timeline); re-clone from the lease holder (the old copy is kept only if the clone fails)")
			}
		}
		if newer != nil {
			return d(RejoinForward, newer.Name, "has data on an older timeline; rejoin forward, then follow")
		}
		if !o.Local.InRecovery {
			// On-disk primary state without the lease. Never start read-write -- it
			// would come up primary, then be fenced next tick (the flap). Rejoin a
			// same-timeline live primary as a standby if one exists (split-brain
			// recovery; pg_rewind/reclone handles the divergence).
			if p := sameTimelinePrimary(o); p != nil {
				return d(RejoinForward, p.Name, "stopped primary-state data without the lease; a same-timeline primary exists, rejoin it as a standby")
			}
			// Recovery mode is only for a genuine cold-boot election, signalled by
			// another node already holding the lease: come up READ-ONLY (standby.signal)
			// so the holder can rank our true position. With NO leader yet, the lease is
			// merely settling (acquisition is async) -- a fresh or sole primary that will
			// win it within a tick or two and then resume read-write through StartLocal.
			// Do NOT enter recovery mode then. The original reason was repmgr-specific (a
			// fresh master had no repmgr.nodes record, so it could never promote back out)
			// and died with the mechanism in #294; the branch survives on its own terms.
			// Bringing the node up READ-ONLY first buys nothing -- there is no holder to
			// rank it for -- and costs a stop/start cycle plus, on a single-node install,
			// a window in which the only node serves nothing at all. One Wait tick is free.
			if o.LeaderIdentity != "" {
				return d(StartRecovery, "", "stopped primary-state data, another node holds the lease; start read-only (recovery mode) so its true position is observable for the election")
			}
			return d(Wait, "", "stopped primary-state data, no leader yet; wait to acquire the lease (with no holder there is no election to be observable for, and starting read-only would only delay resuming read-write)")
		}
		if o.StandbyUnstartable && o.UnstartableRecloneSpent {
			return d(StartLocal, "", "standby-state data keeps failing to start and was already re-cloned once for it; starting again -- the cause is not the data directory, operator action needed")
		}
		return d(StartLocal, "", "standby-state data, stopped: start as a standby")
	}
}

// lagExceedsFailoverLimit reports whether the local standby trails the marker's recorded
// primary position by more than o.MaxLagBytes (#273), with the reason to log. It is
// deliberately narrow: it never blocks when the gate is off, when no position was recorded
// or the local one is unknown, or when the marker's timeline is not the local one. A
// standby BELOW the highwater is already refused by unsafeToServe. A standby ABOVE it is
// the one window the gate does not cover: a primary that promoted onto a new timeline and
// died before its highwater advance landed (the Promote branch's write can miss its fence
// budget; the next tick's catch-up needs the primary alive for one more interval) leaves a
// position measured on the previous history, which is not comparable to a standby that
// already followed onto the new one; the gate steps aside rather than compare across
// histories. A position that is present but does not parse REFUSES, like every other
// malformed marker field (#174). An explicit operator acceptance -- the
// pg-ha/accept-failover-lag annotation naming THIS node -- is the override the issue asks
// for: the operator has looked at the lag and accepted it, and automatic promotion is what
// the gate bounds, not a manual one.
func lagExceedsFailoverLimit(o Observation) (bool, string) {
	if o.MaxLagBytes == 0 || !o.Marker.Present || o.Marker.Malformed || !o.Local.LSNOK {
		return false, ""
	}
	if o.Marker.LSNMalformed && o.AcceptLagTarget != o.LocalNode {
		return true, fmt.Sprintf("%s: the primary's recorded position on the marker does not parse as a PostgreSQL LSN, so this standby's lag cannot be measured; refusing rather than promoting blind (fix or remove data.lsn on %s, or accept with `kubectl annotate configmap %s pg-ha/accept-failover-lag=%s`)",
			LagGateReason, markerName(o), markerName(o), o.LocalNode)
	}
	if !o.Marker.LSNOK {
		return false, ""
	}
	if !o.Local.TimelineOK || o.Marker.Timeline != o.Local.Timeline {
		return false, ""
	}
	ref, loc := o.Marker.LSN.Uint64(), o.Local.LSN.Uint64()
	if ref <= loc {
		return false, ""
	}
	lag := ref - loc
	if lag <= o.MaxLagBytes {
		return false, ""
	}
	if o.AcceptLagTarget == o.LocalNode {
		return false, ""
	}
	ignored := ""
	if o.AcceptLagTarget != "" {
		ignored = fmt.Sprintf("; pg-ha/accept-failover-lag names %q, but %s is the most-advanced reachable standby and the one that would promote, so the acceptance is ignored -- annotate %s instead", o.AcceptLagTarget, o.LocalNode, o.LocalNode)
	}
	return true, fmt.Sprintf("%s: this standby is %d bytes behind the primary's last recorded position %s (limit %d; set ha.agent.maximumLagOnFailover=0 to disable, or accept the loss with `kubectl annotate configmap %s pg-ha/accept-failover-lag=%s`%s)",
		LagGateReason, lag, o.Marker.LSN, o.MaxLagBytes, markerName(o), o.LocalNode, ignored)
}

// markerName is the marker ConfigMap's name for operator-facing text, or the documented
// placeholder when the observation does not carry one (tests, older callers).
func markerName(o Observation) string {
	if o.MarkerName != "" {
		return o.MarkerName
	}
	return "<fullname>-primary"
}

// sameTimelinePrimary returns a reachable live primary on exactly the local
// timeline, or nil. It is the rejoin target for a stopped primary-state non-holder
// (a strictly-newer primary is handled earlier by newestPrimaryAbove; a primary on
// a lower timeline is stale and must never be a rejoin source -- forward-only,
// invariant 5).
func sameTimelinePrimary(o Observation) *PeerState {
	if !o.Local.TimelineOK {
		return nil
	}
	for i := range o.Peers {
		p := &o.Peers[i]
		if p.Reachable && p.Role == pg.RolePrimary && p.TimelineOK && p.Timeline == o.Local.Timeline {
			return p
		}
	}
	return nil
}

// Cold-boot election (full-cluster restart, podManagementPolicy: Parallel).
// Leadership is granted arbitrarily by the Lease, so a less-advanced node can win.
// Two gates converge the cluster on the right primary WITHOUT two writers:
//   - cross-timeline: a winner below the marker highwater is unsafeToServe ->
//     ReleaseLease, which now actually releases the Lease (DCS.Release), so the
//     highest-timeline node (its timeline == the marker it wrote) wins the freed
//     Lease and serves. This is the C2 "lower-timeline pod boots first" case.
//   - same-timeline peers: a non-holder primary-state node is started READ-ONLY in
//     recovery mode (StartRecovery / standby.signal), so it replays its own WAL to
//     the TRUE end and reports an exact LSN over SQL -- no two-writer, no checkpoint
//     estimate. moreAdvancedPeer (holder-standby branch) then ranks it precisely and
//     a less-advanced standby winner releases for it. PeersPending makes the holder
//     wait through the cold-boot window until peers are SQL-reachable, so it does not
//     promote before those true positions are in. LSN gossip remains a secondary
//     signal for a transiently-unreachable peer (a checkpoint lower bound).
//   - a primary source is never behind its own same-timeline standbys, so a
//     primary-state holder resumes directly (StartLocal, crash recovery, no timeline
//     bump) once no NEWER-timeline peer exists -- no LSN compare needed.
//
// RESIDUAL (documented, cold-boot RPO only -- never a two-writer risk):
//   - Divergent SAME-timeline split-brain (two nodes were both primaries on one
//     timeline with forked WAL): recovery-mode brings the loser up as a read-only
//     standby (safe), but its divergent tail is discarded on rejoin. This is the
//     marker/fence's domain, not the LSN election's.
//   - A peer whose agent is also dead (never SQL-reachable, no fresh gossip) through
//     the whole cold-boot window: once PeersPending's grace elapses the holder
//     proceeds -- a double-fault, not the common cold boot.
//
// unsafeToServe ports the evaluate_lone_primary guard (#171/#173/#174): refuse to
// promote/serve when the marker is malformed, the local timeline is unreadable
// (even with no marker), the local timeline is below the highwater, or a different
// node shares the marker timeline (equal-timeline split-brain with no LSN to compare).
func unsafeToServe(o Observation) (bool, string) {
	if o.Marker.Malformed {
		return true, "marker malformed (#174)"
	}
	if !o.Local.TimelineOK {
		return true, "local timeline unreadable (#173)"
	}
	if o.Marker.Present {
		if o.Local.Timeline < o.Marker.Timeline {
			return true, "timeline below recorded highwater (#125)"
		}
		if o.Local.Timeline == o.Marker.Timeline {
			for _, p := range o.Peers {
				if p.Reachable && p.Role == pg.RolePrimary && p.TimelineOK && p.Timeline == o.Marker.Timeline {
					return true, "another node shares the marker timeline (#171 equal-timeline split-brain)"
				}
			}
		}
	}
	return false, ""
}

// newestPrimaryAbove returns the reachable live primary on the highest timeline
// strictly above the local timeline, or nil. Used for forward-only rejoin.
func newestPrimaryAbove(o Observation) *PeerState {
	if !o.Local.TimelineOK {
		return nil
	}
	var best *PeerState
	for i := range o.Peers {
		p := &o.Peers[i]
		if !p.Reachable || p.Role != pg.RolePrimary || !p.TimelineOK {
			continue
		}
		if p.Timeline <= o.Local.Timeline {
			continue
		}
		if best == nil || p.Timeline > best.Timeline {
			best = p
		}
	}
	return best
}

func anyReachablePrimary(peers []PeerState) *PeerState {
	for i := range peers {
		if peers[i].Reachable && peers[i].Role == pg.RolePrimary {
			return &peers[i]
		}
	}
	return nil
}

func primaryNamed(o Observation, name string) *PeerState {
	if name == "" {
		return nil
	}
	for i := range o.Peers {
		if o.Peers[i].Name == name && o.Peers[i].Reachable && o.Peers[i].Role == pg.RolePrimary {
			return &o.Peers[i]
		}
	}
	return nil
}

// restoredAfter reports whether restore identity a is strictly newer than b (#288). Both are
// RFC3339 timestamps or "", so lexical order is chronological and "" is oldest -- a node that
// was never restored is never newer than one that was.
func restoredAfter(a, b string) bool { return a != "" && a > b }

// recloneKeepsNoNewerHistory reports whether re-cloning the local data from leader p can only
// discard history the leader already supersedes (#404 review). Every position must be known,
// and none may be ahead of the leader:
//   - the control-file timeline and the highest timeline in local pg_wal are at or below the
//     leader's;
//   - on the leader's timeline, the local checkpoint LSN is at or below the leader's LSN. For
//     stopped data this is the pg_controldata checkpoint, not the end of local WAL, so it keeps
//     a node whose last CHECKPOINT is ahead but not one with only WAL past its checkpoint. That
//     WAL tail is not protected here: on the same timeline as the leader it is a diverged
//     history (#404 shape), which a rewind onto the leader would discard just the same;
//   - this volume was not restored more recently than the leader's (#288): a fresh PITR restore
//     is the history the operator asked for, whatever the positions say.
func recloneKeepsNoNewerHistory(o Observation, p *PeerState) bool {
	if !o.Local.TimelineOK || !p.TimelineOK || !o.Local.LSNOK || !p.LSNOK {
		return false
	}
	if o.Local.Timeline > p.Timeline || o.LocalWALTimeline > p.Timeline {
		return false
	}
	if o.Local.Timeline == p.Timeline && o.Local.LSN.Greater(p.LSN) {
		return false
	}
	return !restoredAfter(o.Local.RestoredAt, p.RestoredAt)
}

// moreAdvancedPeer returns the name of the peer strictly ahead of the local node
// (higher timeline, or same timeline + higher LSN), or "", and whether that peer is
// currently SQL-reachable. A reachable peer can actually take over (a real handoff
// target); an unreachable, gossip-only peer cannot -- it may be the just-dead
// primary whose annotation is still fresh, so handing the lease to it would never
// complete. The caller distinguishes the two (see the holder-standby branch).
//
// A gossip-only peer must therefore never MASK a reachable one (#298 review): with a
// reachable standby ahead of local and the just-dead primary's still-fresh annotation
// further ahead, a single-best ranking returned the corpse (reachable=false), the
// caller's steady-state branch fell through to a LOCAL promote, and the reachable
// standby's extra WAL was discarded on its rewind onto the new timeline -- invariant 8
// broken by the very ranking that exists to uphold it. The best reachable-ahead peer
// is tracked separately and preferred whenever the overall best cannot take over.
func moreAdvancedPeer(o Observation) (string, bool) {
	best := ""
	bestReachable := false
	// The incumbent best's TimelineOK/LSNOK travel WITH its position rather than
	// being hardcoded true at the comparison sites (#298 review): peerAhead admits a
	// peer whose timeline query failed transiently (TimelineOK false, LSN known), and
	// comparing later candidates against that peer's zero-valued timeline "as known"
	// let a timeline-known peer with LESS WAL displace it -- the holder then handed
	// the lease to the lower-WAL node (invariant 8 inverted).
	var bestTL pg.Timeline
	var bestTLok bool
	var bestLSN pg.LSN
	var bestLSNok bool
	bestRestoredAt := ""
	// Most advanced peer that is BOTH ahead of local and reachable (see above).
	bestReach := ""
	var bestReachTL pg.Timeline
	var bestReachTLok bool
	var bestReachLSN pg.LSN
	var bestReachLSNok bool
	for i := range o.Peers {
		p := &o.Peers[i]
		if !p.Reachable && !p.Gossip {
			continue // no known position for this peer
		}
		// A nofailover member never takes over (#275), so it is no handoff target however
		// far ahead it is: releasing for it would leave the lease to a node that releases
		// it straight back, and the cluster without a primary for as long as that cycles.
		// Its extra WAL is the documented cost of the tag, bounded by the lag gate. The
		// marker's recorded primary stays ranked (FailoverEligible).
		if !FailoverEligible(o, p.Name) {
			continue
		}
		// RESTORE AUTHORITY (#288), checked before position. A PITR restore intentionally
		// rewinds the cluster, so the restored node is BEHIND its un-restored peers -- and
		// ranking on LSN alone let a stale peer win the lease and promote its pre-restore data,
		// discarding the restored history. Observed live: after a restore the surviving standby
		// promoted, the restored primary followed IT, and the cluster churned to a third
		// timeline. A peer whose volume was restored more recently than this node's carries the
		// history the operator asked for, whatever the positions say.
		//
		// A comparison, deliberately, not a veto in unsafeToServe: a standby cloned FROM a
		// restored primary has its own record dropped by design, so a veto would bar it from
		// ever promoting again. Ranking cannot deadlock -- with no restore records anywhere it
		// is a no-op.
		//
		// Provenance authority requires REACHABILITY (#288 review). Letting a gossip-only
		// restored peer win suppresses the position ranking below and leaves the caller's
		// unreachable branch to fall through to a local promote -- so a lease-holding standby
		// promotes with LESS WAL than a live peer, breaking invariant 8 and losing the restore
		// too. An unreachable node cannot serve, so it gets no say in who does; when it comes
		// back it either is the primary or gets rewound/re-cloned (which drops its record).
		if p.Reachable && restoredAfter(p.RestoredAt, o.Local.RestoredAt) {
			if best == "" || restoredAfter(p.RestoredAt, bestRestoredAt) ||
				(p.RestoredAt == bestRestoredAt && ahead(p.Timeline, p.TimelineOK, p.LSN, p.LSNOK, bestTL, bestTLok, bestLSN, bestLSNok)) {
				best, bestReachable, bestTL, bestTLok, bestLSN, bestLSNok, bestRestoredAt = p.Name, p.Reachable, p.Timeline, p.TimelineOK, p.LSN, p.LSNOK, p.RestoredAt
			}
			continue
		}
		// A peer with an OLDER restore identity than ours never outranks us, however far ahead
		// its LSN: its data predates the restore this node carries.
		if restoredAfter(o.Local.RestoredAt, p.RestoredAt) {
			continue
		}
		// A provenance winner already stands, so a peer that merely leads on POSITION cannot
		// displace it -- on a 3-node cluster the restored peer and a stale-but-ahead peer are
		// both candidates, and without this the stale one wins the ranking and we are back to
		// promoting pre-restore data. It also makes the result independent of the order peers
		// happen to be iterated in.
		if bestRestoredAt != "" {
			continue
		}
		if !peerAhead(*p, o.Local) {
			continue
		}
		if best == "" || ahead(p.Timeline, p.TimelineOK, p.LSN, p.LSNOK, bestTL, bestTLok, bestLSN, bestLSNok) {
			best, bestReachable, bestTL, bestTLok, bestLSN, bestLSNok = p.Name, p.Reachable, p.Timeline, p.TimelineOK, p.LSN, p.LSNOK
		}
		if p.Reachable && (bestReach == "" || ahead(p.Timeline, p.TimelineOK, p.LSN, p.LSNOK, bestReachTL, bestReachTLok, bestReachLSN, bestReachLSNok)) {
			bestReach, bestReachTL, bestReachTLok, bestReachLSN, bestReachLSNok = p.Name, p.Timeline, p.TimelineOK, p.LSN, p.LSNOK
		}
	}
	// The overall best is gossip-only, but a reachable peer is also ahead of local:
	// hand off to the node that can actually serve rather than promoting under it.
	// (A provenance winner is reachable by construction and never reaches this.)
	if best != "" && !bestReachable && bestReach != "" {
		return bestReach, true
	}
	return best, bestReachable
}

// saturatedPeerBlockingPromote returns a peer that is alive but refusing connections, and
// may hold more WAL than local, while still inside its SaturatedWait grace; "" if none.
// Without this a saturated peer ranks as absent: an unreachable peer with no position is
// skipped by moreAdvancedPeer, so the holder could promote past a live standby that is
// ahead and discard its WAL on the rewind (invariant 8). Fresh gossip that shows the peer
// is NOT ahead settles the question. The wait is bounded because the saturated node's own
// agent is equally blind to it and cannot take over; past the grace the ordinary
// unreachable-peer logic applies.
func saturatedPeerBlockingPromote(o Observation) string {
	for i := range o.Peers {
		p := &o.Peers[i]
		if !p.SaturatedWait {
			continue
		}
		// Same as moreAdvancedPeer (#275): waiting for a node that will never take over
		// only delays the failover it would not have won.
		if !FailoverEligible(o, p.Name) {
			continue
		}
		// Only a KNOWN position settles it: gossip without an LSN (the saturated node's own
		// agent is often just as blind) is not evidence that the peer is behind.
		if p.Gossip && p.LSNOK && o.Local.LSNOK && !peerAhead(*p, o.Local) {
			continue
		}
		return p.Name
	}
	return ""
}

func peerAhead(p PeerState, l LocalState) bool {
	return ahead(p.Timeline, p.TimelineOK, p.LSN, p.LSNOK, l.Timeline, l.TimelineOK, l.LSN, l.LSNOK)
}

// ahead reports whether (aTL,aLSN) ranks strictly above (bTL,bLSN): timeline
// dominates, then LSN. Unknown timelines fall through to an LSN comparison.
func ahead(aTL pg.Timeline, aTLok bool, aLSN pg.LSN, aLSNok bool, bTL pg.Timeline, bTLok bool, bLSN pg.LSN, bLSNok bool) bool {
	if aTLok && bTLok {
		if aTL != bTL {
			return aTL > bTL
		}
	}
	if aLSNok && bLSNok {
		return aLSN.Greater(bLSN)
	}
	return false
}

// StampedHandoffLagSlack is how far behind a target may read once its handoff is stamped
// (#389): one WAL segment. Enough for the few bytes a busy primary is ahead between two
// samples, so the handoff does not stall under write load; not enough to cover a target
// whose walreceiver broke after the stamp, which the graceful demote's flush would miss.
const StampedHandoffLagSlack = 16 << 20

// switchoverTargetReady returns o.SwitchoverTarget when an operator has requested a
// controlled handoff (Part H2) AND that target is safe to promote: a DIFFERENT pod
// that is a reachable (SQL-confirmed, not gossip), same-timeline standby caught up
// to the serving primary's WAL position (its replay/receive LSN >= the local
// primary's LSN, invariant 8). Until then it returns "" and the primary keeps
// serving -- so the handoff never discards already-committed data. An empty/self/
// unreachable/divergent/lagging target all defer. (Self-target naturally defers:
// peers exclude self, so it is never found.)
func switchoverTargetReady(o Observation) string {
	t := o.SwitchoverTarget
	if t == "" || !o.Local.TimelineOK || !o.Local.LSNOK {
		return ""
	}
	for i := range o.Peers {
		p := &o.Peers[i]
		if p.Name != t {
			continue
		}
		if !p.Reachable || p.Role != pg.RoleStandby {
			return "" // must be a live, in-recovery standby (a confirmed position)
		}
		if !p.TimelineOK || p.Timeline != o.Local.Timeline {
			return "" // different timeline -> not a clean same-line handoff
		}
		if o.SwitchoverStamped && p.LSNOK && o.Local.LSNOK && o.Local.LSN.Uint64()-min(o.Local.LSN.Uint64(), p.LSN.Uint64()) <= StampedHandoffLagSlack {
			return t // stamped once caught up (#389); the demote flushes what streams after
		}
		if !p.LSNOK || o.Local.LSN.Greater(p.LSN) {
			return "" // target has not caught up to the primary's WAL position yet
		}
		return t
	}
	return "" // requested target is not among the observed peers
}

// cascadeFollowTarget returns the node this standby should follow. With cascade off
// (Observation.Cascade=false) or no safe upstream, it returns the lease holder
// (LeaderIdentity) -- byte-identical to following the primary. With cascade on it may
// return an intermediate standby so WAL-sender load spreads into a chain rooted at the
// primary, but ONLY one that is verifiably safe; the action layer re-homes when this
// target changes, so a failed/promoted/diverged upstream falls back to the leader on
// the next tick (it stops qualifying), never stranding the standby.
//
// Topology: a chain by pod ordinal toward the leader. A candidate qualifies when it is
// a reachable, same-timeline STANDBY whose ordinal distance to the leader is strictly
// less than this node's -- which guarantees an acyclic chain (distance strictly
// decreases toward the primary, so two nodes can never follow each other). Among
// qualifying candidates the one CLOSEST to this node (largest distance still below
// ours) is the immediate upstream, spreading senders across the chain rather than
// fanning every node onto the one nearest the primary.
func cascadeFollowTarget(o Observation) string {
	leader := o.LeaderIdentity
	if !o.Cascade || leader == "" {
		return leader
	}
	self := podOrdinal(o.LocalNode)
	lead := podOrdinal(leader)
	if self < 0 || lead < 0 {
		return leader // cannot reason about ordinals; follow the primary
	}
	selfDist := absInt(self - lead)
	if selfDist <= 1 {
		return leader // adjacent to the primary: nothing safe to interpose
	}
	// Stickiness (#29 thrash fix): if the upstream we already follow still qualifies,
	// keep it. A transient reachability flap of a CLOSER peer must not pull us off a
	// still-valid upstream and back again every tick (which would re-run `repmgr standby
	// follow` -- the #182 no-thrash invariant). We only re-home when the current upstream
	// stops qualifying (down/promoted/diverged), which is exactly when re-homing is needed.
	if o.CurrentUpstream != "" && o.CurrentUpstream != leader && o.CurrentUpstream != o.LocalNode {
		for _, p := range o.Peers {
			if p.Name == o.CurrentUpstream && cascadeQualifies(o, p, selfDist, lead) {
				return o.CurrentUpstream
			}
		}
	}
	best := ""
	bestDist := -1
	for _, p := range o.Peers {
		if p.Name == o.LocalNode || p.Name == leader {
			continue
		}
		if !cascadeQualifies(o, p, selfDist, lead) {
			continue
		}
		dist := absInt(podOrdinal(p.Name) - lead)
		// the closest qualifying node to this one (immediate upstream -> a chain, not a
		// fan-in onto the node nearest the primary).
		if dist > bestDist {
			best = p.Name
			bestDist = dist
		}
	}
	if best == "" {
		return leader
	}
	return best
}

// cascadeQualifies reports whether peer p is a safe cascade upstream for the local node:
// a live (SQL-reachable, not gossip-only), same-timeline STANDBY -- never a primary or a
// divergent line, which would risk stranding or a divergent chain -- whose ordinal
// distance to the leader is strictly less than the local node's (so the chain is acyclic:
// distance strictly decreases toward the primary, two nodes can never follow each other).
func cascadeQualifies(o Observation, p PeerState, selfDist, lead int) bool {
	if !p.Reachable || p.Gossip || p.Role != pg.RoleStandby {
		return false
	}
	if !p.TimelineOK || !o.Local.TimelineOK || p.Timeline != o.Local.Timeline {
		return false
	}
	po := podOrdinal(p.Name)
	if po < 0 {
		return false
	}
	return absInt(po-lead) < selfDist
}

// podOrdinal extracts the StatefulSet ordinal from a pod name (<base>-<ordinal>),
// returning -1 if absent or unparseable. A thin adapter over the one parser the codebase
// has (#298 review): the -1 sentinel is local to this file, where the ordinal is arithmetic
// (promote distance) rather than a branch, but the PARSING is shared -- two parsers meant
// the same name could be an ordinal to the slot-reclaim code and unparseable here.
func podOrdinal(pod string) int {
	return podname.OrdinalOr(pod, -1)
}

func absInt(x int) int {
	if x < 0 {
		return -x
	}
	return x
}
