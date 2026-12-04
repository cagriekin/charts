// Package process supervises PostgreSQL as a child of the agent (PID 1 in the
// container). Running Postgres as a child — not exec-replacing into it and not
// pg_ctl-daemonizing it — is what lets the agent authoritatively demote/stop it on
// lease loss (the soft-fence guarantee).
package process

import (
	"context"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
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
	// OutputTail returns the last bytes the most recently started postmaster wrote to
	// stderr, "" before the first start. The agent reads it after a standby start exits, to
	// tell a start that died on its data from one that died on anything else (#404).
	OutputTail() string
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
	tail   *tailBuffer // stderr tail of the most recent start; replaced on every fresh start
}

// NewChildPostmaster builds a ChildPostmaster (PostgresBin e.g. /usr/lib/postgresql/18/bin/postgres).
func NewChildPostmaster(postgresBin, dataDir string) *ChildPostmaster {
	return &ChildPostmaster{PostgresBin: postgresBin, DataDir: dataDir, procRoot: "/proc"}
}

func (p *ChildPostmaster) Start(ctx context.Context) error {
	return p.StartPrepared(ctx, nil)
}

// StartPrepared is Start with a preparation step that runs under p.mu, after the decision to
// launch a fresh postmaster and before the launch (#406 review). A nil prepare is Start.
func (p *ChildPostmaster) StartPrepared(_ context.Context, prepare func() error) error {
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
	// The previous start's stderr goes first (#404 review): a start that fails before the new
	// pipe exists (stale-pid check, pipe or exec error) must not leave the OLD postmaster's
	// output -- possibly a PANIC already counted once -- to be read as this start's.
	p.tail = nil
	if err := clearStalePostmasterPid(p.DataDir, p.procRoot); err != nil {
		return err
	}
	if prepare != nil {
		if err := prepare(); err != nil {
			return err
		}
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
	// stderr goes through our own pipe so its tail can be kept (#404). The write end is a real
	// *os.File, so exec hands it to the child directly and cmd.Wait does not wait on a copy
	// goroutine. With a plain io.Writer, Wait would also wait for every process that inherited
	// the pipe (backends a SIGKILLed postmaster leaves behind, an archive_command child), and
	// Running() would report a dead postmaster alive until they exited.
	r, w, err := os.Pipe()
	if err != nil {
		return fmt.Errorf("start postgres: stderr pipe: %w", err)
	}
	cmd.Stderr = w
	if err := cmd.Start(); err != nil {
		_ = r.Close()
		_ = w.Close()
		return fmt.Errorf("start postgres: %w", err)
	}
	_ = w.Close() // the child holds its own copy; EOF arrives once every holder has exited
	tail := newTailBuffer(stderrTailBytes)
	p.tail = tail
	go func() {
		_, _ = io.Copy(stderrTee{tail: tail}, r)
		_ = r.Close()
		close(tail.drained)
	}()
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

// OutputTail implements Postmaster.
//
// Once the child has exited, it first waits up to tailDrainWait for the stderr copy to reach EOF
// (#404 review): the exit is published by cmd.Wait, which does not wait for the pipe reader, so
// the last lines -- the PANIC that explains the exit -- could still be in flight. The wait is
// bounded because EOF needs every holder of the pipe gone, and backends a SIGKILLed postmaster
// left behind can keep it open.
func (p *ChildPostmaster) OutputTail() string {
	p.mu.Lock()
	t := p.tail
	exited := p.cmd == nil || p.done.Load()
	p.mu.Unlock()
	if t == nil {
		return ""
	}
	if exited {
		select {
		case <-t.drained:
		case <-time.After(tailDrainWait):
		}
	}
	return t.String()
}

// tailDrainWait bounds OutputTail's wait for an exited postmaster's stderr to drain.
const tailDrainWait = 2 * time.Second

// stderrTailBytes bounds the kept stderr: enough for the last few dozen log lines of a
// failed startup, which is where the evidence is.
const stderrTailBytes = 16 << 10

// stderrTee copies the postmaster's stderr to the agent's own stderr (the container log, as
// before) and into the tail. It never returns an error: io.Copy stops at the first one, and a
// stopped copy would fill the pipe and block postgres on its next log write.
type stderrTee struct{ tail *tailBuffer }

func (t stderrTee) Write(b []byte) (int, error) {
	_, _ = os.Stderr.Write(b)
	_, _ = t.tail.Write(b)
	return len(b), nil
}

// tailBuffer keeps the last max bytes written to it.
type tailBuffer struct {
	mu      sync.Mutex
	buf     []byte
	max     int
	drained chan struct{} // closed once the writer side reached EOF
}

func newTailBuffer(max int) *tailBuffer {
	return &tailBuffer{max: max, drained: make(chan struct{})}
}

func (t *tailBuffer) Write(b []byte) (int, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.buf = append(t.buf, b...)
	// Compacted only at twice the limit (#404 review): trimming on every write past max copied
	// ~max bytes per stderr line, in the postmaster's log path, under heavy logging.
	if len(t.buf) > 2*t.max {
		t.buf = append(t.buf[:0:0], t.buf[len(t.buf)-t.max:]...)
	}
	return len(b), nil
}

func (t *tailBuffer) String() string {
	t.mu.Lock()
	defer t.mu.Unlock()
	if over := len(t.buf) - t.max; over > 0 {
		return string(t.buf[over:])
	}
	return string(t.buf)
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
