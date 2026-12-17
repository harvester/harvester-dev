package cluster

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
)

// These tests use a fake objectClient and a stub ssh runner; they contact no
// cluster or node.

const testMachine = "custom-6a1b2c3d4e5f"

const (
	journalRestorecon = `Dec 15 03:12:01 node1 rancher-system-agent[4100]: level=info msg="[Applyinator] Running command: sh [-c run.sh]"
Dec 15 03:12:40 node1 rancher-system-agent[4100]: level=info msg="[f1d3:run.sh] restorecon: Could not set context for /var/lib/rancher/rke2/agent/containerd/io.containerd.snapshotter.v1.overlayfs/snapshots/57:  No such file or directory"
Dec 15 03:12:41 node1 rancher-system-agent[4100]: level=error msg="[Applyinator] Command sh [-c run.sh] finished with err: <nil> and exit code: 255"
`
	journalOther = `Dec 15 03:12:01 node1 rancher-system-agent[4100]: level=info msg="[Applyinator] Running command: sh [-c run.sh]"
Dec 15 03:12:40 node1 rancher-system-agent[4100]: level=info msg="[f1d3:run.sh] curl: (6) Could not resolve host: example.invalid"
Dec 15 03:12:41 node1 rancher-system-agent[4100]: level=error msg="[Applyinator] Command sh [-c run.sh] finished with err: <nil> and exit code: 1"
`
	// an earlier run had the restorecon error, the last run exited 255
	// for another reason
	journalStale = journalRestorecon + `Dec 15 03:20:01 node1 rancher-system-agent[4100]: level=info msg="[Applyinator] Running command: sh [-c run.sh]"
Dec 15 03:20:30 node1 rancher-system-agent[4100]: level=info msg="[a9b8:run.sh] something else broke"
Dec 15 03:20:31 node1 rancher-system-agent[4100]: level=error msg="[Applyinator] Command sh [-c run.sh] finished with err: <nil> and exit code: 255"
`
)

const planErrorFull = "error applying plan -- check rancher-system-agent.service and rke2-server.service logs on node for more information"

type fakeObjects struct {
	objects map[string]*unstructured.Unstructured
	patches []string
	gets    int
}

func objKey(gvr schema.GroupVersionResource, ns, name string) string {
	return fmt.Sprintf("%s/%s/%s/%s/%s", gvr.Group, gvr.Version, gvr.Resource, ns, name)
}

func (f *fakeObjects) Get(_ context.Context, gvr schema.GroupVersionResource, ns, name string) (*unstructured.Unstructured, error) {
	f.gets++
	o, ok := f.objects[objKey(gvr, ns, name)]
	if !ok {
		return nil, fmt.Errorf("%s %s/%s not found", gvr.Resource, ns, name)
	}
	return o.DeepCopy(), nil
}

// MergePatch applies data and checks metadata.resourceVersion like the API
// server does, then bumps it.
func (f *fakeObjects) MergePatch(_ context.Context, gvr schema.GroupVersionResource, ns, name string, patch []byte) error {
	f.patches = append(f.patches, string(patch))
	o, ok := f.objects[objKey(gvr, ns, name)]
	if !ok {
		return errors.New("not found")
	}
	var p struct {
		Metadata struct {
			ResourceVersion string `json:"resourceVersion"`
		} `json:"metadata"`
		Data map[string]string `json:"data"`
	}
	if err := json.Unmarshal(patch, &p); err != nil {
		return err
	}
	if p.Metadata.ResourceVersion != "" && p.Metadata.ResourceVersion != o.GetResourceVersion() {
		return errors.New("conflict")
	}
	for k, v := range p.Data {
		_ = unstructured.SetNestedField(o.Object, v, "data", k)
	}
	o.SetResourceVersion(o.GetResourceVersion() + "1")
	return nil
}

func (f *fakeObjects) put(gvr schema.GroupVersionResource, obj map[string]any) {
	u := &unstructured.Unstructured{Object: obj}
	f.objects[objKey(gvr, u.GetNamespace(), u.GetName())] = u
}

