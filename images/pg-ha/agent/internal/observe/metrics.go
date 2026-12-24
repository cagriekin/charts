// Package observe is the agent's observability: Prometheus metrics, a liveness
// endpoint that reflects reconcile-loop progress (not just process-up), and a
// structured decision audit trail. The HTTP surface is strictly read-only — no
// route can change role or release the lease (security review H4).
package observe

import (
	"fmt"
	"io"
	"net/http"
	"sync/atomic"
	"time"
)

// Metrics holds the agent's counters/gauges. All access is atomic so the metrics
// goroutine and the reconcile loop are race-free.
type Metrics struct {
	isLeader      atomic.Int64 // 0/1 gauge
	isPaused      atomic.Int64 // 0/1 gauge (maintenance mode, Part H1)
	renewFailures atomic.Int64
	promotions    atomic.Int64
	// promotionsRefusedLag counts refusals: lease acquisitions a standby ended by releasing
	// because its lag exceeded the #273 gate. A refusal releases the lease, so the next
	// chance to refuse is the next acquisition (after the step-down cooldown), not the next
	// tick; the counter climbs for as long as the episode lasts and stops when a candidate
	// within the limit promotes or the primary returns.
	promotionsRefusedLag atomic.Int64
	demotes              atomic.Int64
	fences               atomic.Int64
	reconcileErrors      atomic.Int64
	recoveryStarts       atomic.Int64 // recovery-mode (read-only WAL replay) entries
	lastBeatUnixNs       atomic.Int64 // last reconcile-loop heartbeat
	// markerTamper counts ticks on which the primary marker looked forged or corrupt
	// (#298 security review): an implausible/unparseable highwater freezes promotions
	// via unsafeToServe, so this makes a tamper-induced write outage alertable.
	markerTamper atomic.Int64
	// tlsInactive is 1 while the operator asked for server TLS and the RUNNING postmaster
	// reports `ssl = off` (#335). A gauge, not a counter: this is a CURRENT state an operator
	// must be paged on and see clear again, and its whole reason to exist is that the broken
	// state is otherwise silent -- the ConfigMap, the mounted Secret and the values file all
	// still say TLS is on.
	tlsInactive atomic.Int64
	// localSaturated is 1 while the local postgres refuses the agent's connections with
	// too_many_connections; peersSaturated counts peers doing the same. Gauges of CURRENT
	// state, aggregated rather than labelled per node for the reason SlotStats gives. A
	// saturated node is alive but unobservable to the agent: no self-health step-down runs
	// on it, and a lease-holding standby briefly waits before promoting past it.
	localSaturated atomic.Int64
	peersSaturated atomic.Int64
	// standbyUnstartable is 1 while starts in recovery keep failing on the data and nothing
	// automatic is converging the node (#404).
	standbyUnstartable atomic.Int64
	// unstartableCopiesKept counts the <PGDATA>.unstartable-* copies automatic re-clones left
	// beside PGDATA (#404): each one is a re-clone an operator has to review.
	unstartableCopiesKept atomic.Int64
	// Control API (#276). Counted here so the control plane is observable from the
	// SAME read-only surface Prometheus already scrapes -- a denied or failing control
	// call must be alertable without opening the control port to the scraper.
	controlRequests        atomic.Int64
	controlRejected        atomic.Int64
	controlIntents         atomic.Int64
	controlRestoreRequests atomic.Int64
	// Physical replication slots as the primary last observed them (#289). A neglected
	// slot fails silently in one of two ways and nothing else reports either: it holds WAL
	// back until the volume fills, or -- on chart defaults, where the image caps it with
	// max_slot_wal_keep_size = 4GB -- PostgreSQL invalidates it and the standby behind it
	// can only recover by a full re-clone. Hence a metric and an alert, not just a log line.
	// Zeroed on demotion (ClearSlots): only the primary observes slots.
	slotsTotal       atomic.Int64
	slotsInactive    atomic.Int64
	slotsInvalidated atomic.Int64
	// slotsRecycled counts invalidated replication slots the agent dropped and re-created so
	// a live standby's ordinal has a usable slot again (#298 review).
	//
	// A COUNTER is required here, not just the gauge above: the recycle happens in the same
	// tick that observes the invalidation, so slotsInvalidated is 1 for at most one scrape and
	// 0 thereafter -- PGHAReplicationSlotInvalidated's `for: 5m` can never elapse for exactly
	// the case it was written for. Recycling restores the SLOT; it does not restore the
	// STANDBY, which still needs a full re-clone, so the event has to leave a durable trace
	// that survives the gauge being cleared.
	slotsRecycled           atomic.Int64
	slotMaxRetainedWALBytes atomic.Int64
	// Replication topology as the primary last observed it (#288), derived from
	// pg_stat_replication -- which replaced repmgr.nodes as the topology source: a departed pod
	// is simply absent from the primary's connection list, so there is no stale row to strand
	// the way #139's ghost records did. Zeroed on demotion (ClearTopology): only the primary
	// observes this, and topologyTick has no standby equivalent, so a Follow retracts it.
	topologyStreaming    atomic.Int64
	topologyExpected     atomic.Int64
	topologyUnidentified atomic.Int64
	// In-place pod resize on a role change (#386), published only when postgresql/pgbackrest
	// standbyResources is set. Gauges of CURRENT state: sizedAsPrimary is 1 while this pod is
	// the primary and the kubelet has actuated the primary size on it; resizePending is 1 while
	// the size this pod's role calls for is not yet in effect (patch refused, Deferred, Infeasible or in
	// progress); resizeInfeasible is 1 while the kubelet reports the requested size cannot fit
	// the node at all. An Infeasible raise leaves a promoted primary serving at the standby
	// size, which nothing else surfaces -- hence the gauge an alert can key on. resizeMemoryHeld
	// is 1 while a standby runs the standby size except for its memory limits, which the kubelet
	// will not lower below the memory in use; that is a settled state, so resizePending is 0.
	sizedAsPrimary   atomic.Int64
	resizePending    atomic.Int64
	resizeInfeasible atomic.Int64
	resizeMemoryHeld atomic.Int64
	// readiness is the reconcile loop's last readiness verdict, served by /readyz (#395).
	// nil until the first tick has observed the local postmaster.
	readiness atomic.Pointer[readinessStamp]
	now       func() time.Time
}

