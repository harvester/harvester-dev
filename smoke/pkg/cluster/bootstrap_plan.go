package cluster

// Detection of, and an opt-in workaround for, a bootstrap plan stuck by
// https://github.com/harvester/harvester/issues/12676.
//
// Rancher's first plan on the bootstrap node re-runs the RKE2 installer. Its
// `restorecon -R -i /var/lib/rancher/rke2` can race with containerd deleting
// snapshot directories and exit 255. The plan is marked failed and is never
// retried, so the joining nodes never get a plan and the cluster never gets
// all its nodes. Setting the plan secret's plan-state back to "pending"
// re-runs the plan (it reinstalls and restarts rke2-server on that node, a
// brief API outage).

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"regexp"
	"strings"
	"time"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/rest"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

const (
	bootstrapPlanIssueURL = "https://github.com/harvester/harvester/issues/12676"
	fleetLocalNamespace   = "fleet-local"
	localClusterName      = "local"
	planErrorMessage      = "error applying plan"
	machinePlanSecretType = "rke.cattle.io/machine-plan"
	planStateKey          = "plan-state"
	planStateFailed       = "failed"
	planStatePending      = "pending"
)

var (
	provisioningClusterGVR = schema.GroupVersionResource{Group: "provisioning.cattle.io", Version: "v1", Resource: "clusters"}
	// v1beta1 first: it is served by every CAPI version Harvester ships,
	// and keeps conditions in .status.conditions
	capiMachineGVRs = []schema.GroupVersionResource{
		{Group: "cluster.x-k8s.io", Version: "v1beta1", Resource: "machines"},
		{Group: "cluster.x-k8s.io", Version: "v1beta2", Resource: "machines"},
	}
	secretGVR = schema.GroupVersionResource{Version: "v1", Resource: "secrets"}

	bootstrapPlanErrorRe = regexp.MustCompile(`^configuring bootstrap node\(s\) ([^:\s]+): ` + planErrorMessage)
	applyinatorExitRe    = regexp.MustCompile(`\[Applyinator\] Command .* exit code: ([0-9]+)`)
)

// objectClient is the part of the dynamic client the watcher needs.
type objectClient interface {
	Get(ctx context.Context, gvr schema.GroupVersionResource, namespace, name string) (*unstructured.Unstructured, error)
	MergePatch(ctx context.Context, gvr schema.GroupVersionResource, namespace, name string, patch []byte) error
}

type dynamicObjectClient struct {
	client dynamic.Interface
}

func newDynamicObjectClient(cfg *rest.Config) (objectClient, error) {
	c, err := dynamic.NewForConfig(cfg)
	if err != nil {
		return nil, err
	}
	return &dynamicObjectClient{client: c}, nil
}

func (d *dynamicObjectClient) Get(ctx context.Context, gvr schema.GroupVersionResource, namespace, name string) (*unstructured.Unstructured, error) {
	return d.client.Resource(gvr).Namespace(namespace).Get(ctx, name, metav1.GetOptions{})
}

func (d *dynamicObjectClient) MergePatch(ctx context.Context, gvr schema.GroupVersionResource, namespace, name string, patch []byte) error {
	_, err := d.client.Resource(gvr).Namespace(namespace).Patch(ctx, name, types.MergePatchType, patch, metav1.PatchOptions{})
	return err
}

// commandRunner runs a command and returns its combined output.
type commandRunner func(ctx context.Context, name string, args ...string) ([]byte, error)

func execCommand(ctx context.Context, name string, args ...string) ([]byte, error) {
	return exec.CommandContext(ctx, name, args...).CombinedOutput()
}

// signature is the result of looking for the #12676 failure in the
// rancher-system-agent journal of the bootstrap node.
type signature int

const (
	signatureConfirmed signature = iota
	signatureMissing
	signatureUnreadable
)

func (s signature) String() string {
	switch s {
	case signatureConfirmed:
		return "confirmed"
	case signatureMissing:
		return "missing"
	default:
		return "unreadable"
	}
}

