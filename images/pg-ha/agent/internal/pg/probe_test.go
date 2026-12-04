package pg

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgconn"
)

// execProber is a Prober whose SQL goes through ExecQuerier over e, so a fake Exec
// answers probes by inspecting the psql argument list.
func execProber(e Exec) *Prober {
	return &Prober{Exec: e, SQL: ExecQuerier{Exec: e, Timeout: time.Second}, Timeout: time.Second}
}

// fakeExec dispatches on a distinctive token in the SQL (the last arg) so each
// probe query can be stubbed independently.
type fakeExec struct {
	role      string // pg_is_in_recovery output ("t"/"f"/"")
	primary   string // pg_walfile_name(...)|pg_current_wal_lsn() output
	standby   string // GREATEST(receive, replay) output
	standbyTL string // StandbyTimeline GREATEST(checkpoint TL, min_recovery_end_timeline) output (decimal)
	sysID     string // pg_control_system() system_identifier output (decimal)
	walRcv    string // StreamingUpstream "sender_host|status" output
	err       error  // if set, every call fails (node unreachable)
}

func (f fakeExec) Run(_ context.Context, _ []string, _ string, args ...string) (string, error) {
	if f.err != nil {
		return "", f.err
	}
	sql := args[len(args)-1]
	switch {
	// StandbyTimeline reads GREATEST(checkpoint TL, min_recovery_end_timeline); match
	// it on the distinctive recovery field.
	case strings.Contains(sql, "min_recovery_end_timeline"):
		return f.standbyTL, nil
	case strings.Contains(sql, "sender_host"):
		return f.walRcv, nil
	case strings.Contains(sql, "pg_is_in_recovery"):
		return f.role, nil
	case strings.Contains(sql, "pg_control_system"):
		return f.sysID, nil
	case strings.Contains(sql, "pg_control_checkpoint"):
		return f.standbyTL, nil
	case strings.Contains(sql, "pg_last_wal_receive_lsn"):
		return f.standby, nil
	case strings.Contains(sql, "pg_walfile_name"):
		return f.primary, nil
	}
	return "", nil
}

func proberWith(f fakeExec) *Prober { return execProber(f) }

func TestProbePrimary(t *testing.T) {
	p := proberWith(fakeExec{role: "f", primary: "0000000A|16/B374D848"})
	ns := p.Probe(context.Background(), ConnInfo{Host: "pod-0"})
	if !ns.Reachable || ns.Role != RolePrimary {
		t.Fatalf("got reachable=%v role=%v", ns.Reachable, ns.Role)
	}
	if !ns.TimelineOK || ns.Timeline != 10 {
		t.Errorf("timeline = (%d, ok=%v), want 10", ns.Timeline, ns.TimelineOK)
	}
	if !ns.LSNOK || ns.WriteLSN.Hi != 0x16 || ns.WriteLSN.Lo != 0xB374D848 {
		t.Errorf("writeLSN = (%+v, ok=%v)", ns.WriteLSN, ns.LSNOK)
	}
}

func TestProbeStandby(t *testing.T) {
	p := proberWith(fakeExec{role: "t", standby: "16/B374D840", standbyTL: "7"})
	ns := p.Probe(context.Background(), ConnInfo{Host: "pod-1"})
	if !ns.Reachable || ns.Role != RoleStandby {
		t.Fatalf("got reachable=%v role=%v", ns.Reachable, ns.Role)
	}
	// A running standby MUST report its timeline (control-file, decimal), else
	// unsafeToServe would refuse to ever promote it and failover would livelock.
	if !ns.TimelineOK || ns.Timeline != 7 {
		t.Errorf("standby timeline = (%d, ok=%v), want 7", ns.Timeline, ns.TimelineOK)
	}
	if !ns.LSNOK || ns.WriteLSN.Hi != 0x16 || ns.WriteLSN.Lo != 0xB374D840 {
		t.Errorf("receive LSN = (%+v, ok=%v)", ns.WriteLSN, ns.LSNOK)
	}
}

// A standby whose control-file timeline is unreadable must report TimelineOK=false
// (so the highwater guard fails closed), not a bogus 0.
func TestProbeStandbyTimelineUnreadable(t *testing.T) {
	p := proberWith(fakeExec{role: "t", standby: "16/B374D840", standbyTL: ""})
	ns := p.Probe(context.Background(), ConnInfo{Host: "pod-1"})
	if ns.TimelineOK {
		t.Errorf("unreadable standby timeline must be TimelineOK=false, got %d", ns.Timeline)
	}
}

// sqlCaptureExec records the last SQL it was asked to run and returns a fixed result.
type sqlCaptureExec struct {
	lastSQL string
	ret     string
}

func (e *sqlCaptureExec) Run(_ context.Context, _ []string, _ string, args ...string) (string, error) {
	e.lastSQL = args[len(args)-1]
	return e.ret, nil
}

// StandbyTimeline must GREATEST all THREE timeline sources.
//
// The two control-file sources persist after the upstream dies -- pg_stat_wal_receiver's row
// vanishes the instant the walreceiver disconnects, i.e. exactly at the failover moment when
// promotion is decided -- so neither may be dropped, or the #125 highwater guard rejects a
// caught-up standby after a pg_rewind rejoin (#178).
//
// But they are not sufficient either, which the first live KinD run of this code disproved
// (2026-08-31): on a demoted node streaming the new timeline after a switchover, BOTH read the
// OLD timeline until a restartpoint, i.e. for up to checkpoint_timeout. received_tli is the
// third input for that, and it is safe in a GREATEST precisely because a max can only raise the
// answer -- when the row is gone the term COALESCEs to 0 and the persistent sources decide.
//
// This test pins all three plus the COALESCE on the transient one: dropping any source
// reintroduces one of the two failures, and dropping the COALESCE makes the whole expression
// NULL on a node with no walreceiver -- which is every primary.
func TestStandbyTimelineGreatestsAllThreeSources(t *testing.T) {
	e := &sqlCaptureExec{ret: "2"}
	p := execProber(e)
	tl, ok, err := p.StandbyTimeline(context.Background(), ConnInfo{Host: "x"})
	if err != nil || !ok || tl != 2 {
		t.Fatalf("got tl=%d ok=%v err=%v, want 2", tl, ok, err)
	}
	for _, needle := range []string{
		"GREATEST",
		"pg_control_checkpoint",
		"min_recovery_end_timeline",
		"received_tli",
		// The transient source must be COALESCEd, or a primary (no walreceiver row) yields NULL
		// and TimelineOK goes false for every primary in the cluster.
		"COALESCE((SELECT received_tli FROM pg_stat_wal_receiver), 0)",
	} {
		if !strings.Contains(e.lastSQL, needle) {
			t.Errorf("StandbyTimeline query missing %q: %s", needle, e.lastSQL)
		}
	}
}

func TestProbeUnreachable(t *testing.T) {
	p := proberWith(fakeExec{err: errors.New("connection refused")})
	ns := p.Probe(context.Background(), ConnInfo{Host: "pod-2"})
	if ns.Reachable || ns.Role != RoleUnknown || ns.LSNOK || ns.TimelineOK {
		t.Errorf("unreachable node must be zero-valued: %+v", ns)
	}
}

func TestProbeUnexpectedRoleOutput(t *testing.T) {
	// A reachable node returning garbage for the role is not classifiable and must
	// be treated as unreachable, never as a primary.
	p := proberWith(fakeExec{role: "ERROR: something"})
	ns := p.Probe(context.Background(), ConnInfo{Host: "pod-3"})
	if ns.Reachable || ns.Role == RolePrimary {
		t.Errorf("unparseable role must not classify as reachable/primary: %+v", ns)
	}
}

