// Package process supervises PostgreSQL as a child of the agent (PID 1 in the
// container). Running Postgres as a child — not exec-replacing into it and not
// pg_ctl-daemonizing it — is what lets the agent authoritatively demote/stop it on
// lease loss (the soft-fence guarantee).
package process

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/cagriekin/pg-ha-agent/internal/childenv"
)

// StopMode selects the PostgreSQL shutdown signal.
type StopMode int

const (
	// Fast = SIGINT: roll back active transactions, clean shutdown.
	Fast StopMode = iota
	// Immediate = SIGQUIT: abort without a clean shutdown (crash recovery on next
	// start). Used on the fence path so the stop is bounded and decoupled from
	// checkpoint load.
	Immediate
)

// Postmaster controls a PostgreSQL server process.
type Postmaster interface {
	Start(ctx context.Context) error
	Stop(ctx context.Context, mode StopMode) error
	Reload(ctx context.Context) error
	Running() bool
}

// HasData reports whether dataDir holds an initialized cluster (PG_VERSION present).
func HasData(dataDir string) bool {
	_, err := os.Stat(filepath.Join(dataDir, "PG_VERSION"))
	return err == nil
}

// ChildPostmaster runs `postgres -D <dataDir>` as a direct child and signals it.
type ChildPostmaster struct {
	PostgresBin string
	DataDir     string
	procRoot    string // /proc; injectable so the stale-pid tests control the scan (#346)

	mu     sync.Mutex
	cmd    *exec.Cmd
	exited chan error  // single waiter delivers the child's exit here
	done   atomic.Bool // true once the child's Wait has returned (race-free liveness)
}

// NewChildPostmaster builds a ChildPostmaster (PostgresBin e.g. /usr/lib/postgresql/18/bin/postgres).
func NewChildPostmaster(postgresBin, dataDir string) *ChildPostmaster {
	return &ChildPostmaster{PostgresBin: postgresBin, DataDir: dataDir, procRoot: "/proc"}
}

func (p *ChildPostmaster) Start(_ context.Context) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.cmd != nil {
		// Distinguish a still-running postmaster (Start is then an idempotent no-op,
		// so a reconcile tick that fires while postgres is mid-startup does not log a
		// spurious error) from one that has already exited on its own (a crashed
		// postgres -- clear the stale handle and start fresh, so the next reconcile
		// tick actually recovers it instead of looping on "already started").
		//
		// Keyed on p.done, NOT on a non-blocking receive from p.exited (#298 review). The
		// Wait goroutine publishes the exit in two steps -- done.Store(true), then the
		// channel send -- and Running() reads only the first. Between them a tick sees
		// Running()==false, Decide routes to StartLocal, and Start found an EMPTY channel:
		// it took the default arm and returned nil, reporting a successful start with no
		// postmaster running. done is the same flag Running() answers from, so the two can
		// no longer disagree.
		if !p.done.Load() {
			return nil // still running
		}
		// Drain non-blockingly: done is the authority, the channel value is only being
		// reaped. A blocking receive here would hold p.mu while waiting, and a concurrent
		// Stop that had already taken the single queued value (but not yet reached its own
		// mu-taking clear()) would deadlock the two. opMu serialises every caller today, so
		// that cannot happen -- this just declines to depend on it.
		//
		// Reaching this on the default arm -- done set, send not yet executed -- is exactly
		// why the Wait goroutine below sends on its OWN captured channel rather than reading
		// p.exited at send time (see there).
		select {
		case <-p.exited:
		default:
		}
		p.cmd, p.exited = nil, nil // exited on its own; fall through to a fresh start
	}
	// Fresh start: any postmaster this agent spawned is reaped (p.cmd == nil here), so a
	// postmaster.pid that no postgres process backs is a leftover from a previous container
	// incarnation -- and postgres itself cannot tell, because its kill(pid, 0) stale-lock
	// check also matches a bare thread TID of this agent (#346). Clear it, or the lease
	// holder loops on "lock file \"postmaster.pid\" already exists" forever.
	if err := clearStalePostmasterPid(p.DataDir, p.procRoot); err != nil {
		return err
	}
	cmd := exec.Command(p.PostgresBin, "-D", p.DataDir)
	// Strip the agent's credential env from the postmaster (#298 security review):
	// postgres authenticates nothing from its environment (roles live in pg_authid),
	// but every archive_command/restore_command child it forks inherits this env --
	// pgBackRest in particular parses all of it -- so REPMGR_PASSWORD/POSTGRES_PASSWORD
	// must not reach the longest-lived child of all. The PGBACKREST_* config vars
	// (STANZA, CIPHER_PASS, S3_KEY_SECRET) carry no "PASSWORD" substring and pass through.
	cmd.Env = childenv.Filtered(os.Environ(), nil)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("start postgres: %w", err)
	}
	// The waiter sends on THIS channel value, captured here, never on p.exited read at
	// send time (#298 review). Reading the field would be both a data race (the field is
	// mu-guarded; the goroutine holds nothing) and a misdelivery: the drain above clears
	// p.exited on its default arm, i.e. after done is set but before the send has run, so a
	// preempted waiter would resume and push the OLD child's exit into the NEW child's
	// channel. The next Stop then returns "stopped" immediately and clear()s p.cmd while a
	// read-write postmaster is still alive -- Running() goes false, tick() drops servingRW,
	// and the lost-leadership fence is disarmed for the one node that is still a writer.
	// (If clear() had run instead, p.exited is nil and the send blocks forever, leaking the
	// waiter.) A captured channel is delivered to nobody once its owner is gone, which is
	// the correct outcome for a stale exit.
	exited := make(chan error, 1)
	p.cmd = cmd
	p.exited = exited
	p.done.Store(false)
	go func() { // the single Wait owner (also reaps the child)
		err := cmd.Wait()
		p.done.Store(true) // set before the channel send so Running() never reports a dead child as alive
		exited <- err
	}()
	return nil
}