// bootstrapPlanWatcher is called on every poll of the node wait. It detects
// the stuck bootstrap plan and either resets it (retry on, signature
// confirmed) or fails the wait early.
type bootstrapPlanWatcher struct {
	client objectClient
	run    commandRunner
	logf   func(format string, args ...any)
	now    func() time.Time

	// retry enables the reset; off, a stuck plan only fails the wait early
	retry bool
	// sshConfig is the ssh config to reach the nodes; empty: no journal check
	sshConfig string
	// sshHost is the ssh host of the bootstrap node when its machine has no
	// nodeRef; harvester-dev names the nodes (and their ssh hosts) node1..N
	sshHost string
	// maxResets is how many times the plan is reset at most
	maxResets int
	// cooldown is how long after a reset the plan is not checked
	cooldown time.Duration
	// failAfter is how many consecutive polls must see the stuck plan,
	// without a reset, before the wait fails
	failAfter int
	// githubActions emits ::warning annotations
	githubActions bool

	resets      int
	lastReset   time.Time
	stuckPolls  int
	provisioned bool
	lastErr     string
}

func newBootstrapPlanWatcher(client objectClient, logf func(string, ...any)) *bootstrapPlanWatcher {
	return &bootstrapPlanWatcher{
		client:        client,
		run:           execCommand,
		logf:          logf,
		now:           time.Now,
		sshHost:       "node1",
		maxResets:     2,
		cooldown:      2 * time.Minute,
		failAfter:     3,
		githubActions: os.Getenv("GITHUB_ACTIONS") == "true",
	}
}

// stuckPlan describes a bootstrap plan in the #12676 state.
type stuckPlan struct {
	machine         string
	node            string
	secret          string
	resourceVersion string
	reason          string
	clusterMessage  string
}

func (w *bootstrapPlanWatcher) loud(format string, args ...any) {
	msg := fmt.Sprintf(format, args...)
	w.logf("!!!!! %s (see %s)", msg, bootstrapPlanIssueURL)
	if w.githubActions {
		fmt.Printf("::warning title=bootstrap plan (%s)::%s\n", bootstrapPlanIssueURL, msg)
	}
}

// logErr logs a read error once until it changes, so an API outage during
// a reset does not flood the log.
func (w *bootstrapPlanWatcher) logErr(format string, args ...any) {
	msg := fmt.Sprintf(format, args...)
	if msg != w.lastErr {
		w.logf("bootstrap plan check: %s", msg)
		w.lastErr = msg
	}
}

// Check returns an error when the wait for the nodes should fail now.
func (w *bootstrapPlanWatcher) Check(ctx context.Context) error {
	if w.provisioned {
		return nil
	}
	if !w.lastReset.IsZero() && w.now().Sub(w.lastReset) < w.cooldown {
		return nil
	}

	plan, ok := w.detect(ctx)
	if !ok {
		w.stuckPolls = 0
		return nil
	}
	w.lastErr = ""
	w.stuckPolls++

	if w.stuckPolls == 1 {
		w.loud("DETECTED stuck bootstrap plan: machine %s (node %s), PlanApplied=False reason=%s, plan-state=failed, %s/%s: %s",
			plan.machine, plan.node, plan.reason, fleetLocalNamespace, localClusterName, plan.clusterMessage)
	}

	sig, excerpt := w.journalSignature(ctx, plan.node)
	switch sig {
	case signatureConfirmed:
		w.logf("rancher-system-agent journal on %s confirms the restorecon/exit 255 signature:\n%s", plan.node, indent(excerpt))
	case signatureMissing:
		w.logf("rancher-system-agent journal on %s does NOT show the restorecon/exit 255 signature; relevant lines:\n%s", plan.node, indent(excerpt))
	default:
		w.logf("cannot read the rancher-system-agent journal on %s: %s", plan.node, excerpt)
	}

	if w.retry && sig == signatureConfirmed {
		if w.resets >= w.maxResets {
			w.loud("NOT resetting the plan of %s: reset limit reached (%d/%d)", plan.machine, w.resets, w.maxResets)
			return fmt.Errorf("bootstrap plan of machine %s failed again after %d resets; the other nodes will never join (see %s)",
				plan.machine, w.resets, bootstrapPlanIssueURL)
		}
		err := w.reset(ctx, plan)
		if err == nil {
			return nil
		}
		if w.stuckPolls < w.failAfter {
			w.logf("resetting the plan of %s failed (changed meanwhile?), will re-check: %v", plan.machine, err)
			return nil
		}
		return fmt.Errorf("bootstrap plan of machine %s is stuck and resetting it failed %d times: %v (see %s)",
			plan.machine, w.stuckPolls, err, bootstrapPlanIssueURL)
	}

	why := "the reset is disabled (-retry-failed-bootstrap-plan, node_hacks.retry_failed_bootstrap_plan in harvester-dev)"
	if w.retry {
		why = fmt.Sprintf("not resetting it: the restorecon/exit 255 signature is %s, so this may be a different failure", sig)
	}
	if w.stuckPolls < w.failAfter {
		w.logf("bootstrap plan of %s is stuck, %s; failing if it persists (%d/%d)", plan.machine, why, w.stuckPolls, w.failAfter)
		return nil
	}
	w.loud("FAILING: bootstrap plan of %s is stuck and Rancher will not retry it; %s", plan.machine, why)
	return fmt.Errorf("bootstrap plan of machine %s failed (PlanApplied=False, plan-state=failed) and Rancher will not retry it, so the other nodes will never join; %s (see %s)",
		plan.machine, why, bootstrapPlanIssueURL)
}