// Readiness is whether this pod should receive client traffic, as the reconcile loop last
// judged it from its own connection to the local postmaster (#395). Reason is what /readyz
// answers with, so a NotReady pod says why in `kubectl describe pod`.
type Readiness struct {
	Ready  bool
	Reason string
}

type readinessStamp struct {
	Readiness
	at time.Time
}

// SlotStats is the aggregate slot picture the primary publishes each tick (#289).
//
// Aggregates, not per-slot labels: this metrics surface is hand-written Prometheus text
// with no per-series lifecycle, so a label per slot would leak a stale series every time
// a slot is dropped -- and the question worth alerting on ("is some slot holding back too
// much WAL?") is answered by the maximum. Per-slot identity stays in the agent's logs and
// in pg_replication_slots.
type SlotStats struct {
	Total    int64
	Inactive int64
	// Invalidated counts slots PostgreSQL has killed for exceeding max_slot_wal_keep_size
	// (wal_status = "lost"). It needs its own gauge because retained-WAL alerting is blind
	// to it: invalidation nulls restart_lsn, so MaxRetainedWALBytes collapses to zero at the
	// exact moment the slot dies. The image sets max_slot_wal_keep_size = 4GB at initdb, so
	// on chart defaults this -- not an unbounded disk-fill -- is where a neglected slot ends
	// up, and the standby behind it then needs a full re-clone.
	Invalidated         int64
	MaxRetainedWALBytes int64
}

