package process

import (
	"context"
	"strings"
	"testing"
	"time"
)

// #404 review: the agent tells a start that died on its data from one that died on anything else
// by the postmaster's stderr, so a fresh start must capture it and replace the previous start's.
func TestChildPostmasterKeepsTheStderrTailOfTheLatestStart(t *testing.T) {
	dir := t.TempDir()
	p := NewChildPostmaster(writeFakePG(t, dir, `echo "LOG:  first start" >&2; exit 1`), dir)
	if p.OutputTail() != "" {
		t.Fatal("no start yet, the tail must be empty")
	}
	if err := p.Start(context.Background()); err != nil {
		t.Fatalf("start: %v", err)
	}
	waitFor(t, func() bool { return !p.Running() && strings.Contains(p.OutputTail(), "first start") })

	p.PostgresBin = writeFakePG(t, dir, `echo "PANIC:  could not locate a valid checkpoint record" >&2; exit 1`)
	if err := p.Start(context.Background()); err != nil {
		t.Fatalf("second start: %v", err)
	}
	waitFor(t, func() bool { return !p.Running() && strings.Contains(p.OutputTail(), "PANIC:") })
	if strings.Contains(p.OutputTail(), "first start") {
		t.Fatalf("the tail must hold only the latest start's output: %q", p.OutputTail())
	}
}

// A process that inherits the stderr pipe and outlives the postmaster (a backend a SIGKILLed
// postmaster leaves behind) must not keep Running() true: liveness is the postmaster's alone.
func TestChildPostmasterExitIsNotHeldOpenByAnInheritedStderr(t *testing.T) {
	dir := t.TempDir()
	p := NewChildPostmaster(writeFakePG(t, dir, `sleep 3 >/dev/null & exit 0`), dir)
	if err := p.Start(context.Background()); err != nil {
		t.Fatalf("start: %v", err)
	}
	waitFor(t, func() bool { return !p.Running() })
}

func TestTailBufferKeepsTheLastBytes(t *testing.T) {
	b := newTailBuffer(8)
	_, _ = b.Write([]byte("0123456789"))
	_, _ = b.Write([]byte("ab"))
	if got := b.String(); got != "456789ab" {
		t.Fatalf("got %q, want the last 8 bytes", got)
	}
}

func waitFor(t *testing.T, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatal("condition not met within 5s")
		}
		time.Sleep(10 * time.Millisecond)
	}
}