// Running reports whether the supervised postmaster process is currently alive
// (started and not yet exited). This is process liveness, distinct from SQL
// readiness: a postmaster replaying WAL toward consistency is Running()=true but
// still rejects connections. The reconcile loop uses it so a starting standby is
// not misclassified as stopped (#181).
func (p *ChildPostmaster) Running() bool {
	p.mu.Lock()
	alive := p.cmd != nil
	p.mu.Unlock()
	return alive && !p.done.Load()
}

// Progress is the I/O the postmaster's startup process (the one replaying WAL) has done so
// far: rchar+wchar from its /proc/<pid>/io, tagged with its pid so a new startup process is
// never compared with an old one. It is a progress counter, not a measure of anything: the
// agent only compares two samples to tell a crash recovery that is still reading WAL from one
// that has stopped moving (#402 review). Only the startup process counts: the postmaster, the
// backends it forks to refuse connections while starting up, and the checkpointer/bgwriter
// all do I/O of their own while recovery itself is blocked. ok is false while no postmaster
// is running, no startup process is found (recovery over, or not begun), or /proc cannot be
// read (no task/<pid>/children without CONFIG_PROC_CHILDREN); the caller must treat that as
// unknown, never as stalled.
func (p *ChildPostmaster) Progress() (uint64, bool) {
	p.mu.Lock()
	cmd := p.cmd
	p.mu.Unlock()
	if cmd == nil || cmd.Process == nil || p.done.Load() {
		return 0, false
	}
	pid := strconv.Itoa(cmd.Process.Pid)
	kids, err := os.ReadFile(filepath.Join(p.procRoot, pid, "task", pid, "children"))
	if err != nil {
		return 0, false
	}
	for _, id := range strings.Fields(string(kids)) {
		title, err := os.ReadFile(filepath.Join(p.procRoot, id, "cmdline"))
		// "postgres: startup recovering ...", or "postgres: <cluster_name>: startup ..."
		if err != nil || !strings.HasPrefix(string(title), "postgres: ") || !strings.Contains(string(title), ": startup") {
			continue
		}
		kid, err := strconv.ParseUint(id, 10, 32)
		if err != nil {
			return 0, false
		}
		n, ok := procIOChars(filepath.Join(p.procRoot, id, "io"))
		if !ok {
			return 0, false
		}
		// The pid in the top bits makes a replaced startup process read as movement.
		return kid<<40 ^ n, true
	}
	return 0, false
}

