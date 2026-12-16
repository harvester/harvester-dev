#!/bin/bash -eu
# Apply containerd-registry Setting to Harvester cluster from .harvester.registry_mirrors config,
# then wait until every node runs RKE2 with the mirrors (at most ROLLOUT_TIMEOUT seconds, default 900)
# (https://docs.harvesterhci.io/v1.8/advanced/index#containerd-registry)
#
# Config format (.harvester.registry_mirrors in config.yaml):
#   registry_mirrors:
#     - registry: docker.io
#       endpoint: http://10.8.0.101:5000
#     - registry: ghcr.io
#       endpoint: http://10.8.0.101:5004

SCRIPT_NAME=configure-registries
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib.sh"

CONFIG_FILE=$(get_config_file)
KUBECONFIG_FILE=$(get_kubeconfig_file)
KUBECTL="kubectl --kubeconfig ${KUBECONFIG_FILE}"
ROLLOUT_TIMEOUT=${ROLLOUT_TIMEOUT:-900}

MIRRORS=$(registry_mirrors_json "$CONFIG_FILE" .harvester.registry_mirrors)

if [ "$MIRRORS" = "{}" ]; then
  log "No registry mirrors defined in .harvester.registry_mirrors — nothing to apply"
  exit 0
fi

# Same key order as the value Harvester writes back, so re-applying the same mirrors leaves the setting unchanged.
VALUE=$(jq -c '{"Mirrors": map_values({"Endpoints": ., "Rewrites": null}), "Configs": null, "Auths": null}' <<<"$MIRRORS")

log "Applying containerd-registry setting:"
echo "$VALUE" | jq .

$KUBECTL apply -f - <<EOF
apiVersion: harvesterhci.io/v1beta1
kind: Setting
metadata:
  name: containerd-registry
value: '${VALUE}'
EOF

NODE_COUNT=$(yq -e '.node_count' "$CONFIG_FILE")

# RKE2 writes certs.d/<registry>/hosts.toml (_default for "*") when it starts, so a node whose files
# name every endpoint runs RKE2 with the mirrors. registries.yaml alone does not prove a restart.
HOSTS_CHECK=true
while IFS=$'\t' read -r registry endpoint; do
  [ "$registry" = "*" ] && registry=_default
  HOSTS_CHECK+=" && sudo grep -qF -- $(printf %q "$endpoint") $(printf %q "/var/lib/rancher/rke2/agent/etc/containerd/certs.d/$registry/hosts.toml")"
done < <(jq -r 'to_entries[] | .key as $r | .value[] | [$r, .] | @tsv' <<<"$MIRRORS")

rollout_done() {
  local cp ready i
  cp=$($KUBECTL -n fleet-local get rkecontrolplanes.rke.cattle.io local -o json 2>/dev/null) \
    || { echo "the Kubernetes API"; return 1; }
  ready=$(jq -r '.status.conditions[]? | select(.type == "Ready") | .message // .status' <<<"$cp")
  [ "$(jq -cS '.spec.registries.mirrors // {} | map_values(.endpoint)' <<<"$cp")" = "$MIRRORS" ] \
    || { echo "Harvester to copy the mirrors into RKEControlPlane fleet-local/local (Ready: $ready)"; return 1; }
  # Rancher writes appliedSpec only after every machine has applied the plan and passed its probes.
  # Cluster ready, Machine PlanApplied and observedGeneration can all look done before that.
  jq -e '.status.appliedSpec.registries == .spec.registries' <<<"$cp" >/dev/null \
    || { echo "Rancher to apply the RKE2 plan on every node (Ready: $ready)"; return 1; }
  for i in $(seq 1 "$NODE_COUNT"); do
    ssh_node "node$i" "$HOSTS_CHECK" || { echo "node$i to restart RKE2 with the mirrors"; return 1; }
  done
}

log "Waiting up to ${ROLLOUT_TIMEOUT}s for every node to run RKE2 with the mirrors"
deadline=$(( $(date +%s) + ROLLOUT_TIMEOUT ))
while ! waiting=$(rollout_done); do
  failed=$($KUBECTL -n fleet-local get machines.cluster.x-k8s.io -l cluster.x-k8s.io/cluster-name=local -o json 2>/dev/null \
    | jq -r '.items[] | . as $m | .status.conditions[]? | select(.type == "PlanApplied" and .status == "False")
        | "\($m.status.nodeRef.name // $m.metadata.name): \(.message)"') || true
  if [ -n "$failed" ]; then
    while IFS= read -r line; do err "$line"; done <<<"$failed"
    die "RKE2 plan failed and Rancher does not retry it; check the rancher-system-agent and rke2 logs on that node"
  fi
  [ "$(date +%s)" -lt "$deadline" ] || die "Timed out after ${ROLLOUT_TIMEOUT}s waiting for ${waiting}"
  log "Waiting for ${waiting}"
  sleep 10
done
log "Every node runs RKE2 with the registry mirrors"
