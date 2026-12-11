# Collect logs

```
task op:debug-collect-logs -- [<output-dir>]
```

Collects what is needed to debug a failed deployment or test after the environment is gone, e.g. in CI. The default output dir is `debug/logs-<timestamp>`.

| Source | Collected |
|---|---|
| Host | `virsh` domain/network state, DHCP leases, console screenshots of running domains, QEMU logs (if readable), artifacts server container logs |
| Admin node | syslog (dnsmasq), nginx access/error logs, network and iptables |
| Nodes | journal of the current boot (whole, and `rancherd`/`rke2-*`/`rancher-system-agent`), failed units, containers, `kubectl get nodes` |
| Cluster | nodes, pods, events, provisioning clusters, CAPI machines, managed charts |

`SUMMARY.txt` lists domain states, which nodes are reachable over SSH, and the cluster nodes.

Each probe has a timeout and its failure is recorded, so unreachable nodes or an API that is down do not stop the collection.

Files known to hold secrets (`config.yaml`, `kubeconfig`, node configs on the admin node, `/oem` and `/etc/rancher` on the nodes) are not collected, and values of keys like `token` or `password` are masked. Masking is best effort: review the output before sharing it.
