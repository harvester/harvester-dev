#!/bin/bash
# Collect a Harvester support bundle, plus the host and admin node logs a
# bundle can't contain (libvirt state, console screenshots, PXE services).
# If the cluster is not ready enough for a bundle, or generating or
# downloading it fails, collect the node and cluster logs of collect-logs.sh
# instead.
#
# Usage: support-bundle.sh [<output-dir>]
#   default output dir: debug/logs-<timestamp>
#
# Environment:
#   SB_TIMEOUT       minutes allowed to generate the bundle (default 20)
#   SB_NODE_TIMEOUT  minutes allowed to collect each node (default 5); a
#                    node that does not answer in time is left out
#
# See lib.sh for how failures and secrets are handled.
set -u -o pipefail

SCRIPT_NAME=support-bundle
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

SB_TIMEOUT=${SB_TIMEOUT:-20}
SB_NODE_TIMEOUT=${SB_NODE_TIMEOUT:-5}
SB_NS=harvester-system
SB_RES=supportbundles.harvesterhci.io
SB_NAME="dev-$(date +%Y%m%d-%H%M%S)"
SB_DIR=support-bundle
SB_CREATED=0
SB_FILE=""
FAIL_REASON=""

fail() {
  FAIL_REASON="$*"
  return 1
}

# The cluster must serve the API, know the SupportBundle CRD, and run the
# harvester controller that turns a SupportBundle into a bundle.
ready_enough() {
  local avail

  pick_kubectl || fail "no working kubectl" || return
  # also gives the node list in SUMMARY
  k cluster/nodes.txt 60 get nodes -o wide

  k "$SB_DIR/crd.txt" 60 get crd "$SB_RES"
  ok "$SB_DIR/crd.txt" || fail "CRD $SB_RES not found" || return

  k "$SB_DIR/harvester-available.txt" 60 -n "$SB_NS" get deploy harvester \
    -o 'jsonpath={.status.availableReplicas}'
  avail=$(output "$SB_DIR/harvester-available.txt")
  [[ "$avail" =~ ^[0-9]+$ ]] && ((avail > 0)) ||
    fail "deployment $SB_NS/harvester has no available replica" || return
}

delete_bundle() {
  [ "$SB_CREATED" = 1 ] || return 0
  SB_CREATED=0
  k "$SB_DIR/delete.txt" 60 -n "$SB_NS" delete "$SB_RES" "$SB_NAME" \
    --ignore-not-found --wait=false
}

# save what explains a failed bundle
save_bundle_debug() {
  k "$SB_DIR/supportbundle.yaml" 60 -n "$SB_NS" get "$SB_RES" "$SB_NAME" -o yaml
  k "$SB_DIR/pods.txt" 60 -n "$SB_NS" get pods -o wide \
    -l 'app in (support-bundle-manager, support-bundle-agent)'
  k "$SB_DIR/events.txt" 60 -n "$SB_NS" get events --sort-by=.lastTimestamp
}

create_bundle() {
  log "creating support bundle $SB_NS/$SB_NAME (timeout ${SB_TIMEOUT}m, node timeout ${SB_NODE_TIMEOUT}m)"
  # --validate=warn: versions without timeout/nodeTimeout drop them with a
  # warning instead of rejecting the bundle
  k "$SB_DIR/create.txt" 60 create --validate=warn -f - <<EOF
apiVersion: harvesterhci.io/v1beta1
kind: SupportBundle
metadata:
  name: $SB_NAME
  namespace: $SB_NS
spec:
  description: Collected by harvester-dev op:debug-support-bundle
  timeout: $SB_TIMEOUT
  nodeTimeout: $SB_NODE_TIMEOUT
EOF
  ok "$SB_DIR/create.txt" || fail "cannot create the support bundle, see $SB_DIR/create.txt" || return
  SB_CREATED=1
}