// detect reports whether the bootstrap plan is in the #12676 state:
// fleet-local/local is not Provisioned and reports "configuring bootstrap
// node(s) <m>: error applying plan", machine <m> has PlanApplied=False with
// "error applying plan", and its plan secret has plan-state "failed".
func (w *bootstrapPlanWatcher) detect(ctx context.Context) (*stuckPlan, bool) {
	cluster, err := w.client.Get(ctx, provisioningClusterGVR, fleetLocalNamespace, localClusterName)
	if err != nil {
		w.logErr("cannot read %s/%s: %v", fleetLocalNamespace, localClusterName, err)
		return nil, false
	}
	provisioned := findCondition(cluster, "Provisioned", []string{"status", "conditions"})
	if provisioned["status"] == "True" {
		w.logf("%s/%s is Provisioned=True, no more bootstrap plan checks", fleetLocalNamespace, localClusterName)
		w.provisioned = true
		return nil, false
	}
	m := bootstrapPlanErrorRe.FindStringSubmatch(provisioned["message"])
	if m == nil {
		return nil, false
	}
	plan := &stuckPlan{machine: m[1], clusterMessage: provisioned["message"]}

	machine, err := w.getMachine(ctx, plan.machine)
	if err != nil {
		w.logErr("%s/%s reports a plan error on %s, but the machine cannot be read: %v", fleetLocalNamespace, localClusterName, plan.machine, err)
		return nil, false
	}
	// CAPI v1beta2 moves the v1beta1 conditions Rancher sets to
	// .status.deprecated.v1beta1.conditions
	applied := findCondition(machine, "PlanApplied", []string{"status", "conditions"}, []string{"status", "deprecated", "v1beta1", "conditions"})
	if applied["status"] != "False" || !strings.Contains(applied["message"], planErrorMessage) {
		w.logErr("%s/%s reports a plan error on %s, but its PlanApplied is %q (%s); not acting",
			fleetLocalNamespace, localClusterName, plan.machine, applied["status"], applied["message"])
		return nil, false
	}
	plan.reason = applied["reason"]

	bootstrapName, _, _ := unstructured.NestedString(machine.Object, "spec", "bootstrap", "configRef", "name")
	if bootstrapName == "" {
		bootstrapName = plan.machine
	}
	plan.secret = bootstrapName + "-machine-plan"
	plan.node, _, _ = unstructured.NestedString(machine.Object, "status", "nodeRef", "name")
	if plan.node == "" {
		plan.node = w.sshHost
	}

	secret, err := w.client.Get(ctx, secretGVR, fleetLocalNamespace, plan.secret)
	if err != nil {
		w.logErr("cannot read plan secret %s/%s: %v", fleetLocalNamespace, plan.secret, err)
		return nil, false
	}
	secretType, _, _ := unstructured.NestedString(secret.Object, "type")
	if secretType != machinePlanSecretType {
		w.logErr("%s/%s has type %q, not %s; not acting", fleetLocalNamespace, plan.secret, secretType, machinePlanSecretType)
		return nil, false
	}
	encoded, _, _ := unstructured.NestedString(secret.Object, "data", planStateKey)
	state, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil {
		w.logErr("cannot decode %s of %s/%s: %v", planStateKey, fleetLocalNamespace, plan.secret, err)
		return nil, false
	}
	if string(state) != planStateFailed {
		w.logErr("plan of %s has plan-state %q (not failed); not acting", plan.machine, string(state))
		return nil, false
	}
	plan.resourceVersion = secret.GetResourceVersion()
	return plan, true
}

func (w *bootstrapPlanWatcher) getMachine(ctx context.Context, name string) (*unstructured.Unstructured, error) {
	var firstErr error
	for _, gvr := range capiMachineGVRs {
		obj, err := w.client.Get(ctx, gvr, fleetLocalNamespace, name)
		if err == nil {
			return obj, nil
		}
		if firstErr == nil {
			firstErr = err
		}
	}
	return nil, firstErr
}

