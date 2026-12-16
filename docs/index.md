# User guide

Check the main [README.md](../README.md) for how to bring a Harvester clusters locally.

## Artifact server

- [Artifact server](./artifact-server.md) - Serve local ISOs and images, and proxy files from other HTTP(S) servers.

## S3 backup target

- [S3 tasks](./s3.md) - Start and remove a temporary S3 bucket for local and CI tests.

## Isolated configs

- [generate-config](./generate-config.md) - Generate an isolated config dir with free subnets, VNC ports and MACs, e.g. for several dev environments or CI runners on one host.

## Nodes Tasks - Manage nodes

- [op:iso-boot-nodes-start](./nodes/iso-nodes.md) - Create VMs that boot from Harvesetr ISO directly. Useful if you want to test the manually ISO interative installation.
- [op:nodes-golden-*][./nodes/golden.md] - Save VMs as golden images and restore them when needed.

## Harvester Tasks - Manage Harvester clusters

- [op:harvester-configure-registries](harvester/configure-registries.md) — route image pulls through local mirror endpoints. The task configure the [`containerd-registry`](https://docs.harvesterhci.io/v1.8/advanced/index#containerd-registry) Harvseter setting.
- [op:harvester-patch-images](harvester/patch-harvester-images.md) — patch the harvester managed chart to use a custom image repository and tag, then wait for reconciliation.

## Rancher Tasks - Manager Rancher Manager and Guest clusters

- [Provisiong Rancher VM and import the Harvester cluster](./rancher/provisioning-and-import.md)
- [Create guest clsuters](./rancher/guest-clusters.md)
- [Install Extensions](./rancher/install-extensions.md) - Harvester UI in Rancher, AI Assistant
- [op:rancher-list-kdm-versions](./rancher/list-kdm-versions.md) - list RKE2/K3s versions supported by the configured Rancher version

## Tests

- [op:test-addons-ready](tests/test-addons-ready.md) - enable addons and verify their related resources
- [op:test-cluster-upgrade](tests/test-cluster-upgrade.md) - upgrade Harvester cluster

## Extra nodes

- [Extra nodes](./extra/extra-nodes.md) - provision some extra nodes

## Troubleshooting

- [op:debug-collect-logs](debug/collect-logs.md) — collect logs of the host, admin node, nodes and cluster for debugging
- [op:debug-support-bundle](debug/support-bundle.md) — collect a Harvester support bundle, falling back to `op:debug-collect-logs` if the cluster is not ready enough
- [Troubleshooting](troubleshooting.md) — common issues with libvirt, AppArmor/SELinux, networking, and domain management
