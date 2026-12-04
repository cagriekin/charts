package process

import "context"

// Supervisor wraps a Postmaster with the agent's lifecycle operations. It is thin
// and Postmaster-agnostic so the demote-mode policy is unit-testable.
type Supervisor struct {
	pm Postmaster
}

// NewSupervisor wraps pm.
func NewSupervisor(pm Postmaster) *Supervisor { return &Supervisor{pm: pm} }

func (s *Supervisor) Start(ctx context.Context) error { return s.pm.Start(ctx) }

// preparedStarter is implemented by a Postmaster that can run a preparation step atomically with
// its own "already running?" decision.
type preparedStarter interface {
	StartPrepared(ctx context.Context, prepare func() error) error
}

// StartPrepared starts the postmaster, running prepare first only when a fresh postmaster is
// actually launched (#406 review). A running postmaster is left untouched and prepare is skipped:
// it exists to edit files the server reads at startup, which must not change under a live server.
// ChildPostmaster decides and prepares under one lock, so a postmaster that exits between a
// liveness check and the launch cannot start unprepared.
func (s *Supervisor) StartPrepared(ctx context.Context, prepare func() error) error {
	if ps, ok := s.pm.(preparedStarter); ok {
		return ps.StartPrepared(ctx, prepare)
	}
	// Fallback for a Postmaster without its own locked step (test fakes): not atomic, since the
	// liveness read and the launch are separate calls.
	if prepare != nil && !s.pm.Running() {
		if err := prepare(); err != nil {
			return err
		}
	}
	return s.pm.Start(ctx)
}
func (s *Supervisor) Reload(ctx context.Context) error { return s.pm.Reload(ctx) }

// Running reports process liveness of the supervised postmaster (alive, not SQL
// readiness). The reconcile loop uses it so a starting/recovering node is not
// treated as stopped (#181).
func (s *Supervisor) Running() bool { return s.pm.Running() }

// OutputTail is the supervised postmaster's recent stderr (see Postmaster.OutputTail).
func (s *Supervisor) OutputTail() string { return s.pm.OutputTail() }
func (s *Supervisor) Stop(ctx context.Context, mode StopMode) error {
	return s.pm.Stop(ctx, mode)
}

// Demote stops the local Postgres. fence=true uses Immediate (the bounded
// crash-stop for the soft-fence path, decoupled from checkpoint load); fence=false
// uses Fast (a clean shutdown for graceful/preStop handoff).
func (s *Supervisor) Demote(ctx context.Context, fence bool) error {
	mode := Fast
	if fence {
		mode = Immediate
	}
	return s.pm.Stop(ctx, mode)
}