func (f *fakeObjects) planState(t *testing.T) string {
	t.Helper()
	o := f.objects[objKey(secretGVR, fleetLocalNamespace, testMachine+"-machine-plan")]
	enc, _, _ := unstructured.NestedString(o.Object, "data", planStateKey)
	b, err := base64.StdEncoding.DecodeString(enc)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func meta(name string) map[string]any {
	return map[string]any{"name": name, "namespace": fleetLocalNamespace, "resourceVersion": "4242"}
}

func clusterObj(status, message string) map[string]any {
	return map[string]any{
		"apiVersion": "provisioning.cattle.io/v1", "kind": "Cluster", "metadata": meta(localClusterName),
		"status": map[string]any{"conditions": []any{
			map[string]any{"type": "Ready", "status": "False", "message": message},
			map[string]any{"type": "Provisioned", "status": status, "message": message},
		}},
	}
}

func machineObj(appliedStatus, appliedMessage string, v1beta2 bool) map[string]any {
	conds := []any{
		map[string]any{"type": "Ready", "status": "True"},
		map[string]any{"type": "PlanApplied", "status": appliedStatus, "reason": "Error", "message": appliedMessage},
	}
	status := map[string]any{"nodeRef": map[string]any{"name": "node1"}}
	if v1beta2 {
		status["conditions"] = []any{map[string]any{"type": "Available", "status": "False"}}
		status["deprecated"] = map[string]any{"v1beta1": map[string]any{"conditions": conds}}
	} else {
		status["conditions"] = conds
	}
	return map[string]any{
		"apiVersion": "cluster.x-k8s.io/v1beta1", "kind": "Machine", "metadata": meta(testMachine),
		"spec":   map[string]any{"bootstrap": map[string]any{"configRef": map[string]any{"kind": "RKEBootstrap", "name": testMachine}}},
		"status": status,
	}
}

func secretObj(state string) map[string]any {
	return map[string]any{
		"apiVersion": "v1", "kind": "Secret", "type": machinePlanSecretType, "metadata": meta(testMachine + "-machine-plan"),
		"data": map[string]any{
			"plan":       base64.StdEncoding.EncodeToString([]byte(`{"instructions":[]}`)),
			planStateKey: base64.StdEncoding.EncodeToString([]byte(state)),
		},
	}
}

type scenario struct {
	clusterStatus  string
	clusterMessage string
	appliedStatus  string
	appliedMessage string
	v1beta2        bool
	planState      string
	journal        string // "" means ssh fails
}

func stuck(journal string) scenario {
	return scenario{
		clusterStatus:  "Unknown",
		clusterMessage: "configuring bootstrap node(s) " + testMachine + ": " + planErrorFull,
		appliedStatus:  "False",
		appliedMessage: planErrorFull,
		planState:      "failed",
		journal:        journal,
	}
}

type harness struct {
	objs  *fakeObjects
	w     *bootstrapPlanWatcher
	logs  []string
	sshes [][]string
	clock time.Time
}

func newHarness(t *testing.T, sc scenario, retry bool) *harness {
	h := &harness{objs: &fakeObjects{objects: map[string]*unstructured.Unstructured{}}, clock: time.Date(2026, 12, 17, 8, 0, 0, 0, time.UTC)}
	h.objs.put(provisioningClusterGVR, clusterObj(sc.clusterStatus, sc.clusterMessage))
	h.objs.put(capiMachineGVRs[0], machineObj(sc.appliedStatus, sc.appliedMessage, sc.v1beta2))
	h.objs.put(secretGVR, secretObj(sc.planState))

	h.w = newBootstrapPlanWatcher(h.objs, func(format string, args ...any) {
		msg := fmt.Sprintf(format, args...)
		h.logs = append(h.logs, msg)
		t.Log(msg)
	})
	h.w.retry = retry
	h.w.sshConfig = "/state/ssh_config"
	h.w.now = func() time.Time { return h.clock }
	h.w.githubActions = false
	h.w.run = func(_ context.Context, name string, args ...string) ([]byte, error) {
		h.sshes = append(h.sshes, append([]string{name}, args...))
		if sc.journal == "" {
			return []byte("ssh: connect to host node1 port 22: Connection refused"), errors.New("exit status 255")
		}
		return []byte(sc.journal), nil
	}
	return h
}

// poll runs Check n times, 30s apart like the node wait, and returns the
// first error.
func (h *harness) poll(n int) (int, error) {
	for i := 1; i <= n; i++ {
		if err := h.w.Check(context.Background()); err != nil {
			return i, err
		}
		h.clock = h.clock.Add(30 * time.Second)
	}
	return n, nil
}

func (h *harness) logged(s string) bool {
	for _, l := range h.logs {
		if strings.Contains(l, s) {
			return true
		}
	}
	return false
}

// a reset moves plan-state on; make the plan fail again like the agent
// would on a second race
func (h *harness) failAgain() {
	h.objs.put(secretGVR, secretObj("failed"))
}

func TestBootstrapPlanConfirmedReset(t *testing.T) {
	for _, v1beta2 := range []bool{false, true} {
		t.Run(fmt.Sprintf("v1beta2=%v", v1beta2), func(t *testing.T) {
			sc := stuck(journalRestorecon)
			sc.v1beta2 = v1beta2
			h := newHarness(t, sc, true)
			if _, err := h.poll(1); err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if len(h.objs.patches) != 1 {
				t.Fatalf("want 1 patch, got %d", len(h.objs.patches))
			}
			want := `{"data":{"plan-state":"` + base64.StdEncoding.EncodeToString([]byte("pending")) + `"},"metadata":{"resourceVersion":"4242"}}`
			if h.objs.patches[0] != want {
				t.Errorf("patch = %s, want %s", h.objs.patches[0], want)
			}
			if got := h.objs.planState(t); got != "pending" {
				t.Errorf("plan-state = %q, want pending", got)
			}
			for _, s := range []string{
				"DETECTED stuck bootstrap plan: machine " + testMachine,
				"confirms the restorecon/exit 255 signature",
				"exit code: 255",
				"RESET plan of bootstrap machine " + testMachine + " at 2026-12-17T08:00:00Z",
				bootstrapPlanIssueURL,
			} {
				if !h.logged(s) {
					t.Errorf("log does not contain %q", s)
				}
			}
			wantSSH := []string{"ssh", "-F", "/state/ssh_config", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "node1",
				"sudo journalctl -u rancher-system-agent --no-pager -n 1000"}
			if len(h.sshes) != 1 || strings.Join(h.sshes[0], " ") != strings.Join(wantSSH, " ") {
				t.Errorf("ssh calls = %q, want %q", h.sshes, wantSSH)
			}
			// pending now: later polls must not act
			if _, err := h.poll(10); err != nil {
				t.Fatalf("unexpected error after reset: %v", err)
			}
			if len(h.objs.patches) != 1 {
				t.Errorf("want 1 patch after reset, got %d", len(h.objs.patches))
			}
		})
	}
}

func TestBootstrapPlanFailsFast(t *testing.T) {
	tests := []struct {
		name    string
		journal string
		retry   bool
		want    string
	}{
		{"flag off", journalRestorecon, false, "the reset is disabled"},
		{"signature missing", journalOther, true, "signature is missing"},
		{"stale signature", journalStale, true, "signature is missing"},
		{"journal unreachable", "", true, "signature is unreadable"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			h := newHarness(t, stuck(tt.journal), tt.retry)
			n, err := h.poll(10)
			if err == nil {
				t.Fatal("want an error, got none")
			}
			if n != 3 {
				t.Errorf("failed on poll %d, want 3", n)
			}
			for _, s := range []string{testMachine, bootstrapPlanIssueURL, tt.want} {
				if !strings.Contains(err.Error(), s) {
					t.Errorf("error %q does not contain %q", err, s)
				}
			}
			if len(h.objs.patches) != 0 {
				t.Errorf("want no patch, got %q", h.objs.patches)
			}
			if got := h.objs.planState(t); got != "failed" {
				t.Errorf("plan-state = %q, want failed", got)
			}
		})
	}
}

