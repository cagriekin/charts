package pg

import (
	"context"
	"errors"
	"reflect"
	"testing"
)

type stopTargetExec struct {
	values map[string]string
	err    error
	calls  [][]string
}

func (s *stopTargetExec) Run(_ context.Context, _ []string, name string, args ...string) (string, error) {
	s.calls = append(s.calls, append([]string{name}, args...))
	if s.err != nil {
		return "", s.err
	}
	return s.values[args[len(args)-1]], nil
}

func TestEffectiveStopTargets(t *testing.T) {
	ex := &stopTargetExec{values: map[string]string{"recovery_target_time": "2026-12-04 09:34:25+00", "recovery_target_lsn": "  "}}
	got, err := EffectiveStopTargets(context.Background(), ex, "/bin/postgres", "/data")
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(got, []string{"recovery_target_time"}) {
		t.Fatalf("got %v", got)
	}
	if want := []string{"/bin/postgres", "-D", "/data", "-C", "recovery_target"}; !reflect.DeepEqual(ex.calls[0], want) {
		t.Fatalf("call = %v, want %v", ex.calls[0], want)
	}
	if len(ex.calls) != len(StopTargetNames) {
		t.Fatalf("calls = %d", len(ex.calls))
	}
}

func TestEffectiveStopTargetsFailureIsReturned(t *testing.T) {
	_, err := EffectiveStopTargets(context.Background(), &stopTargetExec{err: errors.New("boom")}, "/bin/postgres", "/data")
	if err == nil {
		t.Fatal("a failed read must not read as no target")
	}
}
