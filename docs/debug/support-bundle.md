# Support bundle

```
task op:debug-support-bundle -- [<output-dir>]
```

Collects a Harvester support bundle, plus the host and admin node parts of [op:debug-collect-logs](collect-logs.md), which a bundle can't contain (libvirt state, console screenshots, PXE services). The default output dir is `debug/logs-<timestamp>`.

A bundle is only attempted when the cluster is ready enough:

- the API answers, through `kubectl` on the host or, failing that, on a node,
- the `supportbundles.harvesterhci.io` CRD exists,
- the `harvester-system/harvester` deployment has an available replica.

The bundle is downloaded through the API server's pod proxy, so no Harvester login is needed, and deleted from the cluster afterwards.

A bundle only covers the nodes that joined the cluster. The node logs of `op:debug-collect-logs` (including the `rancherd`, `rancher-system-agent` and `rke2-server` journals) are also collected over ssh from every node that is not in `kubectl get nodes`, e.g. nodes that never got a plan ([harvester/harvester#12676](https://github.com/harvester/harvester/issues/12676)).

If the cluster is not ready enough, or generating or downloading the bundle fails, the node and cluster logs of `op:debug-collect-logs` are collected instead. `SUMMARY.txt` tells which happened and why; files about a failed bundle are in `support-bundle/`.

| Variable | Default | Meaning |
|---|---|---|
| `SB_TIMEOUT` | `20` | Minutes allowed to generate the bundle |
| `SB_NODE_TIMEOUT` | `5` | Minutes allowed to collect each node; a node that doesn't answer in time is left out of the bundle |