func TestBootstrapPlanStuckMustPersist(t *testing.T) {
	h := newHarness(t, stuck(journalRestorecon), false)
	if _, err := h.poll(2); err != nil {
		t.Fatalf("failed before 3 polls: %v", err)
	}
	// Rancher writes a new plan: the count starts over
	h.objs.put(secretGVR, secretObj("pending"))
	if _, err := h.poll(1); err != nil {
		t.Fatal(err)
	}
	h.failAgain()
	if n, err := h.poll(2); err != nil {
		t.Fatalf("failed on poll %d of a new episode: %v", n, err)
	}
	if _, err := h.poll(1); err == nil {
		t.Fatal("want an error on the 3rd consecutive poll")
	}
}

func TestBootstrapPlanNoOp(t *testing.T) {
	waiting := stuck(journalRestorecon)
	waiting.clusterMessage = "configuring bootstrap node(s) " + testMachine + ": waiting for plan to be applied"

	applied := stuck(journalRestorecon)
	applied.appliedStatus, applied.appliedMessage = "True", ""

	provisioned := stuck(journalRestorecon)
	provisioned.clusterStatus = "True"

	tests := map[string]scenario{
		"cluster provisioned":    provisioned,
		"cluster waiting":        waiting,
		"machine plan applied":   applied,
		"plan-state pending":     func() scenario { s := stuck(journalRestorecon); s.planState = "pending"; return s }(),
		"plan-state in-progress": func() scenario { s := stuck(journalRestorecon); s.planState = "in-progress"; return s }(),
		"plan-state succeeded":   func() scenario { s := stuck(journalRestorecon); s.planState = "succeeded"; return s }(),
		"plan-state unset":       func() scenario { s := stuck(journalRestorecon); s.planState = ""; return s }(),
	}
	for name, sc := range tests {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t, sc, true)
			if _, err := h.poll(10); err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if len(h.objs.patches) != 0 || len(h.sshes) != 0 {
				t.Errorf("want no patch and no ssh, got patches %q, ssh %q", h.objs.patches, h.sshes)
			}
			if h.logged("DETECTED") {
				t.Error("logged a detection")
			}
		})
	}

	t.Run("provisioned stops checking", func(t *testing.T) {
		h := newHarness(t, provisioned, true)
		if _, err := h.poll(5); err != nil {
			t.Fatal(err)
		}
		if h.objs.gets != 1 {
			t.Errorf("want 1 read, got %d", h.objs.gets)
		}
	})
}

