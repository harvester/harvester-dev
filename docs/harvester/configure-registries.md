# op:harvester-configure-registries

The `op:harvester-configure-registries` task applies the `containerd-registry` setting to the Harvester cluster, directing containerd to pull images through local mirror endpoints instead of the upstream registries.

This task only configures the Harvester cluster. To configure registry mirrors for the Rancher `local` cluster (k3s on the Rancher VM), see [Registry mirrors](../rancher/provisioning-and-import.md#registry-mirrors).

## Configuration

Add a `registry_mirrors` list under `.harvester` in `config.yaml`. Each entry requires a `registry` (the upstream registry hostname) and an `endpoint` (the mirror URL):

```yaml
harvester:
  registry_mirrors:
    - registry: docker.io
      endpoint: http://10.8.0.101:5000
    - registry: ghcr.io
      endpoint: http://10.8.0.101:5004
    - registry: k8s.gcr.io
      endpoint: http://10.8.0.101:5001
    - registry: registry.k8s.io
      endpoint: http://10.8.0.101:5005
    - registry: registry.suse.com
      endpoint: http://10.8.0.101:5003
```

## Usage

```sh
task op:harvester-configure-registries
```

This applies a `Setting` resource to the cluster:

```yaml
apiVersion: harvesterhci.io/v1beta1
kind: Setting
metadata:
  name: containerd-registry
value: '{"Mirrors":{"docker.io":{"Endpoints":["http://10.8.0.101:5000"],"Rewrites":null},...},"Configs":null,"Auths":null}'
```

Harvester then passes the mirrors to Rancher, and Rancher restarts RKE2 on each node with a new plan. The task waits for that rollout. Every 10 seconds, it checks that both of these hold:

- The RKEControlPlane `fleet-local/local` has the mirrors in `.spec.registries`, and `.status.appliedSpec.registries` equals `.spec.registries`. Rancher writes `appliedSpec` only after every node has applied the plan.
- On every node, `/var/lib/rancher/rke2/agent/etc/containerd/certs.d/<registry>/hosts.toml` contains the mirror endpoint. For the `*` registry, the directory is `_default`. RKE2 writes this file when it starts, so a match shows that RKE2 restarted with the mirrors.

If a node fails to apply the plan, the task stops at once and prints the node and the error. Rancher does not retry a failed plan. Check the `rancher-system-agent` and `rke2-server` logs on that node.

The task gives up after `ROLLOUT_TIMEOUT` seconds. The default is 900:

```sh
ROLLOUT_TIMEOUT=1800 task op:harvester-configure-registries
```

If `.harvester.registry_mirrors` is empty, the task applies nothing and does not wait.

The kubeconfig at `./kubeconfig` is used to reach the cluster. Run `task op:nodes-get-kubeconfig` first if it does not exist yet.