# wait until the bundle is ready; the controller gives up after
# SB_TIMEOUT, allow it 2 more minutes to report that
wait_bundle() {
  local deadline last="" cur state

  deadline=$(($(date +%s) + (SB_TIMEOUT + 2) * 60))
  while :; do
    cur=$(kq -n "$SB_NS" get "$SB_RES" "$SB_NAME" \
      -o 'jsonpath={.status.state} {.status.progress}')
    if [ "$cur" != "$last" ]; then
      log "support bundle $SB_NAME: state/progress: ${cur:-<none>}"
      last=$cur
    fi
    state=${cur%% *}
    case "$state" in
      ready) return 0 ;;
      error) fail "support bundle state is error, see $SB_DIR/supportbundle.yaml" || return ;;
    esac
    if (($(date +%s) >= deadline)); then
      fail "support bundle not ready after $((SB_TIMEOUT + 2)) minutes (last: ${cur:-<none>})" || return
    fi
    sleep 10
  done
}

# download through the API server's pod proxy, as the Harvester UI does
# through the manager pod; needs no Harvester login
download_bundle() {
  local name size want pod err="$SB_DIR/download.err"

  name=$(kq -n "$SB_NS" get "$SB_RES" "$SB_NAME" -o 'jsonpath={.status.filename}')
  want=$(kq -n "$SB_NS" get "$SB_RES" "$SB_NAME" -o 'jsonpath={.status.filesize}')
  pod=$(kq -n "$SB_NS" get pods -l "app=support-bundle-manager,rancher/supportbundle=$SB_NAME" \
    -o 'jsonpath={.items[0].metadata.name}')
  name=$(basename "$name")
  [ -n "$name" ] && [ -n "$want" ] || fail "support bundle is ready but has no filename/filesize" || return
  [ -n "$pod" ] || fail "support bundle manager pod not found" || return

  kc_cmd get --raw "/api/v1/namespaces/$SB_NS/pods/$pod:8080/proxy/bundle"
  log "kubectl get --raw .../pods/$pod:8080/proxy/bundle (via $KC_VIA) (timeout 900s) > $name"
  timeout --kill-after=10 900 "${KCMD[@]}" </dev/null >"$OUT/$name" 2>"$OUT/$err"
  size=$(stat -c %s "$OUT/$name")
  if [ "$size" != "$want" ]; then
    rm -f "$OUT/$name"
    fail "downloaded $size bytes instead of $want, see $err" || return
  fi
  SB_FILE=$name
}

collect_support_bundle() {
  log "checking if the cluster is ready for a support bundle"
  ready_enough || return
  create_bundle || return
  if ! wait_bundle || ! download_bundle; then
    save_bundle_debug
    return 1
  fi
}

# The bundle covers only the nodes that joined the cluster. Collect the logs
# (rancherd, rancher-system-agent, rke2-server, ...) of the other nodes over
# ssh, e.g. nodes that never got a plan (harvester/harvester#12676).
collect_unjoined_nodes() {
  local i host joined pids=()

  ok cluster/nodes.txt || return 0
  [ -f "$SSH_CONFIG" ] || return 0
  joined=$(output cluster/nodes.txt | awk 'NR > 1 { print $1 }')
  for i in $(seq 1 "$NODE_COUNT"); do
    host="node$i"
    grep -qx "$host" <<<"$joined" && continue
    log "$host is not in kubectl get nodes, collecting its logs over ssh"
    summary "$host: not in kubectl get nodes"
    collect_node "$host" &
    pids+=($!)
  done
  [ ${#pids[@]} -eq 0 ] || wait "${pids[@]}"
}

# delete the bundle if interrupted
trap 'delete_bundle; exit 130' INT TERM

init_out "${1:-}"
collect_host
collect_admin
if collect_support_bundle; then
  delete_bundle
  collect_unjoined_nodes
  summary "support bundle: $SB_FILE ($(numfmt --to=iec "$(stat -c %s "$OUT/$SB_FILE")"))"
else
  delete_bundle
  log "WARN: no support bundle: $FAIL_REASON; collecting node and cluster logs instead"
  summary "support bundle: failed: $FAIL_REASON"
  collect_nodes
  collect_cluster
fi
finish