// New returns Metrics with the heartbeat primed so the agent is live at startup.
func New() *Metrics {
	m := &Metrics{now: time.Now}
	m.Beat()
	return m
}

func b2i(b bool) int64 {
	if b {
		return 1
	}
	return 0
}

func (m *Metrics) SetLeader(v bool) { m.isLeader.Store(b2i(v)) }
func (m *Metrics) SetPaused(v bool) { m.isPaused.Store(b2i(v)) }

// SetTLSInactive publishes whether requested server TLS is actually absent (#335).
func (m *Metrics) SetTLSInactive(v bool)          { m.tlsInactive.Store(b2i(v)) }
func (m *Metrics) SetLocalSaturated(v bool)       { m.localSaturated.Store(b2i(v)) }
func (m *Metrics) SetStandbyUnstartable(v bool)   { m.standbyUnstartable.Store(b2i(v)) }
func (m *Metrics) SetUnstartableCopiesKept(n int) { m.unstartableCopiesKept.Store(int64(n)) }
func (m *Metrics) SetPeersSaturated(n int)        { m.peersSaturated.Store(int64(n)) }
func (m *Metrics) IncRenewFailure()               { m.renewFailures.Add(1) }
func (m *Metrics) IncPromotion()                  { m.promotions.Add(1) }
func (m *Metrics) IncPromotionRefusedLag()        { m.promotionsRefusedLag.Add(1) }
func (m *Metrics) IncDemote()                     { m.demotes.Add(1) }
func (m *Metrics) IncFence()                      { m.fences.Add(1) }
func (m *Metrics) IncReconcileError()             { m.reconcileErrors.Add(1) }
func (m *Metrics) IncRecoveryStart()              { m.recoveryStarts.Add(1) }
func (m *Metrics) IncMarkerTamper()               { m.markerTamper.Add(1) }
func (m *Metrics) IncSlotRecycled()               { m.slotsRecycled.Add(1) }

// Control-API counters. IncControlRequest counts every authenticated request,
// IncControlRejected every one refused by authn/authz, IncControlIntent every
// node-local operation handed to the reconcile loop, and IncControlRestoreRequest
// every accepted restore trigger (the one verb worth alerting on by itself).
func (m *Metrics) IncControlRequest()        { m.controlRequests.Add(1) }
func (m *Metrics) IncControlRejected()       { m.controlRejected.Add(1) }
func (m *Metrics) IncControlIntent()         { m.controlIntents.Add(1) }
func (m *Metrics) IncControlRestoreRequest() { m.controlRestoreRequests.Add(1) }

// TopologyStats is the primary's view of its streaming standbys (#288).
//
// Expected comes from the live pod set read from the Kubernetes API, not from the expected
// node count: a pod the StatefulSet has not created yet cannot be streaming, and counting it
// would report a shortfall on every scale-up until the clone finished (#289, #373).
type TopologyStats struct {
	// Streaming is how many replicas the primary sees in state 'streaming'.
	Streaming int64
	// Expected is how many peers ought to be streaming (live pods, excluding this one).
	Expected int64
	// Unidentified counts streaming replicas that resolved to no pod at all -- neither by
	// application_name nor by slot name. A non-zero value means the topology view is
	// incomplete, so alerting on Streaming vs Expected alone would be misleading.
	Unidentified int64
}

// SetTopology publishes the primary's replication topology (#288).
func (m *Metrics) SetTopology(t TopologyStats) {
	m.topologyStreaming.Store(t.Streaming)
	m.topologyExpected.Store(t.Expected)
	m.topologyUnidentified.Store(t.Unidentified)
}

// ClearTopology zeroes the topology gauges, for the same reason ClearSlots exists: only the
// primary observes them, and a demoted pod still exporting its last view would latch any
// alert that aggregates with max() across the release.
func (m *Metrics) ClearTopology() { m.SetTopology(TopologyStats{}) }