func TestStreamingUpstream(t *testing.T) {
	t.Run("streaming reports host + true", func(t *testing.T) {
		p := proberWith(fakeExec{walRcv: "pg-0.h|streaming"})
		host, streaming, err := p.StreamingUpstream(context.Background(), ConnInfo{Host: "x"})
		if err != nil || !streaming || host != "pg-0.h" {
			t.Fatalf("got (host=%q streaming=%v err=%v), want pg-0.h/true/nil", host, streaming, err)
		}
	})
	t.Run("no walreceiver row -> not streaming", func(t *testing.T) {
		p := proberWith(fakeExec{walRcv: ""})
		host, streaming, err := p.StreamingUpstream(context.Background(), ConnInfo{Host: "x"})
		if err != nil || streaming || host != "" {
			t.Fatalf("got (host=%q streaming=%v err=%v), want empty/false/nil", host, streaming, err)
		}
	})
	t.Run("connecting (not yet streaming) -> false", func(t *testing.T) {
		p := proberWith(fakeExec{walRcv: "pg-0.h|connecting"})
		_, streaming, err := p.StreamingUpstream(context.Background(), ConnInfo{Host: "x"})
		if err != nil || streaming {
			t.Fatalf("a non-streaming status must report false, got streaming=%v err=%v", streaming, err)
		}
	})
	t.Run("unreachable -> err", func(t *testing.T) {
		p := proberWith(fakeExec{err: errors.New("connection refused")})
		if _, _, err := p.StreamingUpstream(context.Background(), ConnInfo{Host: "x"}); err == nil {
			t.Fatal("an unreachable node must return an error")
		}
	})
}

func TestSystemIdentifier(t *testing.T) {
	p := proberWith(fakeExec{sysID: "7395000000000000001"})
	id, ok, err := p.SystemIdentifier(context.Background(), ConnInfo{Host: "pod-1"})
	if err != nil || !ok || id != 7395000000000000001 {
		t.Fatalf("got (id=%d ok=%v err=%v), want 7395000000000000001", id, ok, err)
	}
}

func TestSystemIdentifierUnreachable(t *testing.T) {
	p := proberWith(fakeExec{err: errors.New("connection refused")})
	if _, ok, err := p.SystemIdentifier(context.Background(), ConnInfo{Host: "x"}); ok || err == nil {
		t.Errorf("unreachable peer must return ok=false + err, got ok=%v err=%v", ok, err)
	}
}

// pg_control_system() exposes system_identifier as int8, so a cluster whose identifier has
// the high bit set (any initdb from 2038-01-19 on -- initdb builds it from tv_sec << 32)
// renders NEGATIVE over SQL while pg_controldata prints the same bits unsigned. ParseUint
// rejected that, ok came back false for every peer, and assertSameCluster -- fail-open on
// !ok -- stopped enforcing invariant 9 altogether (#298 review).
func TestSystemIdentifierAcceptsTheSignedRenderingOfAHighBitID(t *testing.T) {
	// -6874000000000000000 as int8 is the same 64 bits pg_controldata prints as
	// 11572744073709551616.
	const signed = "-6874000000000000000"
	const want = uint64(18446744073709551615 - 6874000000000000000 + 1)
	p := proberWith(fakeExec{sysID: signed})
	id, ok, err := p.SystemIdentifier(context.Background(), ConnInfo{Host: "pod-1"})
	if err != nil || !ok {
		t.Fatalf("a negative (high-bit) system_identifier must parse: ok=%v err=%v", ok, err)
	}
	if id != want {
		t.Errorf("id = %d, want %d (the unsigned reinterpretation pg_controldata prints)", id, want)
	}
}

// ...and the mirror image, which the ParseUint->ParseInt switch alone would have broken
// (#298 review): the SAME high-bit identifier rendered UNSIGNED -- what pg_controldata prints,
// and what any future unsigned-typed exposure would print -- must parse too. Fail either half of
// the 64-bit range and ok comes back false, which assertSameCluster treats as "no opinion" and
// waves through: invariant 9 stops refusing a misrouted pod from a different cluster.
func TestSystemIdentifierAcceptsTheUnsignedRenderingOfAHighBitID(t *testing.T) {
	const unsigned = "11572744073709551616" // > MaxInt64, the same bits as -6874000000000000000
	const want = uint64(11572744073709551616)
	p := proberWith(fakeExec{sysID: unsigned})
	id, ok, err := p.SystemIdentifier(context.Background(), ConnInfo{Host: "pod-1"})
	if err != nil || !ok {
		t.Fatalf("an unsigned high-bit system_identifier must parse: ok=%v err=%v", ok, err)
	}
	if id != want {
		t.Errorf("id = %d, want %d", id, want)
	}
	// Both renderings must land on the same 64 bits, or a peer and the local node disagree
	// about being the same cluster depending only on which side reported the value.
	ps := proberWith(fakeExec{sysID: "-6874000000000000000"})
	signedID, _, _ := ps.SystemIdentifier(context.Background(), ConnInfo{Host: "pod-1"})
	if signedID != id {
		t.Errorf("the signed and unsigned renderings must agree: %d != %d", signedID, id)
	}
}

func TestSystemIdentifierUnparseable(t *testing.T) {
	p := proberWith(fakeExec{sysID: "not-a-number"})
	if _, ok, err := p.SystemIdentifier(context.Background(), ConnInfo{Host: "x"}); ok || err != nil {
		t.Errorf("unparseable id must return ok=false, nil err, got ok=%v err=%v", ok, err)
	}
}

// slotExec records the SQL it is asked to run and replies with a canned result, so the
// slot helpers can be asserted on BOTH the statement they build and the value they parse.
type slotExec struct {
	out  string
	err  error
	sqls []string
}

func (s *slotExec) Run(_ context.Context, _ []string, _ string, args ...string) (string, error) {
	s.sqls = append(s.sqls, args[len(args)-1])
	return s.out, s.err
}

// The three states verified against real PostgreSQL 18, in the order the query returns
// them: a slot created ahead of its standby (wal_status NULL -> "", restart_lsn NULL),
// a healthy reserving one, and one PostgreSQL invalidated for exceeding
// max_slot_wal_keep_size (wal_status "lost", restart_lsn back to NULL -- which is why
// its retained-bytes figure reads 0 and cannot be alerted on).
func TestPhysicalSlotsParsesNameActiveRetainedWALAndWALStatus(t *testing.T) {
	ex := &slotExec{out: "pg_ha_slot_1|f|0||f\npg_ha_slot_2|t|16777216|reserved|t\npg_ha_slot_3|f|0|lost|f"}
	p := execProber(ex)
	got, err := p.PhysicalSlots(context.Background(), ConnInfo{})
	if err != nil {
		t.Fatalf("PhysicalSlots: %v", err)
	}
	want := []SlotState{
		{Name: "pg_ha_slot_1", Active: false, RetainedWALBytes: 0, WALStatus: "", Reserving: false},
		{Name: "pg_ha_slot_2", Active: true, RetainedWALBytes: 16777216, WALStatus: "reserved", Reserving: true},
		{Name: "pg_ha_slot_3", Active: false, RetainedWALBytes: 0, WALStatus: "lost", Reserving: false},
	}
	if got[2].Invalidated() != true || got[1].Invalidated() != false {
		t.Errorf("Invalidated() misreads wal_status: %+v", got)
	}
	if len(got) != len(want) {
		t.Fatalf("got %d slots, want %d: %+v", len(got), len(want), got)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Errorf("slot %d: got %+v, want %+v", i, got[i], want[i])
		}
	}
}