// journalSignature looks for the #12676 failure in the last plan run of the
// rancher-system-agent journal on node, read over ssh with harvester-dev's
// ssh config. It returns the relevant journal lines, or the error.
func (w *bootstrapPlanWatcher) journalSignature(ctx context.Context, node string) (signature, string) {
	if w.sshConfig == "" {
		return signatureUnreadable, "no ssh config given (-ssh-config)"
	}
	ctx, cancel := context.WithTimeout(ctx, 60*time.Second)
	defer cancel()
	out, err := w.run(ctx, "ssh", "-F", w.sshConfig, "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", node,
		"sudo journalctl -u rancher-system-agent --no-pager -n 1000")
	if err != nil {
		return signatureUnreadable, fmt.Sprintf("ssh %s: %v: %s", node, err, lastLines(string(out), 3))
	}
	return journalHasSignature(string(out))
}

// journalHasSignature checks the output of the last plan command only: the
// lines after the previous Applyinator "exit code" line, up to the last one.
// It must have exited 255 after a restorecon "Could not set context" error,
// so a restorecon error of an earlier run does not confirm a later failure.
func journalHasSignature(journal string) (signature, string) {
	lines := strings.Split(strings.TrimRight(journal, "\n"), "\n")
	var relevant []string
	prev, last := -1, -1
	for i, l := range lines {
		if strings.Contains(l, "restorecon:") || applyinatorExitRe.MatchString(l) {
			relevant = append(relevant, l)
		}
		if applyinatorExitRe.MatchString(l) {
			prev, last = last, i
		}
	}
	if len(relevant) > 20 {
		relevant = relevant[len(relevant)-20:]
	}
	excerpt := strings.Join(relevant, "\n")
	if last < 0 {
		return signatureMissing, excerpt
	}
	if m := applyinatorExitRe.FindStringSubmatch(lines[last]); m[1] != "255" {
		return signatureMissing, excerpt
	}
	for _, l := range lines[prev+1 : last] {
		if strings.Contains(l, "restorecon: Could not set context") {
			return signatureConfirmed, excerpt
		}
	}
	return signatureMissing, excerpt
}

// reset sets the plan-state of the plan secret back to pending. The patch
// carries the resourceVersion read in detect, so it fails if Rancher or the
// agent changed the secret meanwhile.
func (w *bootstrapPlanWatcher) reset(ctx context.Context, plan *stuckPlan) error {
	patch, err := json.Marshal(map[string]any{
		"metadata": map[string]any{"resourceVersion": plan.resourceVersion},
		"data":     map[string]any{planStateKey: base64.StdEncoding.EncodeToString([]byte(planStatePending))},
	})
	if err != nil {
		return err
	}
	if err := w.client.MergePatch(ctx, secretGVR, fleetLocalNamespace, plan.secret, patch); err != nil {
		return err
	}
	w.resets++
	w.lastReset = w.now()
	w.stuckPolls = 0
	w.loud("RESET plan of bootstrap machine %s at %s: %s/%s plan-state failed -> pending (reset %d/%d); rke2-server on %s restarts, expect a brief API outage",
		plan.machine, w.lastReset.UTC().Format(time.RFC3339), fleetLocalNamespace, plan.secret, w.resets, w.maxResets, plan.node)
	return nil
}

// findCondition returns type/status/reason/message of the first condition of
// type condType found under any of the paths.
func findCondition(obj *unstructured.Unstructured, condType string, paths ...[]string) map[string]string {
	for _, p := range paths {
		conds, _, _ := unstructured.NestedSlice(obj.Object, p...)
		for _, c := range conds {
			cm, ok := c.(map[string]any)
			if !ok || cm["type"] != condType {
				continue
			}
			res := map[string]string{}
			for _, k := range []string{"type", "status", "reason", "message"} {
				if s, ok := cm[k].(string); ok {
					res[k] = s
				}
			}
			return res
		}
	}
	return map[string]string{}
}

func indent(s string) string {
	if s == "" {
		s = "<none>"
	}
	return "    " + strings.ReplaceAll(s, "\n", "\n    ")
}

func lastLines(s string, n int) string {
	lines := strings.Split(strings.TrimSpace(s), "\n")
	if len(lines) > n {
		lines = lines[len(lines)-n:]
	}
	return strings.Join(lines, " | ")
}
