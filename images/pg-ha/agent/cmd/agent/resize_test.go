package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/client-go/kubernetes/fake"
	k8stesting "k8s.io/client-go/testing"

	"github.com/cagriekin/pg-ha-agent/internal/config"
	"github.com/cagriekin/pg-ha-agent/internal/k8s"
	"github.com/cagriekin/pg-ha-agent/internal/observe"
	"github.com/cagriekin/pg-ha-agent/internal/reconcile"
)

func TestDesiredSize(t *testing.T) {
	primary := reconcile.LocalState{HasData: true, Running: true}
	standby := reconcile.LocalState{HasData: true, Running: true, InRecovery: true}
	stopped := reconcile.LocalState{HasData: true}
	boom := errors.New("boom")
	for _, tc := range []struct {
		name   string
		action reconcile.Action
		local  reconcile.LocalState
		lease  bool
		actErr error
		want   podSize
	}{
		// Raise on the Promote tick itself: the server is still in recovery, the lease is held.
		{"promote", reconcile.Promote, standby, true, nil, sizePrimary},
		{"promote that failed", reconcile.Promote, standby, true, boom, sizeKeep},
		{"stay primary", reconcile.StayPrimary, primary, true, nil, sizePrimary},
		// A primary pod recreated small by a rollout, or a paused cluster (decision NoOp):
		// read-write with the lease is the primary whatever the tick decided.
		{"read-write lease holder, any decision", reconcile.NoOp, primary, true, nil, sizePrimary},
		{"stay primary whose act failed but still serves", reconcile.StayPrimary, primary, true, boom, sizePrimary},
		{"follower", reconcile.Follow, standby, false, nil, sizeStandby},
		{"standby on a paused cluster", reconcile.NoOp, standby, false, nil, sizeStandby},
		// A demoted primary is lowered only once its server is back as a standby.
		{"read-write without the lease (being fenced)", reconcile.DemoteFence, primary, false, nil, sizeKeep},
		{"demoted, restarted as standby", reconcile.Follow, standby, false, nil, sizeStandby},
		{"stopped", reconcile.StartLocal, stopped, false, nil, sizeKeep},
		{"stopped lease holder", reconcile.StartLocal, stopped, true, nil, sizeKeep},
		{"cloning", reconcile.BootstrapClone, reconcile.LocalState{}, false, nil, sizeKeep},
		{"lease holder in recovery that releases", reconcile.ReleaseLease, standby, true, nil, sizeKeep},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got := desiredSize(reconcile.Decision{Action: tc.action}, reconcile.Observation{Local: tc.local, HoldLease: tc.lease}, tc.actErr)
			if got != tc.want {
				t.Errorf("desiredSize = %s, want %s", got, tc.want)
			}
		})
	}
}

func rq(reqCPU, reqMem, limCPU, limMem string) corev1.ResourceRequirements {
	return corev1.ResourceRequirements{
		Requests: corev1.ResourceList{corev1.ResourceCPU: resource.MustParse(reqCPU), corev1.ResourceMemory: resource.MustParse(reqMem)},
		Limits:   corev1.ResourceList{corev1.ResourceCPU: resource.MustParse(limCPU), corev1.ResourceMemory: resource.MustParse(limMem)},
	}
}

type resizeHarness struct {
	a            *agent
	cs           *fake.Clientset
	logs         *bytes.Buffer
	clock        time.Time
	big          corev1.ResourceRequirements
	small        corev1.ResourceRequirements
	usage        int64 // the container's memory usage, page cache included
	resizeErrors int   // ResizeError events the kubelet has emitted
}

func newResizeHarness(t *testing.T) *resizeHarness {
	t.Helper()
	h := &resizeHarness{
		big:   rq("200m", "1Gi", "2", "4Gi"),
		small: rq("50m", "256Mi", "500m", "512Mi"),
		logs:  &bytes.Buffer{},
		clock: time.Unix(1_700_000_000, 0),
	}
	small := h.small
	h.cs = fake.NewSimpleClientset(&corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Name: "pg-0", Namespace: "ns", ResourceVersion: "1"},
		Spec:       corev1.PodSpec{Containers: []corev1.Container{{Name: "postgresql", Resources: small}}},
		Status:     corev1.PodStatus{ContainerStatuses: []corev1.ContainerStatus{{Name: "postgresql", Resources: &small}}},
	})
	h.a = &agent{
		cfg: &config.Config{
			PodName: "pg-0", LeaseDuration: 15 * time.Second, RenewDeadline: 10 * time.Second, RetryPeriod: 2 * time.Second,
			Resize: map[string]config.ResizePair{"postgresql": {Primary: h.big, Standby: h.small}},
		},
		log:  slog.New(slog.NewTextHandler(h.logs, nil)),
		kube: k8s.NewWithClient(h.cs, "ns"),
		dcs:  &fakeDCS{leader: true},
		metr: observe.New(),
	}
	h.a.resize.now = func() time.Time { return h.clock }
	return h
}