// The listing has to work on a STANDBY too, since a demoted primary reclaims the slots it
// minted while it was primary. pg_current_wal_lsn() is primary-only and raises "recovery is
// in progress" on a standby (verified against PostgreSQL 18), which returned an EMPTY
// listing there and made those leftovers invisible.
func TestPhysicalSlotsQueryWorksOnAStandby(t *testing.T) {
	ex := &slotExec{}
	p := execProber(ex)
	if _, err := p.PhysicalSlots(context.Background(), ConnInfo{}); err != nil {
		t.Fatalf("PhysicalSlots: %v", err)
	}
	sql := ex.sqls[0]
	if !strings.Contains(sql, "pg_is_in_recovery()") {
		t.Errorf("query does not branch on recovery, so it errors out on a standby: %s", sql)
	}
	if !strings.Contains(sql, "pg_last_wal_receive_lsn()") {
		t.Errorf("query has no standby reference LSN: %s", sql)
	}
}

// Logical slots belong to the operator's subscriptions; the agent must never enumerate
// them as candidates for its own reconcile.
func TestPhysicalSlotsQueryExcludesLogicalSlots(t *testing.T) {
	ex := &slotExec{}
	p := execProber(ex)
	if _, err := p.PhysicalSlots(context.Background(), ConnInfo{}); err != nil {
		t.Fatalf("PhysicalSlots: %v", err)
	}
	if !strings.Contains(ex.sqls[0], "slot_type = 'physical'") {
		t.Errorf("query does not filter to physical slots: %s", ex.sqls[0])
	}
}

// A NULL restart_lsn (freshly created slot, no WAL reserved yet) must read as 0 rather
// than erroring the whole listing -- otherwise one new slot hides every other slot's
// retained WAL.
func TestPhysicalSlotsEmptyOutputIsNoSlotsNotAnError(t *testing.T) {
	p := execProber(&slotExec{out: ""})
	got, err := p.PhysicalSlots(context.Background(), ConnInfo{})
	if err != nil {
		t.Fatalf("PhysicalSlots: %v", err)
	}
	if len(got) != 0 {
		t.Errorf("got %+v, want no slots", got)
	}
}

// A malformed row is an error, not a silent skip: silently dropping a row would hide an
// orphaned slot that is filling the disk.
func TestPhysicalSlotsMalformedRowIsAnError(t *testing.T) {
	p := execProber(&slotExec{out: "pg_ha_slot_1|t"})
	if _, err := p.PhysicalSlots(context.Background(), ConnInfo{}); err == nil {
		t.Fatal("want an error for a 2-field row, got nil")
	}
}

func TestPhysicalSlotsUnparseableRetainedWALIsAnError(t *testing.T) {
	p := execProber(&slotExec{out: "pg_ha_slot_1|t|notanumber"})
	if _, err := p.PhysicalSlots(context.Background(), ConnInfo{}); err == nil {
		t.Fatal("want an error for a non-numeric retained-WAL value, got nil")
	}
}

// The create must be idempotent in SQL so a per-tick reconcile does not log a duplicate
// -name failure forever once the slot exists.
func TestCreatePhysicalSlotIsIdempotentInSQL(t *testing.T) {
	ex := &slotExec{}
	p := execProber(ex)
	if err := p.CreatePhysicalSlot(context.Background(), ConnInfo{}, "pg_ha_slot_1"); err != nil {
		t.Fatalf("CreatePhysicalSlot: %v", err)
	}
	sql := ex.sqls[0]
	if !strings.Contains(sql, "pg_create_physical_replication_slot('pg_ha_slot_1')") {
		t.Errorf("does not create the named slot: %s", sql)
	}
	if !strings.Contains(sql, "WHERE NOT EXISTS") {
		t.Errorf("create is not guarded against an existing slot: %s", sql)
	}
}

// An INVALIDATED slot (wal_status = 'lost') satisfies the existence guard but can never be
// acquired again, so accepting it wedged the standby behind it forever: Follow wrote
// primary_slot_name at a dead slot and the ReclonePreserving escalation handed the same name
// to pg_basebackup --slot after renaming PGDATA aside (#298 review). Recycle it instead.
func TestCreatePhysicalSlotRecyclesAnInvalidatedSlot(t *testing.T) {
	ex := &slotExec{}
	p := execProber(ex)
	if err := p.CreatePhysicalSlot(context.Background(), ConnInfo{}, "pg_ha_slot_1"); err != nil {
		t.Fatalf("CreatePhysicalSlot: %v", err)
	}
	sql := ex.sqls[0]
	if !strings.Contains(sql, "wal_status = 'lost'") {
		t.Errorf("an invalidated slot is not detected: %s", sql)
	}
	if !strings.Contains(sql, "pg_drop_replication_slot('pg_ha_slot_1')") {
		t.Errorf("an invalidated slot is not dropped before the create: %s", sql)
	}
	// The drop must never be able to take a slot something is streaming through.
	if !strings.Contains(sql, "wal_status = 'lost' AND NOT active") {
		t.Errorf("the invalidated-slot drop is not guarded on NOT active: %s", sql)
	}
}

// "never drop an active slot" must be enforced by the statement itself: a read-then-drop
// in Go would let a standby reattach in the window between the two.
func TestDropPhysicalSlotRefusesActiveSlotsInSQL(t *testing.T) {
	ex := &slotExec{out: ""}
	p := execProber(ex)
	if _, err := p.DropPhysicalSlotIfInactive(context.Background(), ConnInfo{}, "pg_ha_slot_9"); err != nil {
		t.Fatalf("DropPhysicalSlotIfInactive: %v", err)
	}
	sql := ex.sqls[0]
	if !strings.Contains(sql, "NOT active") {
		t.Errorf("drop is not guarded on inactivity: %s", sql)
	}
	if !strings.Contains(sql, "slot_type = 'physical'") {
		t.Errorf("drop is not restricted to physical slots: %s", sql)
	}
}

// The statement must PROJECT the slot name, not the drop function's own result.
// pg_drop_replication_slot returns void, so `SELECT pg_drop_replication_slot(slot_name)
// FROM ...` prints an empty line for an affected row under psql -tA -- byte-identical to
// the zero-row case (verified against PostgreSQL 18). Under that shape the drop still
// happens but is reported as dropped=false, so the reclaim is never logged and the only
// observable record of it disappears. This pins the shape that actually reports it.
func TestDropPhysicalSlotProjectsTheSlotNameNotTheVoidResult(t *testing.T) {
	ex := &slotExec{out: ""}
	p := execProber(ex)
	if _, err := p.DropPhysicalSlotIfInactive(context.Background(), ConnInfo{}, "pg_ha_slot_9"); err != nil {
		t.Fatalf("DropPhysicalSlotIfInactive: %v", err)
	}
	sql := ex.sqls[0]
	if strings.Contains(sql, "SELECT pg_drop_replication_slot(") {
		t.Errorf("drop projects the void function result, so an affected row is indistinguishable from none: %s", sql)
	}
	if !strings.Contains(sql, "SELECT v.slot_name") {
		t.Errorf("drop does not project the slot name, so it cannot report what it reclaimed: %s", sql)
	}
}