func TestBootstrapPlanResetLimit(t *testing.T) {
	h := newHarness(t, stuck(journalRestorecon), true)
	for i := 1; i <= 2; i++ {
		if _, err := h.poll(1); err != nil {
			t.Fatalf("reset %d: %v", i, err)
		}
		if len(h.objs.patches) != i {
			t.Fatalf("want %d patches, got %d", i, len(h.objs.patches))
		}
		h.failAgain()
		// within the cooldown nothing is checked
		h.clock = h.clock.Add(time.Minute)
		if _, err := h.poll(1); err != nil || len(h.objs.patches) != i {
			t.Fatalf("acted within the cooldown: %v, %d patches", err, len(h.objs.patches))
		}
		h.clock = h.clock.Add(2 * time.Minute)
	}
	_, err := h.poll(1)
	if err == nil || !strings.Contains(err.Error(), "after 2 resets") || !strings.Contains(err.Error(), bootstrapPlanIssueURL) {
		t.Fatalf("want a reset-limit error, got %v", err)
	}
	if len(h.objs.patches) != 2 {
		t.Errorf("want 2 patches, got %d", len(h.objs.patches))
	}
	if !h.logged("reset limit reached (2/2)") {
		t.Error("reset limit not logged")
	}
}

func TestBootstrapPlanPatchConflict(t *testing.T) {
	h := newHarness(t, stuck(journalRestorecon), true)
	// the secret changes between every read and the patch
	h.w.client = &conflictingObjects{h.objs}
	if _, err := h.poll(2); err != nil {
		t.Fatalf("unexpected error before 3 polls: %v", err)
	}
	if got := h.objs.planState(t); got != "failed" {
		t.Errorf("plan-state = %q, want failed after conflicts", got)
	}
	if _, err := h.poll(1); err == nil || !strings.Contains(err.Error(), "resetting it failed") {
		t.Fatalf("want a reset-failed error, got %v", err)
	}
}

// conflictingObjects bumps the secret's resourceVersion after every read,
// so each patch conflicts.
type conflictingObjects struct{ *fakeObjects }

func (c *conflictingObjects) Get(ctx context.Context, gvr schema.GroupVersionResource, ns, name string) (*unstructured.Unstructured, error) {
	o, err := c.fakeObjects.Get(ctx, gvr, ns, name)
	if err == nil && gvr == secretGVR {
		live := c.objects[objKey(gvr, ns, name)]
		live.SetResourceVersion(live.GetResourceVersion() + "9")
	}
	return o, err
}

func TestJournalHasSignature(t *testing.T) {
	tests := map[string]struct {
		journal string
		want    signature
	}{
		"restorecon then 255":       {journalRestorecon, signatureConfirmed},
		"other failure":             {journalOther, signatureMissing},
		"stale restorecon":          {journalStale, signatureMissing},
		"no plan command":           {"Dec 15 node1 rancher-system-agent: starting\n", signatureMissing},
		"empty":                     {"", signatureMissing},
		"restorecon then exit 0":    {strings.Replace(journalRestorecon, "exit code: 255", "exit code: 0", 1), signatureMissing},
		"two runs, last restorecon": {journalOther + journalRestorecon, signatureConfirmed},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			if got, _ := journalHasSignature(tt.journal); got != tt.want {
				t.Errorf("got %v, want %v", got, tt.want)
			}
		})
	}
}
