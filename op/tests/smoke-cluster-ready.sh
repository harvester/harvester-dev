#!/bin/bash -e
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"
source "$SCRIPT_DIR/../lib.sh"
TOP_DIR=$(get_top_dir)
SMOKE_DIR=$(get_smoke_dir)
STATE_DIR=${TOP_DIR}/state

CONFIG=$(get_config_file)
KUBECONFIG_FILE=$(get_kubeconfig_file)

if [ ! -f "$KUBECONFIG_FILE" ]; then
  echo "Error: kubeconfig file not found at $KUBECONFIG_FILE."
  exit 1
fi

# get cluster test config according to branch
configured_branch=$(yq '.tests.cluster.branch // ""' "$CONFIG")
if [[ -n "$configured_branch" && "$configured_branch" != "null" ]]; then
    harvester_branch="$configured_branch"
    echo "Using Harvester branch override from config.yaml: $harvester_branch"
else
    VERSIONS_FILE="$STATE_DIR/versions.yaml"
    if [ ! -f "$VERSIONS_FILE" ]; then
        echo "Error: Versions file not found at $VERSIONS_FILE."
        exit 1
    fi
    harvester_branch=$(yq '.branch' "$VERSIONS_FILE")
    echo "Detected Harvester branch: $harvester_branch"
fi

test_config_file="cluster_config.yaml.sample"
if [ -z "$harvester_branch" ]; then
    echo "Harvester branch is empty. Using default: $test_config_file"
else
    branch_config_file="$SMOKE_DIR/cluster_config_${harvester_branch}.yaml.sample"
    if [ -f "$branch_config_file" ]; then
        test_config_file="cluster_config_${harvester_branch}.yaml.sample"
        echo "Using branch-specific cluster config: $test_config_file"
    else
        echo "$branch_config_file is not found. Using default: $test_config_file"
    fi
fi

# prepare config
cluster_config="$TOP_DIR/state/cluster_config.yaml"
rm -f "$cluster_config"
echo "Copying $SMOKE_DIR/$test_config_file to $cluster_config"
cp -f "$SMOKE_DIR/$test_config_file" "$cluster_config"

# Update cluster config with values from config.yaml
VIP=$(yq '.vip' "$CONFIG")
NODE_COUNT=$(yq '.node_count' "$CONFIG")

# Calculate controller (control-plane) and etcd counts based on node roles.
#   management: control-plane + etcd
#   witness:    etcd only
#   worker:     neither
#   default:    promoted to management while there are fewer than 3 management nodes
#
# This mirrors the promote controller of harvester/harvester
# (pkg/controller/master/node/promote_controller.go). The first node creates the
# cluster, so a default first node is a management node from the start. Nothing
# is promoted unless at least 3 nodes can become management nodes, i.e. nodes
# that are not workers or an extra witness (only one witness is supported). A
# cluster with fewer, which includes any cluster with fewer than 3 nodes, keeps
# just the first node as management. Otherwise Harvester promotes explicit
# management nodes, then a witness, then default nodes, until there are 3
# management nodes in total (a witness counts as one).
MGMT_COUNT=0
WITNESS_COUNT=0
DEFAULT_COUNT=0
first=true
while read -r role; do
  if $first; then
    first=false
    case "$role" in ""|null|default) role=management ;; esac
  fi
  case "$role" in
    management) MGMT_COUNT=$((MGMT_COUNT + 1)) ;;
    witness)    WITNESS_COUNT=$((WITNESS_COUNT + 1)) ;;
    worker)     ;;
    ""|null|default) DEFAULT_COUNT=$((DEFAULT_COUNT + 1)) ;;
    *) echo "Warning: unknown node role '$role', treating as worker" ;;
  esac
done < <(yq ".nodes | to_entries | .[] | select(.key < $NODE_COUNT) | .value.role // \"default\"" "$CONFIG")

eligible=$(( MGMT_COUNT + DEFAULT_COUNT + (WITNESS_COUNT > 0 ? 1 : 0) ))
if [ "$eligible" -lt 3 ]; then
  CONTROLLER_COUNT=1
  ETCD_COUNT=1
else
  # Promotion fills 3 management slots. A witness takes one of them unless
  # management nodes, including the first node, already fill all 3.
  ETCD_COUNT=3
  CONTROLLER_COUNT=3
  if [ "$WITNESS_COUNT" -gt 0 ] && [ "$MGMT_COUNT" -lt 3 ]; then
    CONTROLLER_COUNT=2
  fi
fi

# Update the cluster config file
yq -i ".vip = \"$VIP\"" "$cluster_config"
yq -i ".nodeCount = $NODE_COUNT" "$cluster_config"
yq -i ".controllerCount = $CONTROLLER_COUNT" "$cluster_config"
yq -i ".etcdCount = $ETCD_COUNT" "$cluster_config"

echo "Updated cluster config with: VIP=$VIP, nodeCount=$NODE_COUNT, controllerCount=$CONTROLLER_COUNT, etcdCount=$ETCD_COUNT"

# A failed bootstrap plan (https://github.com/harvester/harvester/issues/12676)
# fails the node wait early. With node_hacks.retry_failed_bootstrap_plan, the
# test resets it instead, if node1's rancher-system-agent journal, read over
# ssh, confirms the failure.
retry_plan=$(yq '.node_hacks.retry_failed_bootstrap_plan // false' "$CONFIG")
ssh_config="$STATE_DIR/ssh_config"
echo "node_hacks.retry_failed_bootstrap_plan: $retry_plan"

# Run the smoke test
echo "Running smoke test to verify the cluster is ready..."
set -x
cd "$SMOKE_DIR"
go test -v -count 1 -timeout 4h ./pkg/cluster -run TestClusterReady \
  -clusterconfig "$cluster_config" \
  -kubeconfig "$KUBECONFIG_FILE" \
  -retry-failed-bootstrap-plan="$retry_plan" \
  -ssh-config "$ssh_config" \
  -ssh-host node1