// An empty result means the slot was already gone or is active -- both are "nothing was
// dropped", not an error the caller should warn about every tick.
func TestDropPhysicalSlotReportsWhetherARowWasAffected(t *testing.T) {
	p := execProber(&slotExec{out: ""})
	dropped, err := p.DropPhysicalSlotIfInactive(context.Background(), ConnInfo{}, "pg_ha_slot_9")
	if err != nil || dropped {
		t.Errorf("empty result: got dropped=%v err=%v, want false/nil", dropped, err)
	}
	p = execProber(&slotExec{out: "pg_ha_slot_9"})
	dropped, err = p.DropPhysicalSlotIfInactive(context.Background(), ConnInfo{}, "pg_ha_slot_9")
	if err != nil || !dropped {
		t.Errorf("non-empty result: got dropped=%v err=%v, want true/nil", dropped, err)
	}
}

func TestDropPhysicalSlotPropagatesQueryErrors(t *testing.T) {
	p := execProber(&slotExec{err: errors.New("boom")})
	if _, err := p.DropPhysicalSlotIfInactive(context.Background(), ConnInfo{}, "pg_ha_slot_9"); err == nil {
		t.Fatal("want the query error propagated, got nil")
	}
}

// Slot names are interpolated into SQL, so anything outside PostgreSQL's own accepted
// character class must be refused before it reaches the statement.
func TestSlotNameValidationRejectsInjectionAndAcceptsRealNames(t *testing.T) {
	bad := []string{
		"",
		"pg_ha_slot_1'; DROP TABLE x; --",
		"pg_ha_slot_1;",
		"PG_HA_SLOT_1", // upper case: PostgreSQL would reject it too
		"pg-ha-slot-1",
		"pg ha slot 1",
		strings.Repeat("a", 64),
	}
	for _, n := range bad {
		if err := validSlotName(n); err == nil {
			t.Errorf("validSlotName(%q) = nil, want an error", n)
		}
	}
	for _, n := range []string{"pg_ha_slot_0", "pg_ha_slot_12", "repmgr_slot_1001", strings.Repeat("a", 63)} {
		if err := validSlotName(n); err != nil {
			t.Errorf("validSlotName(%q) = %v, want nil", n, err)
		}
	}
}

// The guard must run BEFORE the SQL is built, so a rejected name never reaches psql.
func TestSlotHelpersRejectBadNamesWithoutQuerying(t *testing.T) {
	ex := &slotExec{}
	p := execProber(ex)
	if err := p.CreatePhysicalSlot(context.Background(), ConnInfo{}, "bad; name"); err == nil {
		t.Error("CreatePhysicalSlot accepted an invalid name")
	}
	if _, err := p.DropPhysicalSlotIfInactive(context.Background(), ConnInfo{}, "bad; name"); err == nil {
		t.Error("DropPhysicalSlotIfInactive accepted an invalid name")
	}
	if len(ex.sqls) != 0 {
		t.Errorf("an invalid name reached psql: %v", ex.sqls)
	}
}

// A create that loses a create/create race means the slot now EXISTS, which is the
// caller's goal -- so it must be reported as success, not failure. The WHERE NOT EXISTS
// guard is NOT atomic (verified against PostgreSQL 18: 40 of 40 concurrent pairs raced),
// and there are two legitimate independent creators (a cloning standby and the primary's
// own reconcile), so this path is genuinely reachable at bootstrap.
func TestCreatePhysicalSlotToleratesLosingACreateRace(t *testing.T) {
	q := errQuerier{err: &pgconn.PgError{Severity: "ERROR", Code: "42710", Message: `replication slot "pg_ha_slot_1" already exists`}}
	p := &Prober{SQL: q, Timeout: time.Second}
	if err := p.CreatePhysicalSlot(context.Background(), ConnInfo{}, "pg_ha_slot_1"); err != nil {
		t.Errorf("a lost create race must be success (the slot exists), got %v", err)
	}
}

// errQuerier fails every query with err, the way ConnCache surfaces a server error.
type errQuerier struct{ err error }

func (q errQuerier) QueryText(context.Context, ConnInfo, QueryKind, string) (string, error) {
	return "", q.err
}

// #298 review, round 2: a NON-PHYSICAL slot squatting on the name must SURFACE, and the
// statement therefore has to raise a message of its own. Scoping the WHERE NOT EXISTS guard
// to slot_type='physical' alone was a no-op: the create then runs and PostgreSQL's error is
// the very `replication slot "..." already exists` that IsDuplicateSlot treats as success,
// so the collision was swallowed exactly as before -- reconcileSlots logged a create that
// did nothing on every tick while the standby pointed at that ordinal could not stream.
func TestCreatePhysicalSlotSurfacesANonPhysicalSquatter(t *testing.T) {
	ex := &slotExec{}
	p := execProber(ex)
	if err := p.CreatePhysicalSlot(context.Background(), ConnInfo{}, "pg_ha_slot_1"); err != nil {
		t.Fatalf("CreatePhysicalSlot: %v", err)
	}
	sql := ex.sqls[0]
	if !strings.Contains(sql, "slot_type <> 'physical'") || !strings.Contains(sql, "RAISE EXCEPTION") {
		t.Errorf("the statement does not raise on a non-physical slot of the same name: %s", sql)
	}
	// The raised message must not carry the phrase IsDuplicateSlot swallows, or the guard
	// would be silently undone again.
	if strings.Contains(sql, "already exists") {
		t.Errorf("the raised message must avoid the duplicate-slot phrase: %s", sql)
	}
	raised := &pgconn.PgError{Severity: "ERROR", Code: "P0001", Message: "replication slot pg_ha_slot_1 is not a physical slot, so it cannot be used for streaming replication: drop it or free the name"}
	p = &Prober{SQL: errQuerier{err: raised}, Timeout: time.Second}
	if err := p.CreatePhysicalSlot(context.Background(), ConnInfo{}, "pg_ha_slot_1"); err == nil {
		t.Error("a non-physical slot on this name was reported as a successful create")
	}
}

// It must NOT swallow an unrelated failure -- a connection error or a permission denial
// has to surface, or a primary that cannot create slots at all would look healthy.
func TestCreatePhysicalSlotPropagatesUnrelatedErrors(t *testing.T) {
	for _, err := range []error{
		errors.New("dial tcp 10.0.0.1:5432: connect: connection refused"),
		context.DeadlineExceeded,
		&pgconn.PgError{Severity: "ERROR", Code: "42501", Message: "permission denied for function pg_create_physical_replication_slot"},
		&pgconn.PgError{Severity: "ERROR", Code: "53400", Message: "all replication slots are in use"},
	} {
		p := &Prober{SQL: errQuerier{err: err}, Timeout: time.Second}
		if got := p.CreatePhysicalSlot(context.Background(), ConnInfo{}, "pg_ha_slot_1"); got == nil {
			t.Errorf("error %q was swallowed; only a duplicate-slot race may be treated as success", err)
		}
	}
}

func TestIsDuplicateSlotIsNarrow(t *testing.T) {
	if IsDuplicateSlot(nil) {
		t.Error("a nil error is not a duplicate-slot outcome")
	}
	dup := &pgconn.PgError{Severity: "ERROR", Code: "42710", Message: `replication slot "x" already exists`}
	if !IsDuplicateSlot(dup) {
		t.Error("duplicate_object (42710) was not recognised")
	}
	if !IsDuplicateSlot(fmt.Errorf("create slot: %w", dup)) {
		t.Error("a wrapped duplicate_object was not recognised")
	}
	// The SQLSTATE decides, never the wording: an unrelated code with the slot phrase in
	// its text, or the phrase in a plain error, is not a lost race.
	for _, err := range []error{
		&pgconn.PgError{Severity: "ERROR", Code: "P0001", Message: `replication slot "x" already exists`},
		&pgconn.PgError{Severity: "ERROR", Code: "42P07", Message: `relation "foo" already exists`},
		errors.New(`ERROR:  replication slot "x" already exists`),
	} {
		if IsDuplicateSlot(err) {
			t.Errorf("IsDuplicateSlot(%v) = true, want false", err)
		}
	}
}