func (h *resizeHarness) tickAsPrimary() {
	h.a.resizeTick(context.Background(), reconcile.Decision{Action: reconcile.StayPrimary},
		reconcile.Observation{Local: reconcile.LocalState{HasData: true, Running: true}, HoldLease: true}, nil)
}

func (h *resizeHarness) tickAsStandby() {
	h.a.dcs = &fakeDCS{leader: false}
	h.a.resizeTick(context.Background(), reconcile.Decision{Action: reconcile.Follow},
		reconcile.Observation{Local: reconcile.LocalState{HasData: true, Running: true, InRecovery: true}}, nil)
}

func (h *resizeHarness) count(verb string) int {
	n := 0
	for _, a := range h.cs.Actions() {
		if a.GetVerb() == verb {
			n++
		}
	}
	return n
}

// The kubelet's side: report the spec'd size as actuated, or a resize condition.
func (h *resizeHarness) kubelet(t *testing.T, actuate bool, cond *corev1.PodCondition) {
	t.Helper()
	ctx := context.Background()
	p, err := h.cs.CoreV1().Pods("ns").Get(ctx, "pg-0", metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if actuate {
		r := p.Spec.Containers[0].Resources
		p.Status.ContainerStatuses[0].Resources = &r
	}
	p.Status.Conditions = nil
	if cond != nil {
		p.Status.Conditions = []corev1.PodCondition{*cond}
	}
	if _, err := h.cs.CoreV1().Pods("ns").UpdateStatus(ctx, p, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
}

func metricsText(m *observe.Metrics) string {
	w := httptest.NewRecorder()
	m.Handler(time.Minute).ServeHTTP(w, httptest.NewRequest("GET", "/metrics", nil))
	return w.Body.String()
}

// #386: one patch to raise a small primary, no re-patch while the kubelet works on it, and
// once in effect the pod is not even read again until resizeRecheck.
func TestResizeTickRaisesOnceAndSettles(t *testing.T) {
	h := newResizeHarness(t)
	h.tickAsPrimary()
	if n := h.count("patch"); n != 1 {
		t.Fatalf("patches after first tick = %d, want 1", n)
	}
	if !strings.Contains(h.logs.String(), "state=requested") {
		t.Errorf("want a 'requested' log line, got:\n%s", h.logs)
	}
	h.tickAsPrimary() // spec matches, kubelet not done: poll, do not re-patch
	if n := h.count("patch"); n != 1 {
		t.Fatalf("re-patched while the resize was pending: %d patches", n)
	}
	if !strings.Contains(metricsText(h.a.metr), "pg_ha_agent_pod_resize_pending 1") {
		t.Error("pending gauge should be 1 while the kubelet has not actuated the size")
	}
	h.kubelet(t, true, nil)
	h.tickAsPrimary()
	out := metricsText(h.a.metr)
	if !strings.Contains(out, "pg_ha_agent_pod_sized_as_primary 1") || !strings.Contains(out, "pg_ha_agent_pod_resize_pending 0") {
		t.Errorf("gauges after actuation:\n%s", out)
	}
	gets := h.count("get")
	h.clock = h.clock.Add(30 * time.Second)
	h.tickAsPrimary()
	if h.count("get") != gets {
		t.Error("a settled size must not be re-read before resizeRecheck")
	}
	h.clock = h.clock.Add(resizeRecheck)
	h.tickAsPrimary()
	if h.count("get") != gets+1 {
		t.Error("a settled size must be re-read after resizeRecheck")
	}
	if c := strings.Count(h.logs.String(), "state=\"in effect\""); c != 1 {
		t.Errorf("'in effect' logged %d times, want once per change:\n%s", c, h.logs)
	}
}

// An Infeasible raise on the primary is an Error and the infeasible gauge, and the node is
// left serving -- nothing waits, and the patch is not hammered every tick.
func TestResizeTickInfeasibleRaiseIsReported(t *testing.T) {
	h := newResizeHarness(t)
	h.tickAsPrimary()
	h.kubelet(t, false, &corev1.PodCondition{Type: "PodResizePending", Status: corev1.ConditionTrue, Reason: k8s.ResizeInfeasible, Message: "Node didn't have enough capacity"})
	h.tickAsPrimary()
	if !strings.Contains(h.logs.String(), "level=ERROR") || !strings.Contains(h.logs.String(), "enough capacity") {
		t.Errorf("want an Error naming the kubelet's reason, got:\n%s", h.logs)
	}
	if !strings.Contains(metricsText(h.a.metr), "pg_ha_agent_pod_resize_infeasible 1") {
		t.Error("infeasible gauge should be 1")
	}
	gets, patches := h.count("get"), h.count("patch")
	h.tickAsPrimary()
	if h.count("get") != gets || h.count("patch") != patches {
		t.Error("an Infeasible resize is re-read only every resizeRecheck")
	}
}

// Lowering follows a demotion: the first standby tick asks for the small size.
func TestResizeTickLowersAStandby(t *testing.T) {
	h := newResizeHarness(t)
	h.tickAsPrimary()
	h.kubelet(t, true, nil)
	h.tickAsPrimary()
	h.tickAsStandby()
	p, _ := h.cs.CoreV1().Pods("ns").Get(context.Background(), "pg-0", metav1.GetOptions{})
	if got := p.Spec.Containers[0].Resources.Limits.Memory(); got.Cmp(resource.MustParse("512Mi")) != 0 {
		t.Errorf("standby memory limit = %s, want 512Mi", got)
	}
}

// Off without PG_HA_RESIZE: no apiserver call at all.
func TestResizeTickOffWithoutSpec(t *testing.T) {
	h := newResizeHarness(t)
	h.a.cfg.Resize = nil
	h.tickAsPrimary()
	if len(h.cs.Actions()) != 0 {
		t.Errorf("resizeTick made %d API calls with resize off", len(h.cs.Actions()))
	}
}

// Kubernetes 1.35+ refuses a resize above node allocatable at admission (403) instead of
// setting PodResizePending=Infeasible; it is the same outcome and must be reported as one.
func TestResizeTickAdmissionRefusalIsInfeasible(t *testing.T) {
	h := newResizeHarness(t)
	h.cs.PrependReactor("patch", "pods", func(a k8stesting.Action) (bool, runtime.Object, error) {
		return true, nil, apierrors.NewForbidden(schema.GroupResource{Resource: "pods"}, "pg-0",
			errors.New("node didn't have enough allocatable resources: cpu, requested: 512100, allocatable: 16000"))
	})
	h.tickAsPrimary()
	out := metricsText(h.a.metr)
	if !strings.Contains(out, "pg_ha_agent_pod_resize_infeasible 1") {
		t.Errorf("admission refusal should set the infeasible gauge:\n%s", out)
	}
	if !strings.Contains(h.logs.String(), "level=ERROR") || !strings.Contains(h.logs.String(), "state=Infeasible") {
		t.Errorf("want an Error with state=Infeasible, got:\n%s", h.logs)
	}
}

// A transient patch failure (5xx, timeout) is retried after resizeRetry, not settled on for a
// whole resizeRecheck: a fresh primary must not sit at the standby size for a minute over one
// apiserver blip. And it is not retried every tick either (#298: the tick's apiserver budget).
func TestResizeTickTransientRefusalRetriesSoon(t *testing.T) {
	h := newResizeHarness(t)
	fail := true
	h.cs.PrependReactor("patch", "pods", func(a k8stesting.Action) (bool, runtime.Object, error) {
		if fail {
			return true, nil, apierrors.NewInternalError(errors.New("etcdserver: leader changed"))
		}
		return false, nil, nil
	})
	h.tickAsPrimary()
	if strings.Contains(h.logs.String(), "level=ERROR") {
		t.Errorf("a transient failure is not the primary-cannot-be-raised Error:\n%s", h.logs)
	}
	gets := h.count("get")
	h.tickAsPrimary()
	if h.count("get") != gets {
		t.Error("a transient failure must not be retried on the very next tick")
	}
	fail = false
	h.clock = h.clock.Add(resizeRetry)
	h.tickAsPrimary()
	p, _ := h.cs.CoreV1().Pods("ns").Get(context.Background(), "pg-0", metav1.GetOptions{})
	if got := p.Spec.Containers[0].Resources.Limits.Memory(); got.Cmp(resource.MustParse("4Gi")) != 0 {
		t.Errorf("after resizeRetry the raise should be retried; memory limit = %s, want 4Gi", got)
	}
}

// A Promote whose act() returned nil because the lease lapsed before pg_promote must not
// raise the pod: it is still a standby, and the raise would only be undone a tick later.
func TestResizeTickNoRaiseWithoutTheLease(t *testing.T) {
	h := newResizeHarness(t)
	h.a.dcs = &fakeDCS{leader: false}
	h.a.resizeTick(context.Background(), reconcile.Decision{Action: reconcile.Promote},
		reconcile.Observation{Local: reconcile.LocalState{HasData: true, Running: true, InRecovery: true}, HoldLease: true}, nil)
	if n := h.count("patch"); n != 0 {
		t.Errorf("raised a pod that no longer holds the lease: %d patches", n)
	}
}

// A Deferred raise is polled every resizeRetry, not on every tick for as long as the node is full.
func TestResizeTickDeferredBacksOff(t *testing.T) {
	h := newResizeHarness(t)
	h.tickAsPrimary()
	h.kubelet(t, false, &corev1.PodCondition{Type: "PodResizePending", Status: corev1.ConditionTrue, Reason: k8s.ResizeDeferred})
	h.tickAsPrimary()
	gets := h.count("get")
	h.tickAsPrimary()
	if h.count("get") != gets {
		t.Error("a Deferred resize must not be re-read on the very next tick")
	}
	h.clock = h.clock.Add(resizeRetry)
	h.tickAsPrimary()
	if h.count("get") != gets+1 {
		t.Error("a Deferred resize must be re-read after resizeRetry")
	}
}

// A tick or two of role flux on a primary stuck Infeasible leaves the gauges alone (each zero
// would restart the alerts' `for:` window); flux that lasts resizeRecheck clears them.
func TestResizeTickFluxHoldsGaugesUntilRecheck(t *testing.T) {
	h := newResizeHarness(t)
	h.tickAsPrimary()
	h.kubelet(t, false, &corev1.PodCondition{Type: "PodResizePending", Status: corev1.ConditionTrue, Reason: k8s.ResizeInfeasible, Message: "Node didn't have enough capacity"})
	h.tickAsPrimary()
	flux := func() {
		h.a.resizeTick(context.Background(), reconcile.Decision{Action: reconcile.StartLocal},
			reconcile.Observation{Local: reconcile.LocalState{HasData: true}, HoldLease: true}, nil)
	}
	h.clock = h.clock.Add(5 * time.Second)
	flux()
	if !strings.Contains(metricsText(h.a.metr), "pg_ha_agent_pod_resize_infeasible 1") {
		t.Fatal("one flux tick must not clear the infeasible gauge")
	}
	h.clock = h.clock.Add(5 * time.Second)
	h.tickAsPrimary() // back to primary: the flux run ends
	h.clock = h.clock.Add(5 * time.Second)
	flux()
	h.clock = h.clock.Add(resizeRecheck - time.Second)
	flux()
	if !strings.Contains(metricsText(h.a.metr), "pg_ha_agent_pod_resize_infeasible 1") {
		t.Fatal("a new flux run must restart the clock, not inherit the previous one")
	}
	h.clock = h.clock.Add(time.Second)
	flux()
	if !strings.Contains(metricsText(h.a.metr), "pg_ha_agent_pod_resize_infeasible 0") {
		t.Error("flux lasting resizeRecheck must clear the gauges")
	}
}

// syncKubelet is one kubelet pod sync, as validateMemoryResizeAction (Kubernetes 1.34+) does
// it: a memory limit below the one in effect and at or below current usage is refused before
// anything is actuated, on the PodResizeInProgress condition with reason Error, and again on
// every later sync. The message carries the usage, so each sync that reads a different usage
// is another condition update and another ResizeError event. Any other spec is actuated and
// clears the condition.
func (h *resizeHarness) syncKubelet(t *testing.T) {
	t.Helper()
	p := h.pod(t)
	spec := p.Spec.Containers[0].Resources
	limit, actual := spec.Limits.Memory(), p.Status.ContainerStatuses[0].Resources.Limits.Memory()
	if limit.Cmp(*actual) < 0 && h.usage >= limit.Value() {
		h.usage += 4096
		h.resizeErrors++
		p.Status.Conditions = []corev1.PodCondition{{Type: "PodResizeInProgress", Status: corev1.ConditionTrue, Reason: "Error",
			Message: fmt.Sprintf("cannot decrease memory limits: [attempting to set pod memory limit (%d) below current usage (%d), attempting to set container \"postgresql\" memory limit (%d) below current usage (%d)]", limit.Value(), h.usage, limit.Value(), h.usage)}}
	} else {
		p.Status.ContainerStatuses[0].Resources = spec.DeepCopy()
		p.Status.Conditions = nil
	}
	rv, err := strconv.Atoi(p.ResourceVersion)
	if err != nil {
		t.Fatal(err)
	}
	p.ResourceVersion = strconv.Itoa(rv + 1)
	if _, err := h.cs.CoreV1().Pods("ns").UpdateStatus(context.Background(), p, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
}

func (h *resizeHarness) pod(t *testing.T) *corev1.Pod {
	t.Helper()
	p, err := h.cs.CoreV1().Pods("ns").Get(context.Background(), "pg-0", metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	return p
}

// runStandby runs the standby's ticks for d, 5s apart, with a kubelet sync after each.
func (h *resizeHarness) runStandby(t *testing.T, d time.Duration) {
	t.Helper()
	for end := h.clock.Add(d); h.clock.Before(end); h.clock = h.clock.Add(5 * time.Second) {
		h.tickAsStandby()
		h.syncKubelet(t)
	}
}

func (h *resizeHarness) wantSpec(t *testing.T, when string, want corev1.ResourceRequirements) {
	t.Helper()
	got := h.pod(t).Spec.Containers[0].Resources
	for _, r := range []corev1.ResourceName{corev1.ResourceCPU, corev1.ResourceMemory} {
		gr, wr, gl, wl := got.Requests[r], want.Requests[r], got.Limits[r], want.Limits[r]
		if gr.Cmp(wr) != 0 || gl.Cmp(wl) != 0 {
			t.Fatalf("%s: %s = %s/%s (request/limit), want %s/%s", when, r, &gr, &gl, &wr, &wl)
		}
	}
}

func (h *resizeHarness) wantGauges(t *testing.T, when string, pending, held int) {
	t.Helper()
	out := metricsText(h.a.metr)
	for _, l := range []string{
		fmt.Sprintf("\npg_ha_agent_pod_resize_pending %d\n", pending),
		fmt.Sprintf("\npg_ha_agent_pod_resize_memory_held %d\n", held),
	} {
		if !strings.Contains(out, l) {
			t.Fatalf("%s: metrics lack %q", when, strings.TrimSpace(l))
		}
	}
}

// newDemotedHarness is a pod that ran as the primary, at the primary size, with more memory in
// use (4Gi limit, 3Gi used) than the standby's 512Mi limit. held is the size it settles on.
func newDemotedHarness(t *testing.T) (h *resizeHarness, held corev1.ResourceRequirements) {
	t.Helper()
	h = newResizeHarness(t)
	h.tickAsPrimary()
	h.syncKubelet(t)
	h.tickAsPrimary()
	h.usage = 3 << 30
	return h, rq("50m", "256Mi", "500m", "4Gi")
}

// A standby whose usage is above its memory limit: the kubelet refuses the decrease on every
// sync, so after a few minutes the agent asks for the standby size with the memory limit in
// effect, which the kubelet actuates, and the refusals end.
func TestResizeTickHoldsTheMemoryLimitTheKubeletWillNotLower(t *testing.T) {
	h, held := newDemotedHarness(t)
	h.runStandby(t, 2*time.Minute)
	h.wantSpec(t, "a refusal that may still clear", h.small)
	h.wantGauges(t, "while the decrease is refused", 1, 0)
	h.runStandby(t, 2*time.Minute)
	h.wantSpec(t, "after minutes of refusals", held)
	h.wantGauges(t, "once held", 0, 1)
	if n := strings.Count(h.logs.String(), "cannot decrease memory limits"); n > 2 {
		t.Errorf("the refusal, whose message changes with the usage, was logged %d times:\n%s", n, h.logs)
	}
	errs, patches := h.resizeErrors, h.count("patch")
	h.runStandby(t, 20*time.Minute)
	if h.resizeErrors != errs || h.count("patch") != patches {
		t.Errorf("held: %d more ResizeErrors, %d more patches, want none", h.resizeErrors-errs, h.count("patch")-patches)
	}
}

// The agent's timers are in memory: a fresh process that finds its pod already refused holds
// the limit all the same.
func TestResizeTickHoldsAPodFoundAlreadyRefused(t *testing.T) {
	h, held := newDemotedHarness(t)
	h.runStandby(t, time.Minute)
	now := h.a.resize.now
	h.a.resize = resizeState{now: now}
	h.runStandby(t, 4*time.Minute)
	h.wantSpec(t, "after a restart", held)
	h.wantGauges(t, "after a restart", 0, 1)
}

// While held, the lower limit is tried again at growing intervals, each try costing a refusal
// or two rather than minutes of them, and it is applied once the usage has fallen.
func TestResizeTickRetriesTheLowerLimitOnAGrowingBackoff(t *testing.T) {
	h, held := newDemotedHarness(t)
	var tries []time.Time
	h.cs.PrependReactor("patch", "pods", func(a k8stesting.Action) (bool, runtime.Object, error) {
		if strings.Contains(string(a.(k8stesting.PatchAction).GetPatch()), `"memory":"512Mi"`) {
			tries = append(tries, h.clock)
		}
		return false, nil, nil
	})
	h.runStandby(t, 5*time.Minute)
	errs := h.resizeErrors
	h.runStandby(t, 48*time.Hour)
	h.wantSpec(t, "after two days", held)
	h.wantGauges(t, "after two days", 0, 1)
	if len(tries) < 5 || len(tries) > 14 {
		t.Fatalf("lower limit asked for %d times in two days, want a handful", len(tries))
	}
	if n, max := h.resizeErrors-errs, 4*len(tries); n > max {
		t.Errorf("%d ResizeErrors over %d tries, want at most %d", n, len(tries), max)
	}
	for i := 2; i < len(tries); i++ {
		if prev, gap := tries[i-1].Sub(tries[i-2]), tries[i].Sub(tries[i-1]); gap < prev-5*time.Minute {
			t.Errorf("try %d came %s after the last one, the gap before it was %s: the backoff must not shrink", i, gap, prev)
		}
	}
	h.usage = 100 << 20
	h.runStandby(t, 9*time.Hour)
	h.wantSpec(t, "once the usage has fallen", h.small)
	h.wantGauges(t, "once the usage has fallen", 0, 0)
}

// A promotion while the limit is held raises the pod on that very tick, and a later demotion
// starts over.
func TestResizeTickPromotionWhileHeldRaisesAtOnce(t *testing.T) {
	h, held := newDemotedHarness(t)
	h.runStandby(t, 5*time.Minute)
	h.wantSpec(t, "before the promotion", held)
	h.a.dcs = &fakeDCS{leader: true}
	h.a.resizeTick(context.Background(), reconcile.Decision{Action: reconcile.Promote},
		reconcile.Observation{Local: reconcile.LocalState{HasData: true, Running: true, InRecovery: true}, HoldLease: true}, nil)
	h.wantSpec(t, "on the promotion tick", h.big)
	h.syncKubelet(t)
	h.tickAsPrimary()
	h.wantGauges(t, "as the primary", 0, 0)
	h.runStandby(t, time.Minute)
	h.wantSpec(t, "demoted again", h.small)
}

// The lease can arrive between the read and the patch (leader election runs on its own
// goroutine): a pod that holds it is not lowered.
func TestResizeTickDoesNotLowerAPodThatJustTookTheLease(t *testing.T) {
	for _, tc := range []struct {
		name string
		run  time.Duration
	}{
		{"the first lowering", 0},
		{"the hold", 2 * time.Minute},
	} {
		t.Run(tc.name, func(t *testing.T) {
			h, _ := newDemotedHarness(t)
			h.runStandby(t, tc.run)
			patches := h.count("patch")
			h.clock = h.clock.Add(5 * time.Minute)
			lease := &fakeDCS{}
			h.cs.PrependReactor("get", "pods", func(k8stesting.Action) (bool, runtime.Object, error) {
				lease.leader = true
				return false, nil, nil
			})
			h.a.dcs = lease
			h.a.resizeTick(context.Background(), reconcile.Decision{Action: reconcile.Follow},
				reconcile.Observation{Local: reconcile.LocalState{HasData: true, Running: true, InRecovery: true}}, nil)
			if n := h.count("patch") - patches; n != 0 {
				t.Errorf("patched a pod that holds the lease %d times", n)
			}
		})
	}
}

// The hold is computed from the limit that was read, so it is conditional on that read; and a
// hold the apiserver will not take -- a conflict, an outage, a refusal -- is retried on a
// growing, bounded backoff, with the pending gauge left at 1 for the stuck-resize alert.
func TestResizeTickHoldFailuresBackOff(t *testing.T) {
	gr := schema.GroupResource{Resource: "pods"}
	for _, tc := range []struct {
		name string
		err  error
	}{
		{"conflict", apierrors.NewConflict(gr, "pg-0", errors.New("the object has been modified"))},
		{"apiserver error", apierrors.NewInternalError(errors.New("etcdserver: leader changed"))},
		{"refused", apierrors.NewForbidden(gr, "pg-0", errors.New("maximum memory limit to request ratio per Container is 4"))},
	} {
		t.Run(tc.name, func(t *testing.T) {
			h, held := newDemotedHarness(t)
			var tries int
			fail := true
			h.cs.PrependReactor("patch", "pods", func(a k8stesting.Action) (bool, runtime.Object, error) {
				body := string(a.(k8stesting.PatchAction).GetPatch())
				if !strings.Contains(body, `"memory":"4Gi"`) {
					return false, nil, nil
				}
				if !strings.Contains(body, `"resourceVersion":"`) {
					t.Errorf("the hold is not conditional on the pod that was read: %s", body)
				}
				tries++
				return fail, nil, tc.err
			})
			h.runStandby(t, time.Hour+4*time.Minute)
			if tries < 5 || tries > 12 {
				t.Errorf("hold tried %d times in an hour, want a growing backoff", tries)
			}
			h.wantGauges(t, "while the hold fails", 1, 0)
			fail = false
			h.runStandby(t, 11*time.Minute)
			h.wantSpec(t, "once the apiserver takes it", held)
		})
	}
}

// loseHoldReplies has the apiserver commit every hold and then lose the reply.
func (h *resizeHarness) loseHoldReplies() {
	apply := k8stesting.ObjectReaction(h.cs.Tracker())
	h.cs.PrependReactor("patch", "pods", func(a k8stesting.Action) (bool, runtime.Object, error) {
		if !strings.Contains(string(a.(k8stesting.PatchAction).GetPatch()), `"resourceVersion":"`) {
			return false, nil, nil
		}
		if _, _, err := apply(a); err != nil {
			return true, nil, err
		}
		return true, nil, context.DeadlineExceeded
	})
}

// runUntilHoldLost runs a standby whose hold replies are lost up to the first lost one.
func (h *resizeHarness) runUntilHoldLost(t *testing.T, held corev1.ResourceRequirements) {
	t.Helper()
	h.loseHoldReplies()
	for i := 0; i < 120 && !strings.Contains(h.logs.String(), "memory hold failed"); i++ {
		h.runStandby(t, 5*time.Second)
	}
	h.wantSpec(t, "committed with the reply lost", held)
	h.wantGauges(t, "with the reply lost", 1, 0)
}

// A hold the apiserver committed but whose reply was lost is taken over at the next read: the
// lower limit is asked for again on the hold's growing interval, not at once.
func TestResizeTickAdoptsAHoldWhoseReplyWasLost(t *testing.T) {
	h, held := newDemotedHarness(t)
	var tries []time.Time
	h.cs.PrependReactor("patch", "pods", func(a k8stesting.Action) (bool, runtime.Object, error) {
		if strings.Contains(string(a.(k8stesting.PatchAction).GetPatch()), `"memory":"512Mi"`) {
			tries = append(tries, h.clock)
		}
		return false, nil, nil
	})
	h.runUntilHoldLost(t, held)
	h.runStandby(t, 20*time.Minute)
	h.wantSpec(t, "20 minutes later", held)
	h.wantGauges(t, "20 minutes later", 0, 1)
	if len(tries) != 1 {
		t.Fatalf("lower limit asked for %d times, want only the first lowering", len(tries))
	}
	h.runStandby(t, 4*time.Hour)
	if len(tries) != 4 {
		t.Fatalf("lower limit asked for %d times in 4h20m, want 4 (after about 30m, 1h and 2h of holding): %v", len(tries), tries)
	}
	h.wantSpec(t, "after the retries", held)
	h.wantGauges(t, "after the retries", 0, 1)
}

// A promotion right after the lost reply raises the pod on that tick, and nothing of the hold
// is left for the next demotion.
func TestResizeTickPromotionAfterALostHoldReplyRaisesAtOnce(t *testing.T) {
	h, held := newDemotedHarness(t)
	h.runUntilHoldLost(t, held)
	h.a.dcs = &fakeDCS{leader: true}
	h.a.resizeTick(context.Background(), reconcile.Decision{Action: reconcile.Promote},
		reconcile.Observation{Local: reconcile.LocalState{HasData: true, Running: true, InRecovery: true}, HoldLease: true}, nil)
	h.wantSpec(t, "on the promotion tick", h.big)
	h.syncKubelet(t)
	h.tickAsPrimary()
	h.wantGauges(t, "as the primary", 0, 0)
	h.runStandby(t, time.Minute)
	h.wantSpec(t, "demoted again", h.small)
	h.wantGauges(t, "demoted again", 1, 0)
}

// A spec that is not the attempted hold is not taken for one, then or later.
func TestResizeTickDropsALostHoldTheSpecDoesNotShow(t *testing.T) {
	h, held := newDemotedHarness(t)
	h.runUntilHoldLost(t, held)
	setSpec := func(r corev1.ResourceRequirements) {
		p := h.pod(t)
		p.Spec.Containers[0].Resources = r
		if _, err := h.cs.CoreV1().Pods("ns").Update(context.Background(), p, metav1.UpdateOptions{}); err != nil {
			t.Fatal(err)
		}
	}
	setSpec(rq("50m", "256Mi", "750m", "4Gi"))
	h.runStandby(t, 20*time.Second)
	h.wantSpec(t, "after another writer's change", h.small)
	setSpec(held)
	h.runStandby(t, resizeRetry+5*time.Second)
	h.wantSpec(t, "with the dropped hold's size written by another writer", h.small)
}

// Another writer that brought the limit in effect down to the standby's leaves nothing to hold.
func TestResizeTickEndsAHoldAnotherWriterMadeNeedless(t *testing.T) {
	h, held := newDemotedHarness(t)
	h.runStandby(t, 4*time.Minute)
	h.wantSpec(t, "after minutes of refusals", held)
	h.usage = 100 << 20
	p := h.pod(t)
	p.Spec.Containers[0].Resources = h.small
	if _, err := h.cs.CoreV1().Pods("ns").Update(context.Background(), p, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
	h.syncKubelet(t)
	h.runStandby(t, 2*resizeRecheck)
	h.wantSpec(t, "after another writer's change", h.small)
	h.wantGauges(t, "with the standby limit in effect", 0, 0)
}

// An unreachable apiserver is asked less and less often by a standby; a primary waiting on its
// raise keeps the short retry.
func TestResizeTickUnreadablePodBacksOff(t *testing.T) {
	for _, tc := range []struct {
		name     string
		tick     func(*resizeHarness)
		min, max int
	}{
		{"standby", (*resizeHarness).tickAsStandby, 5, 12},
		{"primary", (*resizeHarness).tickAsPrimary, 200, 245},
	} {
		t.Run(tc.name, func(t *testing.T) {
			h := newResizeHarness(t)
			tc.tick(h)
			h.cs.PrependReactor("get", "pods", func(k8stesting.Action) (bool, runtime.Object, error) {
				return true, nil, errors.New("dial tcp: i/o timeout")
			})
			for i := 0; i < 720; i++ {
				tc.tick(h)
				h.clock = h.clock.Add(5 * time.Second)
			}
			if n := h.count("get"); n < tc.min || n > tc.max {
				t.Errorf("%d reads in an hour, want %d to %d", n, tc.min, tc.max)
			}
		})
	}
}

// An ex-primary not lowered yet holds room the new primary's raise may be waiting for, so it is
// lowered soon after an apiserver outage ends, however long the outage was.
func TestResizeTickLowersAnExPrimarySoonAfterAnOutage(t *testing.T) {
	for _, verb := range []string{"get", "patch"} {
		t.Run(verb, func(t *testing.T) {
			// A standby already lowered once, then promoted: the raise has to bring the short retry back.
			h := newResizeHarness(t)
			h.runStandby(t, time.Minute)
			h.a.dcs = &fakeDCS{leader: true}
			h.tickAsPrimary()
			h.syncKubelet(t)
			h.tickAsPrimary()
			h.usage = 3 << 30
			down := true
			h.cs.PrependReactor(verb, "pods", func(k8stesting.Action) (bool, runtime.Object, error) {
				return down, nil, apierrors.NewInternalError(errors.New("etcdserver: no leader"))
			})
			for i := 0; i < 96; i++ {
				h.tickAsStandby()
				h.clock = h.clock.Add(5 * time.Second)
			}
			down = false
			h.wantSpec(t, "during the outage", h.big)
			h.runStandby(t, resizeRetry+5*time.Second)
			h.wantSpec(t, "after the outage", h.small)
		})
	}
}

// Only a refused memory decrease is held: any other resize error says nothing about usage.
func TestResizeTickOtherResizeErrorsAreNotHeld(t *testing.T) {
	h, _ := newDemotedHarness(t)
	h.tickAsStandby()
	h.kubelet(t, false, &corev1.PodCondition{Type: "PodResizeInProgress", Status: corev1.ConditionTrue, Reason: "Error", Message: "unable to get pod cgroup memory config"})
	for i := 0; i < 120; i++ {
		h.clock = h.clock.Add(5 * time.Second)
		h.tickAsStandby()
	}
	h.wantSpec(t, "after ten minutes of another error", h.small)
	h.wantGauges(t, "after ten minutes of another error", 1, 0)
}