// procIOChars is rchar+wchar from a /proc/<pid>/io file.
func procIOChars(path string) (uint64, bool) {
	b, err := os.ReadFile(path)
	if err != nil {
		return 0, false
	}
	var total uint64
	found := 0
	for _, line := range strings.Split(string(b), "\n") {
		k, v, ok := strings.Cut(line, ":")
		if !ok || (k != "rchar" && k != "wchar") {
			continue
		}
		n, err := strconv.ParseUint(strings.TrimSpace(v), 10, 64)
		if err != nil {
			return 0, false
		}
		total += n
		found++
	}
	return total, found == 2
}

// reapGrace bounds the wait for a SIGKILLed postmaster to be reaped, mirroring the
// cmd.WaitDelay the exec runners use for the same reason.
const reapGrace = 10 * time.Second

func (p *ChildPostmaster) Stop(ctx context.Context, mode StopMode) error {
	p.mu.Lock()
	cmd, exited := p.cmd, p.exited
	p.mu.Unlock()
	if cmd == nil || cmd.Process == nil {
		return nil
	}
	sig := syscall.SIGINT
	if mode == Immediate {
		sig = syscall.SIGQUIT
	}
	_ = cmd.Process.Signal(sig)
	select {
	case <-ctx.Done():
		// Last-resort SIGKILL when a wedged postmaster ignores SIGINT/SIGQUIT past
		// the deadline. SIGKILL denies the postmaster the chance to reap its
		// backends, so they reparent to this agent (PID 1). They are not reaped here
		// (the agent runs no generic Wait4(-1) reaper -- it would race the
		// single-Wait-owner model below and corrupt crash detection). They exit
		// promptly once they observe the postmaster gone and linger only as zombies
		// (a PID-table slot, no memory) until the container restarts. Acceptable: a
		// SIGKILL fence is rare and bounded; a full PID-1 reaper is a known follow-up.
		_ = cmd.Process.Kill()
		// BOUNDED (#298 review). SIGKILL is undeliverable to a process in uninterruptible
		// sleep, so when the PV backing PGDATA wedges (a hung iSCSI/NFS/CSI target) cmd.Wait()
		// never returns and this was an unbounded block -- on the fence path, with opMu held by
		// every caller (DemoteFence, ReleaseLease, Switchover, rejoinOnto, OnLost, runIntent).
		// The reconcile goroutine stopped beating, /healthz went stale, and every subsequent
		// fence, tick and control-API intent queued behind the same mutex. OSRunner sets
		// cmd.WaitDelay for exactly this class of hazard; Stop was the one path without it.
		//
		// On timeout the supervision state is deliberately NOT cleared: the child is still
		// (nominally) ours, exited is buffered so its Wait owner cannot block, and a later Stop
		// re-signals and re-waits. The error is distinguishable, and callers already refuse to
		// release the lease on a Stop error -- which is the correct reading of "we could not
		// prove the postmaster is dead".
		select {
		case <-exited: // reaped the killed postmaster (the direct child)
			p.clear()
			return ctx.Err()
		case <-time.After(reapGrace):
			return fmt.Errorf("postmaster did not exit %s after SIGKILL (PGDATA I/O wedged?); leaving it supervised: %w", reapGrace, ctx.Err())
		}
	case <-exited:
		p.clear()
		return nil
	}
}

func (p *ChildPostmaster) Reload(_ context.Context) error {
	p.mu.Lock()
	cmd := p.cmd
	p.mu.Unlock()
	if cmd == nil || cmd.Process == nil {
		return fmt.Errorf("postmaster not running")
	}
	if err := cmd.Process.Signal(syscall.SIGHUP); err != nil {
		return fmt.Errorf("reload: %w", err)
	}
	return nil
}

// Exited returns a channel that receives the child's exit (for the main loop to
// detect an unexpected postmaster crash). nil when not started.
func (p *ChildPostmaster) Exited() <-chan error {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.exited
}

func (p *ChildPostmaster) clear() {
	p.mu.Lock()
	p.cmd, p.exited = nil, nil
	p.done.Store(false)
	p.mu.Unlock()
}