// The production Exec must surface the command's stderr in its error, because psql puts
// every diagnostic there and exec.ExitError.Error() renders only "exit status N". Without
// this, the mechanism layer's duplicate-slot check had nothing to match on and a lost
// create/create race -- the documented, reproducible one -- surfaced as a warning
// instead of a no-op. Runs
// against the real OSExec, since a fake that returns the text as stdout is exactly what
// hid the gap.
func TestOSExecSurfacesStderrSoDiagnosticsAreInspectable(t *testing.T) {
	const msg = `ERROR:  replication slot "pg_ha_slot_1" already exists`
	out, err := OSExec{}.Run(context.Background(), nil, "sh", "-c", "echo '"+msg+"' >&2; exit 1")
	if err == nil {
		t.Fatal("want a non-nil error for a non-zero exit")
	}
	if out != "" {
		t.Errorf("stderr leaked into stdout, which callers parse as query output: %q", out)
	}
	if !strings.Contains(err.Error(), "already exists") {
		t.Errorf("error message drops the stderr diagnostic: %q", err.Error())
	}
}

// #308: synchronized_standby_slots reconciliation reads this.
// Pins the specific regression an earlier revision had: filtering on `active` meant a
// standby restart, a rolling upgrade, or a brief network blip (walsender momentarily
// detached) emptied synchronized_standby_slots. This must query existence only.
func TestPhysicalSlotsQueryHasNoActiveFilter(t *testing.T) {
	ex := &spySlotExec{}
	p := execProber(ex)
	if _, err := p.PhysicalSlots(context.Background(), ConnInfo{Host: "x"}); err != nil {
		t.Fatalf("err = %v", err)
	}
	if len(ex.calls) != 1 {
		t.Fatalf("calls = %v, want exactly 1", ex.calls)
	}
	// #289 SELECTS the active column (the slot gauges report it); what must never come back
	// is a WHERE that FILTERS on it -- that is the blip regression this pins.
	where := ex.calls[0][strings.Index(ex.calls[0], "WHERE"):]
	if strings.Contains(where, "active") {
		t.Errorf("query must not filter on active (that reintroduces the blip regression): %q", ex.calls[0])
	}
	if !strings.Contains(ex.calls[0], "slot_type = 'physical'") {
		t.Errorf("query must still scope to physical slots: %q", ex.calls[0])
	}
}

type spySlotExec struct {
	calls    []string
	alterErr error
}

func (s *spySlotExec) Run(_ context.Context, _ []string, _ string, args ...string) (string, error) {
	sql := args[len(args)-1]
	s.calls = append(s.calls, sql)
	if s.alterErr != nil && strings.Contains(sql, "ALTER SYSTEM") {
		return "", s.alterErr
	}
	return "", nil
}

func TestSetSynchronizedStandbySlotsIssuesTwoSeparateStatements(t *testing.T) {
	ex := &spySlotExec{}
	p := execProber(ex)
	if err := p.SetSynchronizedStandbySlots(context.Background(), ConnInfo{Host: "x"}, []string{"repmgr_slot_1001", "repmgr_slot_1002"}); err != nil {
		t.Fatalf("err = %v", err)
	}
	if len(ex.calls) != 2 {
		t.Fatalf("calls = %v, want exactly 2 separate statements", ex.calls)
	}
	if !strings.Contains(ex.calls[0], "ALTER SYSTEM SET synchronized_standby_slots = 'repmgr_slot_1001,repmgr_slot_1002'") {
		t.Errorf("first call = %q", ex.calls[0])
	}
	if !strings.Contains(ex.calls[1], "pg_reload_conf") {
		t.Errorf("second call = %q, want the reload", ex.calls[1])
	}
}

func TestSetSynchronizedStandbySlotsEmptyListIsAValidValue(t *testing.T) {
	// No active standbys is a legitimate steady state (e.g. a lone primary), not an
	// error -- synchronized_standby_slots = '' means "no slots required".
	ex := &spySlotExec{}
	p := execProber(ex)
	if err := p.SetSynchronizedStandbySlots(context.Background(), ConnInfo{Host: "x"}, nil); err != nil {
		t.Fatalf("err = %v", err)
	}
	if !strings.Contains(ex.calls[0], "synchronized_standby_slots = ''") {
		t.Errorf("first call = %q, want an empty value, not omitted or erroring", ex.calls[0])
	}
}

func TestSetSynchronizedStandbySlotsSkipsReloadOnAlterFailure(t *testing.T) {
	ex := &spySlotExec{alterErr: errors.New("permission denied")}
	p := execProber(ex)
	err := p.SetSynchronizedStandbySlots(context.Background(), ConnInfo{Host: "x"}, []string{"repmgr_slot_1001"})
	if err == nil {
		t.Fatal("expected an error")
	}
	if len(ex.calls) != 1 {
		t.Fatalf("calls = %v, want the reload skipped after ALTER SYSTEM fails", ex.calls)
	}
}

// #308: validation is enforced HERE, not left to the caller -- slots is interpolated
// directly into the ALTER SYSTEM statement text, so a future second call site cannot
// bypass the check by omission.
func TestSetSynchronizedStandbySlotsRefusesUnexpectedSlotName(t *testing.T) {
	ex := &spySlotExec{}
	p := execProber(ex)
	err := p.SetSynchronizedStandbySlots(context.Background(), ConnInfo{Host: "x"}, []string{"repmgr_slot_1001'; DROP TABLE x; --"})
	if err == nil {
		t.Fatal("expected an error for an unexpected slot name")
	}
	if len(ex.calls) != 0 {
		t.Fatalf("expected no SQL at all, got %v", ex.calls)
	}
}

// #288: the row shapes are the two verified against real PostgreSQL 18 with both kinds of
// standby streaming to one primary at once -- a native standby publishing its pod name, and a
// pre-#288 standby still dialling with libpq's default application_name whose identity has to
// come from the ordinal-named slot instead.
func TestReplicationTopologyParsesBothIdentitySources(t *testing.T) {
	ex := &slotExec{out: "pg-1|pg_ha_slot_1|streaming\nwalreceiver|pg_ha_slot_2|streaming"}
	rows, err := (execProber(ex)).ReplicationTopology(context.Background(), ConnInfo{})
	if err != nil {
		t.Fatalf("ReplicationTopology: %v", err)
	}
	want := []ReplicaRow{
		{AppName: "pg-1", SlotName: "pg_ha_slot_1", State: "streaming"},
		{AppName: "walreceiver", SlotName: "pg_ha_slot_2", State: "streaming"},
	}
	if len(rows) != len(want) {
		t.Fatalf("got %d rows, want %d: %+v", len(rows), len(want), rows)
	}
	for i := range want {
		if rows[i] != want[i] {
			t.Errorf("row %d: got %+v, want %+v", i, rows[i], want[i])
		}
	}
	if !rows[0].Streaming() {
		t.Error("a streaming row does not report Streaming()")
	}
}