// SetSlots publishes the primary's observed physical replication slots (#289).
func (m *Metrics) SetSlots(s SlotStats) {
	m.slotsTotal.Store(s.Total)
	m.slotsInactive.Store(s.Inactive)
	m.slotsInvalidated.Store(s.Invalidated)
	m.slotMaxRetainedWALBytes.Store(s.MaxRetainedWALBytes)
}

// ClearSlots zeroes the slot gauges (#289). Only the primary observes slots, so a node that
// stops being primary must retract what it published rather than leave it standing: the slot
// alerts aggregate with max() across the release, so one demoted pod still exporting the
// figures it saw while primary would latch those alerts on for the rest of its process
// lifetime and keep paging after the condition moved or was resolved.
func (m *Metrics) ClearSlots() { m.SetSlots(SlotStats{}) }

// ResizeStats is this pod's in-place resize state (#386).
type ResizeStats struct {
	SizedAsPrimary bool
	Pending        bool
	Infeasible     bool
	MemoryHeld     bool
}

// SetResize publishes this pod's in-place resize state (#386).
func (m *Metrics) SetResize(r ResizeStats) {
	m.sizedAsPrimary.Store(b2i(r.SizedAsPrimary))
	m.resizePending.Store(b2i(r.Pending))
	m.resizeInfeasible.Store(b2i(r.Infeasible))
	m.resizeMemoryHeld.Store(b2i(r.MemoryHeld))
}

// SetReadiness records this tick's readiness verdict (#395).
func (m *Metrics) SetReadiness(r Readiness) {
	m.readiness.Store(&readinessStamp{Readiness: r, at: m.now()})
}

// TouchReadiness re-stamps the current verdict without re-deciding it (#395 review). The
// reconcile loop calls it only while it waits on a call that leaves the local postmaster as
// the verdict found it (an ALTER ROLE queued on a lock, a standby restartpoint): the loop is
// progressing, so the verdict must not age out and take a serving pod out of the Services.
// Calls that promote or replace the postmaster (clone, rewind, promote, initdb) first replace
// the verdict with an explicit NotReady, so a touch there keeps that one fresh instead.
func (m *Metrics) TouchReadiness() {
	if s := m.readiness.Load(); s != nil {
		m.readiness.Store(&readinessStamp{Readiness: s.Readiness, at: m.now()})
	}
}

// CurrentReadiness returns the last verdict while it is younger than maxAge, and NotReady
// otherwise (#395). The verdict is cached state, so without the bound a wedged reconcile loop
// would keep answering with the last good verdict forever -- a primary that has since stopped
// serving would stay in the client-facing Services. maxAge is the /healthz staleness bound:
// the loop publishes a verdict every tick, so the two go stale together.
func (m *Metrics) CurrentReadiness(maxAge time.Duration) Readiness {
	s := m.readiness.Load()
	if s == nil {
		return Readiness{Reason: "no readiness verdict yet: the reconcile loop has not observed the local postmaster"}
	}
	if age := m.now().Sub(s.at); age >= maxAge {
		return Readiness{Reason: fmt.Sprintf("stale: the last readiness verdict is %s old (bound %s); the reconcile loop has not progressed", age.Round(time.Second), maxAge)}
	}
	return s.Readiness
}

// Beat records that the reconcile loop ran; call it each tick.
func (m *Metrics) Beat() { m.lastBeatUnixNs.Store(m.now().UnixNano()) }

// Alive reports whether the reconcile loop has beaten within maxAge. This is what
// the liveness probe checks: a deadlocked agent (HTTP still up, loop wedged) is
// reported NOT alive so the kubelet restarts it.
func (m *Metrics) Alive(maxAge time.Duration) bool {
	last := time.Unix(0, m.lastBeatUnixNs.Load())
	return m.now().Sub(last) < maxAge
}

