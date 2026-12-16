#!/usr/bin/env bash
# create-golden.sh
# Capture the current cluster state as read-only golden masters.
# Run this once whenever you want to freeze a freshly-built cluster
# (e.g. once per day in the build phase). Whatever state the cluster is
# in *now* is what gets frozen.
set -euo pipefail
SCRIPT_NAME=create-golden
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"
source "$SCRIPT_DIR/../lib.sh"
source "$SCRIPT_DIR/../config.sh"

TIMESTAMP=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --timestamp) TIMESTAMP="$2"; shift 2 ;;
    *) break ;;
  esac
done

# Version tag for this golden set; files are written under $GOLDEN_DIR/REPO_ID/<version>.
GOLDEN_VERSION="${1:-}"
[[ -n "$GOLDEN_VERSION" ]] || die "usage: $(basename "$0") [--timestamp TS] <version>  (e.g. v1.8)"

require_cmd "$VIRSH" "$QEMU_IMG"
# Instead of requiring root: confirm we can reach libvirt now, and (per disk, in
# step 2) that the source disk is readable and the golden dir is writable.
require_libvirt

for n in "${NODES[@]}"; do
  domain_exists "$n" || die "domain not found: $n"
done

mkdir -p "$(golden_dir "$GOLDEN_VERSION")"

# 1) etcd consistency: all three nodes must be cleanly shut down *together*
#    before we read their disks, so the captured etcd revisions are aligned.
log "step 1/2: coordinated shutdown (etcd-consistent capture)"
coordinated_shutdown \
  || die "nodes did not all shut down within ${SHUTDOWN_TIMEOUT}s \
(set FORCE_DESTROY_ON_TIMEOUT=1 to override, at the cost of etcd consistency)"

# 2) copy each disk into a standalone, read-only golden master.
#    This relies on the invariant that create-golden runs exactly ONCE, on a
#    freshly-installed cluster, so each source is a self-contained qcow2 with no
#    backing chain. We copy (cp --reflink=auto: instant CoW clone on btrfs/xfs,
#    plain copy otherwise) instead of `qemu-img convert` to stay fast. A copy of
#    an overlay would only capture the delta, so we hard-refuse any source that
#    has a backing file rather than silently producing a broken golden.
log "step 2/2: copying disks -> read-only golden masters"
for n in "${NODES[@]}"; do
  log "working with node $n"
  while read -r target src; do
    [[ -n "$target" ]] || continue
    g=$(golden_node_disk_path "$n" "$target" "$GOLDEN_VERSION")
    [[ -f "$src" ]] || die "source disk missing: $src"
    require_readable "$src"
    require_writable_dir "$g"
    if "$QEMU_IMG" info "$src" | grep -q '^backing file:'; then
      die "$src has a backing chain -- create-golden must run once on a fresh \
cluster, not after boot-from-golden (refusing to copy an overlay)"
    fi
    log "  $n ($target): $src -> $g"
    rm -f "$g"
    cp --reflink=auto --sparse=always "$src" "$g"
    chmod 0444 "$g"
    "$QEMU_IMG" info "$g" | sed 's/^/      /'
  done < <(domain_disks "$n")
done

# 3) record metadata: node topology this golden was taken from (checked on
#    restore), the registry mirrors from config.yaml (checked by
#    golden-prepare.sh), plus the optional source timestamp.
meta=$(golden_meta_path "$GOLDEN_VERSION")
meta_tmp="$meta.tmp.$$"
rm -f "$meta" "$meta_tmp"
GOLDEN_VERSION="$GOLDEN_VERSION" \
CREATED_AT="$(date -Iseconds)" \
TIMESTAMP="$TIMESTAMP" \
NODE_COUNT="${#NODES[@]}" \
  yq -n "
    .version = strenv(GOLDEN_VERSION) |
    .created_at = strenv(CREATED_AT) |
    .timestamp = (strenv(TIMESTAMP) | select(. != \"\") // null) |
    .node_count = env(NODE_COUNT) |
    .nodes = [load(\"$CONFIG_FILE\") | .nodes[] | select(key < env(NODE_COUNT)) | $GOLDEN_NODE_ATTRS_EXPR] |
    .registry_mirrors = (load(\"$CONFIG_FILE\") | .harvester.registry_mirrors // [])
  " > "$meta_tmp"
mv "$meta_tmp" "$meta"
chmod 0444 "$meta"
log "metadata written to $meta"

log "golden masters (version $GOLDEN_VERSION) written to $(golden_dir "$GOLDEN_VERSION") (read-only)."
log "source cluster left shut off. done."