// A standby that exists but is still catching up must be distinguishable from one that is
// caught up: it has a row, so it is present, but it cannot serve or be safely promoted yet.
func TestReplicationTopologyDistinguishesCatchupFromStreaming(t *testing.T) {
	ex := &slotExec{out: "pg-1|pg_ha_slot_1|catchup"}
	rows, err := (execProber(ex)).ReplicationTopology(context.Background(), ConnInfo{})
	if err != nil {
		t.Fatalf("ReplicationTopology: %v", err)
	}
	if len(rows) != 1 || rows[0].Streaming() {
		t.Errorf("a catchup replica reported as streaming: %+v", rows)
	}
}

// A slotless stream is still a real replica -- it just cannot be identified by slot, so the
// empty SlotName must survive rather than dropping the row.
func TestReplicationTopologyKeepsSlotlessRows(t *testing.T) {
	ex := &slotExec{out: "pg-1||streaming"}
	rows, err := (execProber(ex)).ReplicationTopology(context.Background(), ConnInfo{})
	if err != nil {
		t.Fatalf("ReplicationTopology: %v", err)
	}
	if len(rows) != 1 || rows[0].SlotName != "" || rows[0].AppName != "pg-1" {
		t.Errorf("slotless row mishandled: %+v", rows)
	}
}

// No standbys is a legitimate answer (a lone primary), not an error -- unlike the repmgr.nodes
// reads this replaces, where an empty result meant "the table is missing" and had to be an
// error to keep the #297 gate from firing.
func TestReplicationTopologyEmptyIsNoReplicasNotAnError(t *testing.T) {
	rows, err := (execProber(&slotExec{out: ""})).ReplicationTopology(context.Background(), ConnInfo{})
	if err != nil || len(rows) != 0 {
		t.Errorf("empty output: got rows=%+v err=%v, want none/nil", rows, err)
	}
}

// Too FEW fields is still an error -- that is a genuinely unparseable row.
func TestReplicationTopologyRejectsTruncatedRows(t *testing.T) {
	if _, err := (execProber(&slotExec{out: "pg-1|pg_ha_slot_1"})).ReplicationTopology(context.Background(), ConnInfo{}); err == nil {
		t.Fatal("want an error for a 2-field row")
	}
}

// EXTRA fields belong to application_name, which is the first column and the only
// operator-settable one (#288 review). pg_stat_replication is cluster-wide and this chart does
// not control it: one unrelated client whose application_name contains a '|' would otherwise fail
// the whole read and blind all three gauges on every tick. slot_name is [a-z0-9_] and state is a
// fixed enum, so the last two fields are unambiguous.
func TestReplicationTopologyToleratesSeparatorsInApplicationName(t *testing.T) {
	rows, err := (execProber(&slotExec{out: "some|third|party|tool|pg_ha_slot_1|streaming"})).ReplicationTopology(context.Background(), ConnInfo{})
	if err != nil {
		t.Fatalf("a '|' in application_name blinded the whole topology view: %v", err)
	}
	if len(rows) != 1 {
		t.Fatalf("got %d rows, want 1: %+v", len(rows), rows)
	}
	want := ReplicaRow{AppName: "some|third|party|tool", SlotName: "pg_ha_slot_1", State: "streaming"}
	if rows[0] != want {
		t.Errorf("got %+v, want %+v", rows[0], want)
	}
}

// The query must read the primary's live connection list and recover identity from the slot,
// and must NOT fall back to repmgr.nodes -- retiring that table is the point of #288.
func TestReplicationTopologyQueryShape(t *testing.T) {
	ex := &slotExec{}
	if _, err := (execProber(ex)).ReplicationTopology(context.Background(), ConnInfo{}); err != nil {
		t.Fatalf("ReplicationTopology: %v", err)
	}
	sql := ex.sqls[0]
	for _, needle := range []string{"pg_stat_replication", "pg_replication_slots", "active_pid", "application_name"} {
		if !strings.Contains(sql, needle) {
			t.Errorf("query is missing %q: %s", needle, sql)
		}
	}
	if strings.Contains(sql, "repmgr.nodes") {
		t.Errorf("topology still reads repmgr.nodes, which #288 exists to retire: %s", sql)
	}
	// #288 review: pg_stat_replication has one row per WAL SENDER, logical decoding senders
	// included. A subscription or Debezium would otherwise contribute rows that resolve to no
	// pod -- inflating the streaming count and pinning `unidentified` above zero forever, which
	// defeats the whole purpose of that gauge.
	if !strings.Contains(sql, "s.slot_type = 'physical'") {
		t.Errorf("the slot join is not restricted to physical slots: %s", sql)
	}
	if !strings.Contains(sql, "l.slot_type = 'logical'") {
		t.Errorf("logical senders are not excluded, so they poison the topology view: %s", sql)
	}
}

// A logical decoding sender must not appear as a replica at all.
func TestReplicationTopologyExcludesLogicalSenders(t *testing.T) {
	// The query filters them server-side, so the parser only ever sees physical rows; this
	// pins the contract that an unresolvable row is COUNTED as unidentified rather than
	// silently dropped, which is what makes the gauge meaningful.
	rows, err := (execProber(&slotExec{out: "some_subscription||streaming"})).ReplicationTopology(context.Background(), ConnInfo{})
	if err != nil {
		t.Fatalf("ReplicationTopology: %v", err)
	}
	if len(rows) != 1 || rows[0].SlotName != "" {
		t.Errorf("unexpected parse: %+v", rows)
	}
}

// #335: SSLActive must report what the RUNNING postmaster answers, and must distinguish
// "off" from "the query did not work" -- the caller escalates the first and retries the
// second, so collapsing them would either page on a busy server or stay silent on plaintext.
func TestSSLActiveReadsShowSSL(t *testing.T) {
	for _, c := range []struct {
		ret  string
		want bool
	}{{"on", true}, {"off", false}, {" on \n", true}} {
		e := &sqlCaptureExec{ret: c.ret}
		p := execProber(e)
		got, err := p.SSLActive(context.Background(), ConnInfo{Host: "x"})
		if err != nil {
			t.Fatalf("ret %q: err = %v", c.ret, err)
		}
		if got != c.want {
			t.Errorf("ret %q: SSLActive = %v, want %v", c.ret, got, c.want)
		}
		if !strings.Contains(e.lastSQL, "SHOW ssl") {
			t.Errorf("ret %q: sql = %q, want a SHOW ssl", c.ret, e.lastSQL)
		}
	}
}

func TestSSLActiveRejectsANonBooleanAnswer(t *testing.T) {
	p := execProber(&sqlCaptureExec{ret: "ERROR"})
	if _, err := p.SSLActive(context.Background(), ConnInfo{Host: "x"}); err == nil {
		t.Fatal("a non-boolean `SHOW ssl` answer must be an error, not a silent false")
	}
}

func TestSSLActivePropagatesAQueryFailure(t *testing.T) {
	p := execProber(&fakeExec{err: errors.New("connection refused")})
	if _, err := p.SSLActive(context.Background(), ConnInfo{Host: "x"}); err == nil {
		t.Fatal("an unreachable server must be an error, not a report of plaintext")
	}
}

// argCaptureExec records the full argv of every invocation.
type argCaptureExec struct {
	calls [][]string
	ret   string
}

func (e *argCaptureExec) Run(_ context.Context, _ []string, _ string, args ...string) (string, error) {
	e.calls = append(e.calls, args)
	return e.ret, nil
}