// Handler returns the read-only HTTP surface: /metrics (Prometheus text),
// /healthz (reconcile-loop liveness), /readyz (the reconcile loop's readiness verdict, #395).
// maxAge bounds both: a heartbeat or a verdict older than it fails its probe.
func (m *Metrics) Handler(maxAge time.Duration) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/metrics", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "text/plain; version=0.0.4")
		m.write(w)
	})
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) {
		if m.Alive(maxAge) {
			w.WriteHeader(http.StatusOK)
			io.WriteString(w, "ok")
			return
		}
		w.WriteHeader(http.StatusServiceUnavailable)
		io.WriteString(w, "stale: reconcile loop has not progressed")
	})
	mux.HandleFunc("/readyz", func(w http.ResponseWriter, _ *http.Request) {
		r := m.CurrentReadiness(maxAge)
		if r.Ready {
			w.WriteHeader(http.StatusOK)
			io.WriteString(w, "ok: "+r.Reason)
			return
		}
		w.WriteHeader(http.StatusServiceUnavailable)
		io.WriteString(w, r.Reason)
	})
	return mux
}

func (m *Metrics) write(w io.Writer) {
	type metric struct {
		name, help, typ string
		val             int64
	}
	for _, x := range []metric{
		{"pg_ha_agent_is_leader", "Whether this agent currently holds the Lease.", "gauge", m.isLeader.Load()},
		{"pg_ha_agent_is_paused", "Whether maintenance mode is active (automatic failover suspended).", "gauge", m.isPaused.Load()},
		{"pg_ha_agent_renew_failures_total", "Lease renew failures.", "counter", m.renewFailures.Load()},
		{"pg_ha_agent_promotions_total", "Promotions performed.", "counter", m.promotions.Load()},
		{"pg_ha_agent_promotions_refused_lag_total", "Automatic promotions refused because the lease-holding standby's lag behind the primary's last recorded position exceeded ha.agent.maximumLagOnFailover (#273): one per lease acquisition that ended in a release. While this climbs the cluster has no primary.", "counter", m.promotionsRefusedLag.Load()},
		{"pg_ha_agent_demotes_total", "Demotions performed.", "counter", m.demotes.Load()},
		{"pg_ha_agent_fences_total", "Soft fences performed.", "counter", m.fences.Load()},
		{"pg_ha_agent_reconcile_errors_total", "Reconcile-loop errors.", "counter", m.reconcileErrors.Load()},
		{"pg_ha_agent_recovery_starts_total", "Recovery-mode (read-only WAL replay) starts at cold boot.", "counter", m.recoveryStarts.Load()},
		{"pg_ha_agent_marker_tamper_suspected_total", "Ticks on which the primary marker looked forged or corrupt (implausible/unparseable highwater); a non-zero rate means automatic promotion may be frozen.", "counter", m.markerTamper.Load()},
		{"pg_ha_agent_tls_inactive", "1 while postgresql.tls.enabled is set and the running postmaster reports `ssl = off` -- clients are being served in plaintext. Always 0 when TLS was never requested.", "gauge", m.tlsInactive.Load()},
		{"pg_ha_agent_local_saturated", "1 while the local postgres refuses the agent's connections with too_many_connections (max_connections exhausted). The node is alive but the agent cannot observe it; self-health step-down is suppressed for up to ha.agent.saturationGrace from the start of the episode.", "gauge", m.localSaturated.Load()},
		{"pg_ha_agent_standby_unstartable", "1 while this node's starts in recovery keep failing on its data (a recovery PANIC) and no automatic re-clone (#404) is running: a copy kept by an earlier re-clone still beside PGDATA, no reachable lease holder, a re-clone that failed, or the agent is paused. It drops to 0 while the node serves or the automatic re-clone runs; a clone retried after a failed re-clone keeps it at 1. The agent keeps retrying the start; operator action is needed.", "gauge", m.standbyUnstartable.Load()},
		{"pg_ha_agent_unstartable_copies_kept", "Copies an automatic re-clone (#404) moved aside to <PGDATA>.unstartable-* and kept on this node's volume. Each is data the node held before it was re-cloned from the lease holder; review it (it can hold WAL the leader never had) and remove it to free the space and re-arm the automatic re-clone. -1 when the copies could not be listed.", "gauge", m.unstartableCopiesKept.Load()},
		{"pg_ha_agent_peers_saturated", "Peers currently refusing this agent's connections with too_many_connections (max_connections exhausted).", "gauge", m.peersSaturated.Load()},
		{"pg_ha_agent_control_requests_total", "Authenticated control-API requests.", "counter", m.controlRequests.Load()},
		{"pg_ha_agent_control_rejected_total", "Control-API requests refused by authentication or authorization.", "counter", m.controlRejected.Load()},
		{"pg_ha_agent_control_intents_total", "Node-local control-API operations handed to the reconcile loop.", "counter", m.controlIntents.Load()},
		{"pg_ha_agent_control_restore_requests_total", "Restores triggered through the control API.", "counter", m.controlRestoreRequests.Load()},
		{"pg_ha_agent_replicas_streaming", "Replicas this primary sees in pg_stat_replication state 'streaming'.", "gauge", m.topologyStreaming.Load()},
		{"pg_ha_agent_replicas_expected", "Peers that ought to be streaming, from the live pod set. Not measured (0) while cascadingReplication is on, where a cascaded child streams from a peer and never appears in this primary's pg_stat_replication.", "gauge", m.topologyExpected.Load()},
		{"pg_ha_agent_replicas_unidentified", "Streaming replicas that resolved to no pod (neither application_name nor slot name).", "gauge", m.topologyUnidentified.Load()},
		{"pg_ha_agent_replication_slots", "Physical replication slots on this primary.", "gauge", m.slotsTotal.Load()},
		{"pg_ha_agent_replication_slots_inactive", "Physical replication slots reserving WAL with no active consumer.", "gauge", m.slotsInactive.Load()},
		{"pg_ha_agent_replication_slots_invalidated", "Physical replication slots PostgreSQL invalidated for exceeding max_slot_wal_keep_size; the standby behind each needs a full re-clone.", "gauge", m.slotsInvalidated.Load()},
		{"pg_ha_agent_replication_slots_recycled_total", "Invalidated replication slots the agent dropped and re-created for a live standby. The slot is usable again; the standby behind it still needs a full re-clone.", "counter", m.slotsRecycled.Load()},
		{"pg_ha_agent_pod_sized_as_primary", "1 while this pod is the primary and the kubelet has actuated the primary size (postgresql/pgbackrest resources) on it (#386). Always 0 when standbyResources is unset.", "gauge", m.sizedAsPrimary.Load()},
		{"pg_ha_agent_pod_resize_pending", "1 while the size this pod's role calls for is not yet in effect: the resize was refused, Deferred, Infeasible or is still in progress (#386). 0 while a standby's memory limit is held (pg_ha_agent_pod_resize_memory_held).", "gauge", m.resizePending.Load()},
		{"pg_ha_agent_pod_resize_infeasible", "1 while the kubelet reports the size this pod's role calls for cannot fit its node (PodResizePending reason Infeasible). A primary in this state serves at the standby size (#386).", "gauge", m.resizeInfeasible.Load()},
		{"pg_ha_agent_pod_resize_memory_held", "1 while this standby runs the standby cpu and requests but keeps a higher memory limit, because the kubelet will not lower a limit below the memory in use (page cache included). The lower limit is tried again on a growing interval.", "gauge", m.resizeMemoryHeld.Load()},
		{"pg_ha_agent_replication_slot_max_retained_wal_bytes", "Largest WAL volume retained by any one physical replication slot.", "gauge", m.slotMaxRetainedWALBytes.Load()},
	} {
		fmt.Fprintf(w, "# HELP %s %s\n# TYPE %s %s\n%s %d\n", x.name, x.help, x.name, x.typ, x.name, x.val)
	}
}
