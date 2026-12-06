package k8s

import (
	"context"
	"strings"
	"testing"

	appsv1 "k8s.io/api/apps/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/fake"
)

func TestStatefulSetReplicasReadsSpecReplicas(t *testing.T) {
	n := int32(3)
	cs := fake.NewSimpleClientset(&appsv1.StatefulSet{
		ObjectMeta: metav1.ObjectMeta{Name: "pg", Namespace: ns},
		Spec:       appsv1.StatefulSetSpec{Replicas: &n},
	})
	got, err := NewWithClient(cs, ns).StatefulSetReplicas(context.Background(), "pg")
	if err != nil || got != 3 {
		t.Fatalf("got %d, %v; want 3", got, err)
	}
}

// An unset spec.replicas is the API default of one, not zero: zero would make the agent
// probe no peers and pre-create no slots on a StatefulSet that does have a pod.
func TestStatefulSetReplicasNilMeansOne(t *testing.T) {
	cs := fake.NewSimpleClientset(&appsv1.StatefulSet{
		ObjectMeta: metav1.ObjectMeta{Name: "pg", Namespace: ns},
	})
	got, err := NewWithClient(cs, ns).StatefulSetReplicas(context.Background(), "pg")
	if err != nil || got != 1 {
		t.Fatalf("got %d, %v; want 1", got, err)
	}
}

// A missing StatefulSet (or a denied Get) is an error the caller falls back on, named so
// the log says which object could not be read.
func TestStatefulSetReplicasMissingIsAnError(t *testing.T) {
	_, err := NewWithClient(fake.NewSimpleClientset(), ns).StatefulSetReplicas(context.Background(), "pg")
	if err == nil || !strings.Contains(err.Error(), "get statefulset pg") {
		t.Fatalf("err = %v; want a named get error", err)
	}
}

// settled is false while the controller has not observed the latest spec: updateRevision then
// still names the previous template.
func TestStatefulSetUpdateRevision(t *testing.T) {
	mk := func(gen, observed int64) *appsv1.StatefulSet {
		return &appsv1.StatefulSet{
			ObjectMeta: metav1.ObjectMeta{Name: "pg", Namespace: ns, Generation: gen},
			Status:     appsv1.StatefulSetStatus{UpdateRevision: "pg-abc", ObservedGeneration: observed},
		}
	}
	rev, settled, err := NewWithClient(fake.NewSimpleClientset(mk(2, 2)), ns).StatefulSetUpdateRevision(context.Background(), "pg")
	if err != nil || rev != "pg-abc" || !settled {
		t.Fatalf("got %q, %t, %v; want pg-abc, true", rev, settled, err)
	}
	_, settled, err = NewWithClient(fake.NewSimpleClientset(mk(3, 2)), ns).StatefulSetUpdateRevision(context.Background(), "pg")
	if err != nil || settled {
		t.Fatalf("got settled=%t, %v; want false while observedGeneration lags", settled, err)
	}
	if _, _, err := NewWithClient(fake.NewSimpleClientset(), ns).StatefulSetUpdateRevision(context.Background(), "pg"); err == nil {
		t.Fatal("a missing StatefulSet must be an error")
	}
}