// #298 review: every Prober query parses psql's OUTPUT SHAPE -- strings.Cut(out, "|"),
// an exact "t"/"f", a bare LSN for ParseLSN -- and a startup file can change all of it
// (\pset fieldsep, \pset null, a banner) while psql still exits 0. PSQLRC reaches this
// process through postgresql.extraEnv (childenv.Filtered strips only *PASSWORD*), and
// the agent itself writes into the postgres home (writePgpass), so ~/.psqlrc is
// reachable too. The failure would be silent and cluster-wide: LSNOK false on every
// node, so survivor ranking has no positions to compare and the failover simply never
// happens. Assert it on the whole surface, not one query, so a new probe cannot be
// added without it.
func TestEveryProberQueryDisablesTheStartupFile(t *testing.T) {
	ci := ConnInfo{Host: "h", Port: 5432, User: "repmgr", DB: "repmgr"}
	ctx := context.Background()
	for name, run := range map[string]func(*Prober){
		"InRecovery":                  func(p *Prober) { p.InRecovery(ctx, ci) },
		"PrimaryWALPosition":          func(p *Prober) { p.PrimaryWALPosition(ctx, ci) },
		"StandbyReceiveLSN":           func(p *Prober) { p.StandbyReceiveLSN(ctx, ci) },
		"StandbyTimeline":             func(p *Prober) { p.StandbyTimeline(ctx, ci) },
		"StreamingUpstream":           func(p *Prober) { p.StreamingUpstream(ctx, ci) },
		"SystemIdentifier":            func(p *Prober) { p.SystemIdentifier(ctx, ci) },
		"ReplicationTopology":         func(p *Prober) { p.ReplicationTopology(ctx, ci) },
		"PhysicalSlots":               func(p *Prober) { p.PhysicalSlots(ctx, ci) },
		"CreatePhysicalSlot":          func(p *Prober) { p.CreatePhysicalSlot(ctx, ci, "pg_ha_pg_1") },
		"DropPhysicalSlotIfInactive":  func(p *Prober) { p.DropPhysicalSlotIfInactive(ctx, ci, "pg_ha_pg_1") },
		"SetSynchronizedStandbySlots": func(p *Prober) { p.SetSynchronizedStandbySlots(ctx, ci, []string{"pg_ha_pg_1"}) },
		"ResetRecoveryTargets":        func(p *Prober) { p.ResetRecoveryTargets(ctx, ci, []string{"recovery_target_time"}) },
		"SSLActive":                   func(p *Prober) { p.SSLActive(ctx, ci) },
		"Probe":                       func(p *Prober) { p.Probe(ctx, ci) },
	} {
		e := &argCaptureExec{ret: "on"}
		// Return values and errors are irrelevant here: the assertion is about argv, and
		// each of these parses the fixed output differently.
		run(execProber(e))
		if len(e.calls) == 0 {
			t.Errorf("%s ran no psql call", name)
			continue
		}
		for _, argv := range e.calls {
			if argv[0] != "--no-psqlrc" {
				t.Errorf("%s: psql argv must start with --no-psqlrc, got %v", name, argv)
			}
		}
	}
}

// RecoveryTimelines must split StandbyTimeline into its durable and streamed halves, and the
// durable half must be the SAME expression the #125 highwater guard is left holding once the
// walreceiver detaches -- checkpoint TLI *and* min_recovery_end_timeline (#298 review).
//
// Dropping min_recovery_end_timeline from the durable term is the specific regression this
// pins: a standby that has already recorded the new timeline there is promotable, and measuring
// it against the checkpoint TLI alone reports it as lagging, so ensureDurableTimeline forces a
// full restartpoint on it every interval, forever.
func TestRecoveryTimelinesSplitsDurableFromStreamed(t *testing.T) {
	e := &sqlCaptureExec{ret: "2|3"}
	p := execProber(e)
	durable, streamed, ok, err := p.RecoveryTimelines(context.Background(), ConnInfo{Host: "x"})
	if err != nil || !ok || durable != 2 || streamed != 3 {
		t.Fatalf("got durable=%d streamed=%d ok=%v err=%v, want 2/3", durable, streamed, ok, err)
	}
	if strings.Count(e.lastSQL, "min_recovery_end_timeline") != 2 {
		t.Errorf("both terms must include min_recovery_end_timeline: %s", e.lastSQL)
	}
	if strings.Count(e.lastSQL, "received_tli") != 1 {
		t.Errorf("only the streamed term may include received_tli: %s", e.lastSQL)
	}
	// The durable term is what the guard reads with no walreceiver, so it must never be
	// greater than the streamed one -- SQL enforces that by construction (streamed GREATESTs
	// the durable expression), and this pins the construction.
	if !strings.Contains(e.lastSQL, "COALESCE((SELECT received_tli FROM pg_stat_wal_receiver), 0)") {
		t.Errorf("the transient source must be COALESCEd or a detached walreceiver NULLs the whole expression: %s", e.lastSQL)
	}
}

// An unparseable or single-column answer is "unknown", never a zero timeline: a caller that
// read 0 as durable would force a restartpoint on every tick.
func TestRecoveryTimelinesRejectsAnUnparseableAnswer(t *testing.T) {
	for _, ret := range []string{"", "2", "x|3", "2|y"} {
		p := execProber(&sqlCaptureExec{ret: ret})
		if _, _, ok, err := p.RecoveryTimelines(context.Background(), ConnInfo{Host: "x"}); ok || err != nil {
			t.Errorf("%q: got ok=%v err=%v, want not-ok with no error", ret, ok, err)
		}
	}
}

// SQL and Timeout are required: a Prober missing either fails the probe instead of
// silently picking a transport or a deadline.
func TestProberRequiresSQLAndTimeout(t *testing.T) {
	if _, _, err := (&Prober{Timeout: time.Second}).InRecovery(context.Background(), ConnInfo{}); err == nil {
		t.Error("a Prober without SQL ran a probe")
	}
	p := execProber(fakeExec{role: "t"})
	p.Timeout = 0
	if _, _, err := p.InRecovery(context.Background(), ConnInfo{}); err == nil {
		t.Error("a Prober without a Timeout ran a probe")
	}
}

// A too_many_connections refusal leaves the node unreachable (nothing could be read) but
// marks it Saturated, the evidence that its postmaster is alive. Any other failure does not.
func TestProbeMarksATooManyConnectionsRefusalAsSaturated(t *testing.T) {
	refused := &pgconn.PgError{Severity: "FATAL", Code: "53300", Message: "sorry, too many clients already"}
	for _, c := range []struct {
		name string
		err  error
		want bool
	}{
		{"too many clients", refused, true},
		{"wrapped by the dial", fmt.Errorf("failed to connect to `host=pg-1`: %w", refused), true},
		{"reserved slots", &pgconn.PgError{Severity: "FATAL", Code: "53300", Message: "remaining connection slots are reserved for roles with the SUPERUSER attribute"}, true},
		{"connection refused", errors.New("dial tcp 10.0.0.1:5432: connect: connection refused"), false},
		{"deadline", context.DeadlineExceeded, false},
		{"other FATAL", &pgconn.PgError{Severity: "FATAL", Code: "57P03", Message: "the database system is starting up"}, false},
	} {
		ns := (&Prober{SQL: errQuerier{err: c.err}, Timeout: time.Second}).Probe(context.Background(), ConnInfo{Host: "pg-1"})
		if ns.Reachable {
			t.Errorf("%s: a failed probe reported Reachable", c.name)
		}
		if ns.Saturated != c.want {
			t.Errorf("%s: Saturated = %v, want %v", c.name, ns.Saturated, c.want)
		}
	}
}

