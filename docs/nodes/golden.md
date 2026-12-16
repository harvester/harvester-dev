# Golden images

Suppose you deploy a cluster, and you want a way to test it repeatedly. You can use the golden image feature to save the VM disks and restore them later. Thus you don't need to re-install from ISO again.

## Create a cluster

First create a cluster as usual: edit `config.yaml` and `task up`.

## Save the cluster to a golden image

```bash
task op:nodes-golden-create -- VERSION

# for example: task op:nodes-golden-create -- v1.8.1
```

**VERSION** is the name of the golden image set. You must provide it.

The script also writes `meta.yaml` into the golden version directory. It records `node_count` and these attributes of each enabled node: `ip`, `disks`, `interfaces`, and `mgmt_interface`. It also records `registry_mirrors`, copied from `.harvester.registry_mirrors` in `config.yaml`.

`meta.yaml` records the mirrors in `config.yaml`, not the mirrors that the cluster uses. If you set `.harvester.registry_mirrors`, run [`task op:harvester-configure-registries`](../harvester/configure-registries.md) before `task op:nodes-golden-create`.

Optionally, pass `--timestamp TS` to record an arbitrary timestamp in the golden image metadata (the `timestamp` field of `meta.yaml`). This is used to track the source artifact's freshness, e.g. by [`golden-prepare.sh`](../../scripts/golden-prepare.sh):

```bash
task op:nodes-golden-create -- --timestamp TS VERSION
```

`golden-prepare.sh` runs `op:harvester-configure-registries` after `task up` and before it creates the golden image. A restored cluster then already runs RKE2 with the mirrors. The script rebuilds the golden image when `.harvester.registry_mirrors` in `config.yaml` differs from `registry_mirrors` in `meta.yaml`. A `meta.yaml` without `registry_mirrors` counts as no mirrors.

> [!NOTE]
> Golden images are stored under `<base_dir>/<repo_id>/<version>`:
> - `base_dir` defaults to `/var/lib/libvirt/images/golden`. Override it with `.golden.base_dir` in `config.yaml`.
> - `repo_id` isolates golden images per cluster and defaults to `.provider.domain_prefix`. Override it with `.golden.repo_id` in `config.yaml`.
> - You must ensure the user you are using has permission to create folders and files under the golden base directory. A quick guide is to add the current user to the group which generally owns libvirt images (for example, the `libvirt` group), and change the directory mode of `/var/lib/libvirt/images` with `chmod u=rwx,g=rwxs,o=rx /var/lib/libvirt/images`.


## Restore

Run the following command to restore a golden image. The cluster will be booted up and the script waits for it to be ready.

```bash
task op:nodes-destroy
task op:nodes-golden-restore-and-boot -- VERSION
```

Before touching any disk, the restore checks `config.yaml` against the golden metadata:

- `node_count` doesn't need to match. If it differs, it is set in `config.yaml` to the value from the golden image.
- For each node in the golden image, `ip`, `disks`, `interfaces`, and `mgmt_interface` must match the same entry in `.nodes` of `config.yaml`. If any of them differ, the restore stops and shows the differences.

## List and inspect golden images

```bash
# list all golden images for this repo_id
task op:nodes-golden-list

# show the metadata and disk files of one version
task op:nodes-golden-info -- VERSION
```

## Clean a golden image

```bash
task op:nodes-golden-clean -- VERSION

# omit VERSION to remove all golden images for this repo_id
task op:nodes-golden-clean
```

The task asks for confirmation before removing anything. Pass `--force`
to skip the prompt, e.g. in scripts:

```bash
task op:nodes-golden-clean -- --force VERSION
```