func TestIsConnRefused(t *testing.T) {
	refused := fmt.Errorf("dial: %w", &net.OpError{Op: "dial", Net: "tcp", Err: os.NewSyscallError("connect", syscall.ECONNREFUSED)})
	if !IsConnRefused(refused) {
		t.Error("a wrapped ECONNREFUSED must be recognised")
	}
	if !IsConnRefused(errors.Join(refused, refused)) {
		t.Error("every joined attempt refused must be recognised")
	}
	for _, err := range []error{
		&net.OpError{Op: "dial", Net: "tcp", Err: os.NewSyscallError("connect", syscall.ETIMEDOUT)},
		&pgconn.PgError{Code: sqlstateTooManyConnections},
		context.DeadlineExceeded,
		errors.Join(refused, &pgconn.PgError{Code: sqlstateTooManyConnections}),
		errors.Join(refused, context.DeadlineExceeded),
	} {
		if IsConnRefused(err) {
			t.Errorf("%v must not read as a refused connection", err)
		}
	}
}

func TestNewProberRequiresATransport(t *testing.T) {
	if _, err := NewProber(nil); err == nil {
		t.Error("NewProber(nil) must fail")
	}
	var cc *ConnCache
	if _, err := NewProber(cc); err == nil {
		t.Error("NewProber with a nil *ConnCache must fail")
	}
	p, err := NewProber(NewConnCache())
	if err != nil || p.SQL == nil || p.Timeout != 10*time.Second {
		t.Errorf("NewProber(NewConnCache()) = %+v, %v", p, err)
	}
}

// kindRecorder records the QueryKind of every query.
type kindRecorder struct{ kinds []QueryKind }

func (k *kindRecorder) QueryText(_ context.Context, _ ConnInfo, kind QueryKind, _ string) (string, error) {
	k.kinds = append(k.kinds, kind)
	return "", nil
}

// Every statement that changes server state is sent as a write, so the transport never
// re-sends it after a lost reply and (#371) runs it on a connection of its own; every probe is
// a read on the cached session. The kind sets the COST as well as the retry rule: a read
// misfiled as a write pays a dial per tick (the regression #364 removed), a write misfiled as
// a read may be re-sent and can hold the shared session for seconds. Hence every method.
func TestProberClassifiesWrites(t *testing.T) {
	ctx := context.Background()
	for name, c := range map[string]struct {
		run  func(p *Prober)
		want []QueryKind
	}{
		"Restartpoint":                {func(p *Prober) { _ = p.Restartpoint(ctx, ConnInfo{}) }, []QueryKind{QueryWrite}},
		"CreatePhysicalSlot":          {func(p *Prober) { _ = p.CreatePhysicalSlot(ctx, ConnInfo{}, "pg_ha_slot_1") }, []QueryKind{QueryWrite}},
		"DropPhysicalSlotIfInactive":  {func(p *Prober) { _, _ = p.DropPhysicalSlotIfInactive(ctx, ConnInfo{}, "pg_ha_slot_1") }, []QueryKind{QueryWrite}},
		"SetSynchronizedStandbySlots": {func(p *Prober) { _ = p.SetSynchronizedStandbySlots(ctx, ConnInfo{}, []string{"pg_ha_slot_1"}) }, []QueryKind{QueryWrite, QueryWrite}},
		"InRecovery":                  {func(p *Prober) { _, _, _ = p.InRecovery(ctx, ConnInfo{}) }, []QueryKind{QueryRead}},
		"PhysicalSlots":               {func(p *Prober) { _, _ = p.PhysicalSlots(ctx, ConnInfo{}) }, []QueryKind{QueryRead}},
		"PrimaryWALPosition":          {func(p *Prober) { _, _, _, _ = p.PrimaryWALPosition(ctx, ConnInfo{}) }, []QueryKind{QueryRead}},
		"StandbyReceiveLSN":           {func(p *Prober) { _, _, _ = p.StandbyReceiveLSN(ctx, ConnInfo{}) }, []QueryKind{QueryRead}},
		"StandbyTimeline":             {func(p *Prober) { _, _, _ = p.StandbyTimeline(ctx, ConnInfo{}) }, []QueryKind{QueryRead}},
		"StreamingUpstream":           {func(p *Prober) { _, _, _ = p.StreamingUpstream(ctx, ConnInfo{}) }, []QueryKind{QueryRead}},
		"SystemIdentifier":            {func(p *Prober) { _, _, _ = p.SystemIdentifier(ctx, ConnInfo{}) }, []QueryKind{QueryRead}},
		"RecoveryTimelines":           {func(p *Prober) { _, _, _, _ = p.RecoveryTimelines(ctx, ConnInfo{}) }, []QueryKind{QueryRead}},
		"ReplicationTopology":         {func(p *Prober) { _, _ = p.ReplicationTopology(ctx, ConnInfo{}) }, []QueryKind{QueryRead}},
		"SSLActive":                   {func(p *Prober) { _, _ = p.SSLActive(ctx, ConnInfo{}) }, []QueryKind{QueryRead}},
		"ReplayProgress":              {func(p *Prober) { _, _ = p.ReplayProgress(ctx, ConnInfo{}) }, []QueryKind{QueryRead}},
	} {
		k := &kindRecorder{}
		c.run(&Prober{SQL: k, Timeout: time.Second})
		if len(k.kinds) != len(c.want) {
			t.Errorf("%s: kinds = %v, want %v", name, k.kinds, c.want)
			continue
		}
		for i := range c.want {
			if k.kinds[i] != c.want[i] {
				t.Errorf("%s: kinds = %v, want %v", name, k.kinds, c.want)
			}
		}
	}
}

// heldQuerier answers every query the way ConnCache does when another read holds the node's
// session past the caller's deadline (#371).
type heldQuerier struct{}

func (heldQuerier) QueryText(_ context.Context, ci ConnInfo, _ QueryKind, _ string) (string, error) {
	return "", fmt.Errorf("connection cache: session to %s:5432 held by another query for 10s: %w", ci.Host, context.DeadlineExceeded)
}

// A waiter that lost the session never spoke to the node, so it has no evidence either way:
// Probe reports plain unreachable -- not Saturated (which would assert a live postmaster) and
// not ConnRefused -- so no saturation episode starts or ends on it.
func TestProbeClassifiesAHeldSessionAsPlainUnreachable(t *testing.T) {
	p := &Prober{SQL: heldQuerier{}, Timeout: time.Second}
	ns := p.Probe(context.Background(), ConnInfo{Host: "pg-1"})
	if ns.Reachable || ns.Saturated || ns.ConnRefused {
		t.Errorf("held session must read as plain unreachable: %+v", ns)
	}
}

// #406 review: names are interpolated into ALTER SYSTEM RESET, so anything not shaped like a
// recovery_target* setting is refused before a statement is sent; each reset is its own statement.
func TestResetRecoveryTargets(t *testing.T) {
	ex := &spySlotExec{}
	p := execProber(ex)
	if err := p.ResetRecoveryTargets(context.Background(), ConnInfo{Host: "x"}, []string{"recovery_target_time", "recovery_target_action"}); err != nil {
		t.Fatalf("err = %v", err)
	}
	if len(ex.calls) != 2 || ex.calls[0] != "ALTER SYSTEM RESET recovery_target_time;" || ex.calls[1] != "ALTER SYSTEM RESET recovery_target_action;" {
		t.Fatalf("calls = %v", ex.calls)
	}
	ex = &spySlotExec{}
	p = execProber(ex)
	if err := p.ResetRecoveryTargets(context.Background(), ConnInfo{Host: "x"}, []string{"recovery_target_time", "work_mem; DROP TABLE x"}); err == nil || len(ex.calls) != 0 {
		t.Fatalf("err = %v, calls = %v: a bad name must refuse before any statement", err, ex.calls)
	}
}
