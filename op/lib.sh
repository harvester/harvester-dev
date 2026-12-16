#!/bin/bash

# Common library for wait scripts

## golden images related

log() { printf '%s [%s] %s\n' "$(date +'%F %T')" "${SCRIPT_NAME:-?}" "$*"; }
err() { log "ERROR: $*" >&2; }
die() { err "$*"; exit 1; }

require_cmd() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || die "required command not found: $c"
  done
}

# Access checks used instead of a blanket "must be root" gate: verify the
# current user can actually reach the resources a script touches.

# libvirt connection (LIBVIRT_DEFAULT_URI from config.yaml) -- needed by any
# script that does domain start/destroy/dumpxml. We check `virsh uri` (returns
# the URI actually connected) rather than `virsh list`, because list succeeds on
# qemu:///session too -- it just returns an empty set with exit 0. Without this,
# a non-root run that silently fell back to the session would pass here and only
# fail later as a misleading "domain not found".
require_libvirt() {
  local uri
  uri=$("$VIRSH" uri 2>/dev/null) \
    || die "cannot reach libvirt (${LIBVIRT_DEFAULT_URI:-default uri}) as $(id -un) -- check provider.libvirt.uri in config.yaml or your libvirt group membership"
  [[ "$uri" == *system* ]] \
    || die "virsh connected to '$uri' (not system) as $(id -un) -- non-root defaults to qemu:///session which has no domains; set LIBVIRT_DEFAULT_URI"
}

# A file must be readable by the current user.
require_readable() { [[ -r "$1" ]] || die "not readable by $(id -un): $1"; }

# We must be able to create/replace files in the directory holding $1 (covers
# rm + recreate of overlays and writing new golden images). Pass the full path
# of the FILE you intend to write -- the dir checked is its parent. We probe by
# actually creating+removing a temp file rather than testing the `-w` bit, which
# misreports under ACLs / setgid / root-squash (and we deliberately use
# group-writable, non-default-owner dirs here).
require_writable_dir() {
  local d probe; d=$(dirname "$1")
  [[ -d "$d" ]] || die "directory does not exist: $d"
  probe="$d/.wprobe.$$"
  if ( : > "$probe" ) 2>/dev/null; then rm -f "$probe"
  else die "directory not writable by $(id -un): $d"; fi
}

domain_exists() { "$VIRSH" dominfo "$1" >/dev/null 2>&1; }
domain_state()  { "$VIRSH" domstate "$1" 2>/dev/null; }

# Emit "<target> <abs-source-path>" for every *disk* device (skips cdrom/empty).
# Parses domain XML so it handles all source kinds:
#   file   -> <source file='/path'/>            (used as-is)
#   block  -> <source dev='/dev/...'/>           (used as-is)
#   volume -> <source pool='p' volume='v'/>      (resolved via `virsh vol-path`)
domain_disks() {
  local dom="$1" type target raw pool vol path
  while read -r type target raw; do
    [[ -n "$target" && -n "$raw" ]] || continue
    case "$type" in
      file|block)
        printf '%s %s\n' "$target" "$raw"
        ;;
      volume)
        pool="${raw%%/*}"; vol="${raw#*/}"
        path=$("$VIRSH" vol-path --pool "$pool" "$vol" 2>/dev/null) || continue
        [[ -n "$path" ]] && printf '%s %s\n' "$target" "$path"
        ;;
    esac
  done < <("$VIRSH" dumpxml "$dom" 2>/dev/null | awk '
    BEGIN { q=sprintf("%c",39) }
    function attr(line, name,   re,m,plen) {
      re = name "=" q "[^" q "]+" q
      if (!match(line, re)) return ""
      m = substr(line, RSTART, RLENGTH)
      plen = length(name) + 2
      return substr(m, plen+1, length(m) - plen - 1)
    }
    /<disk / { indisk=1; dtype=attr($0,"type"); ddev=attr($0,"device"); dtarget=""; dsrc=""; next }
    indisk && /<source / {
      if (dtype=="file")        dsrc=attr($0,"file")
      else if (dtype=="block")  dsrc=attr($0,"dev")
      else if (dtype=="volume") dsrc=attr($0,"pool") "/" attr($0,"volume")
      next
    }
    indisk && /<target / { if (dtarget=="") dtarget=attr($0,"dev"); next }
    indisk && /<\/disk>/ {
      if (ddev=="disk" && dtarget!="" && dsrc!="" && dsrc!="/") print dtype, dtarget, dsrc
      indisk=0
    }')
}

# Resolve base_dir/repo_id from config.yaml (.golden.*). Private helper.
# repo_id defaults to .provider.domain_prefix; override with .golden.repo_id.
_golden_root() {
  local base_dir repo_id
  base_dir=$(yq -e '.golden.base_dir // "/var/lib/libvirt/images/golden"' "$CONFIG_FILE")
  repo_id=$(yq -e '.golden.repo_id // .provider.domain_prefix' "$CONFIG_FILE")
  printf '%s/%s' "$base_dir" "$repo_id"
}

# Base golden directory (no version); use when operating across all versions.
golden_base_dir() { _golden_root; }

# Directory holding the golden masters for a given version.
# Usage: golden_dir <version>
golden_dir() { printf '%s/%s' "$(_golden_root)" "$1"; }

# Path of the golden image path of a node disk
# Usage: golden_node_disk_path <node> <target> <version>
golden_node_disk_path() { printf '%s/%s__%s.qcow2' "$(golden_dir "$3")" "$1" "$2"; }

# Path of the metadata file of a golden version (written by golden-create).
# Usage: golden_meta_path <version>
golden_meta_path() { printf '%s/meta.yaml' "$(golden_dir "$1")"; }

# Per-node attributes recorded in golden metadata. They must match config.yaml
# for a golden image to be restorable.
GOLDEN_NODE_ATTRS_EXPR='{"ip": .ip, "disks": .disks, "interfaces": .interfaces, "mgmt_interface": .mgmt_interface}'

# Print the recorded attributes of node <index> (0-based) from a YAML file that
# has a `.nodes` list (config.yaml or golden meta.yaml), as one-line JSON so
# the results can be compared as strings.
# Usage: golden_node_attrs <yaml-file> <index>
golden_node_attrs() {
  yq -o=json -I=0 ".nodes[$2] | $GOLDEN_NODE_ATTRS_EXPR" "$1"
}

# Coordinated graceful shutdown of every node; block until all are "shut off".
coordinated_shutdown() {
  local n state deadline all_off
  for n in "${NODES[@]}"; do
    state=$(domain_state "$n" || true)
    if [[ "$state" == "running" || "$state" == "paused" ]]; then
      log "graceful shutdown -> $n"
      "$VIRSH" shutdown "$n" >/dev/null 2>&1 || true
    else
      log "$n already in state: ${state:-undefined}"
    fi
  done

  deadline=$(( $(date +%s) + SHUTDOWN_TIMEOUT ))
  while true; do
    all_off=1
    for n in "${NODES[@]}"; do
      [[ "$(domain_state "$n" 2>/dev/null)" == "shut off" ]] || all_off=0
    done
    (( all_off )) && { log "all nodes shut off"; return 0; }

    if (( $(date +%s) >= deadline )); then
      if (( FORCE_DESTROY_ON_TIMEOUT )); then
        err "shutdown timed out; FORCE_DESTROY_ON_TIMEOUT=1 -> destroying"
        for n in "${NODES[@]}"; do
          [[ "$(domain_state "$n" 2>/dev/null)" == "shut off" ]] \
            || "$VIRSH" destroy "$n" >/dev/null 2>&1 || true
        done
        return 0
      fi
      return 1
    fi
    sleep 3
  done
}

# --- readiness probe (used by boot script) ---------------------------------

ssh_node() {  # ssh_node <host-alias> <remote-cmd>
  # Use the Terraform-generated ssh_config (correct user/key/host-key handling),
  # the same way rke2-env.sh and the wait_* helpers reach the nodes.
  ssh -F "$(get_top_dir)/state/ssh_config" "$1" "$2" 2>/dev/null
}

# Print "<ready> <total>" as seen by the FIRST control-plane node that answers.
# Worker/agent nodes lack the admin kubeconfig, so kubectl there fails or prints
# noise; we accept only output whose 2nd column is a real node STATUS
# (Ready/NotReady) and stop at the first such node. <total> comes from kubectl
# itself, so the readiness gate scales to any node count. "0 0" if none answer.
node_ready_summary() {
  local i host out total ready
  for i in $(seq 1 "${#NODES[@]}"); do
    host="node$i"
    out=$(ssh_node "$host" "$REMOTE_GET_NODES_CMD" || true)
    total=$(printf '%s\n' "$out" | awk '$2=="Ready"||$2=="NotReady"{c++} END{print c+0}')
    (( total > 0 )) || continue
    ready=$(printf '%s\n' "$out" | awk '$2=="Ready"{c++} END{print c+0}')
    printf '%s %s\n' "$ready" "$total"
    return 0
  done
  echo "0 0"
}

# Returns 0 only when the cluster is considered ready.
# Layered so a failing layer short-circuits with a clear log line.
check_cluster_ready() {
  local n ip ready total

  # a) all domains running
  for n in "${NODES[@]}"; do
    [[ "$(domain_state "$n" 2>/dev/null)" == "running" ]] \
      || { log "  waiting: $n not running"; return 1; }
  done

  # b) all node IPs accept TCP/22
  for ip in "${NODE_IPS[@]}"; do
    timeout 5 bash -c ">/dev/tcp/$ip/22" 2>/dev/null \
      || { log "  waiting: $ip ssh not reachable"; return 1; }
  done

  # c) all nodes Ready, as reported by the first control-plane node that answers
  #    (adjust REMOTE_GET_NODES_CMD in config.sh). Wait until ready == total.
  read -r ready total < <(node_ready_summary)
  if (( total == 0 )); then
    log "  waiting: no control-plane node is serving kubectl yet"
    return 1
  fi
  if (( ready < total )); then
    log "  waiting: ${ready}/${total} nodes Ready"
    return 1
  fi

  # >>> add further gates here if needed (etcd endpoint health, Longhorn, ...)
  log "  ${ready}/${total} nodes Ready"
  return 0
}

wait_for_ready() {
  local deadline; deadline=$(( $(date +%s) + READY_TIMEOUT ))
  while true; do
    check_cluster_ready && return 0
    (( $(date +%s) >= deadline )) && return 1
    sleep "$READY_POLL_INTERVAL"
  done
}

# Get the top directory (based on lib.sh location, not caller)
get_top_dir() {
  cd "$( dirname "${BASH_SOURCE[0]}" )/.." &> /dev/null && pwd
}

# Get the config file path
get_config_file() {
  echo "$(get_top_dir)/config.yaml"
}

# Get the kubeconfig file path
get_kubeconfig_file() {
  echo "$(get_top_dir)/kubeconfig"
}

# Get the smoke tests directory path
get_smoke_dir() {
  echo "$(get_top_dir)/smoke"
}

# Get IP from terraform output
# Usage: get_tf_output <tf_dir> <output_name>
get_tf_output() {
  local tf_dir="$1"
  local output_name="$2"
  terraform -chdir="$tf_dir" output -json | jq -r ".${output_name}.value"
}

# Get and validate IP from terraform output
# Usage: get_vm_ip <tf_dir> <output_name> <vm_name>
get_vm_ip() {
  local tf_dir="$1"
  local output_name="$2"
  local vm_name="$3"
  
  local ip=$(get_tf_output "$tf_dir" "$output_name")
  
  if [ -z "$ip" ] || [ "$ip" = "null" ]; then
    echo "Error: Could not retrieve $vm_name IP address from Terraform output" >&2
    exit 1
  fi
  
  echo "$ip"
}

# Wait for SSH connection
# Usage: wait_for_ssh <hostname> <timeout_minutes>
wait_for_ssh() {
  local hostname="$1"
  local timeout_minutes="${2:-1}"
  
  local top_dir=$(get_top_dir)
  local ssh_config="$top_dir/state/ssh_config"
  
  echo "Waiting for $hostname to be up and accepting SSH connections..."
  
  if [ ! -f "$ssh_config" ]; then
    echo "Error: SSH config file not found at $ssh_config" >&2
    echo "Please run 'terraform apply' to generate the SSH config file" >&2
    return 1
  fi
  
  local max_attempts=$((timeout_minutes * 12))
  local count=0
  
  while true; do
    if ssh -F "$ssh_config" "$hostname" "echo SSH connection successful && exit" 2>/dev/null; then
      echo "SSH connection to $hostname successful!"
      return 0
    else
      echo "Not yet up. Retrying in 5 seconds..."
      sleep 5
    fi
    
    count=$((count + 1))
    if [ $count -ge $max_attempts ]; then
      echo "Error: SSH connection to $hostname did not become available after $timeout_minutes minute(s)"
      return 1
    fi
  done
}

# Wait for cloud-init to finish
# Usage: wait_for_cloudinit <hostname> <timeout_minutes>
wait_for_cloudinit() {
  local hostname="$1"
  local timeout_minutes="${2:-1}"
  
  local top_dir=$(get_top_dir)
  local ssh_config="$top_dir/state/ssh_config"
  
  echo "Waiting for cloud-init on $hostname to finish..."
  
  if [ ! -f "$ssh_config" ]; then
    echo "Error: SSH config file not found at $ssh_config" >&2
    echo "Please run 'terraform apply' to generate the SSH config file" >&2
    return 1
  fi
  
  local max_attempts=$((timeout_minutes * 12))
  local count=0
  
  while true; do
    if ssh -F "$ssh_config" "$hostname" "test -f /var/lib/cloud/instance/boot-finished" 2>/dev/null; then
      echo "Cloud-init on $hostname finished!"
      return 0
    else
      echo "Cloud-init not yet finished. Retrying in 5 seconds..."
      sleep 5
    fi
    
    count=$((count + 1))
    if [ $count -ge $max_attempts ]; then
      echo "Error: Cloud-init on $hostname did not finish after $timeout_minutes minute(s)"
      return 1
    fi
  done
}

# Start a libvirt domain if it's not already running
# Usage: libvirt_start_domain <domain_name>
libvirt_start_domain() {
  local domain_name="$1"
  
  if [ -z "$domain_name" ]; then
    echo "Error: domain_name is required" >&2
    return 1
  fi
  
  # Check if domain is already running
  local state=$(virsh domstate "$domain_name" 2>/dev/null || echo "not-found")
  
  if [ "$state" = "running" ]; then
    echo "Domain $domain_name is already running, skipping..."
    return 0
  elif [ "$state" = "not-found" ]; then
    echo "Error: Domain $domain_name not found" >&2
    return 1
  else
    echo "Starting domain $domain_name (current state: $state)..."
    virsh start "$domain_name"
    return $?
  fi
}

# Destroy (forcefully shut down) a libvirt domain if it's running
# Usage: libvirt_destroy_domain <domain_name>
libvirt_destroy_domain() {
  local domain_name="$1"
  
  if [ -z "$domain_name" ]; then
    echo "Error: domain_name is required" >&2
    return 1
  fi
  
  # Check if domain exists and get its state
  local state
  state=$(virsh domstate "$domain_name" 2>/dev/null || echo "not-found")
  state=$(echo "$state" | tr -d '\n')

  if [ "$state" = "not-found" ]; then
    echo "Warning: Domain $domain_name not found" >&2
    return 0
  elif [ "$state" = "shut off" ]; then
    echo "Domain $domain_name is already shut off, skipping..."
    return 0
  else
    echo "Destroying domain $domain_name (current state: $state)..."
    virsh destroy "$domain_name"
    return $?
  fi
}

# Gracefully shutdown a libvirt domain if it's running
# Usage: libvirt_shutdown_domain <domain_name>
libvirt_shutdown_domain() {
  local domain_name="$1"
  
  if [ -z "$domain_name" ]; then
    echo "Error: domain_name is required" >&2
    return 1
  fi
  
  # Check if domain exists and get its state
  local state=$(virsh domstate "$domain_name" 2>/dev/null || echo "not-found")
  
  if [ "$state" = "not-found" ]; then
    echo "Error: Domain $domain_name not found" >&2
    return 1
  elif [ "$state" = "shut off" ]; then
    echo "Domain $domain_name is already shut off, skipping..."
    return 0
  else
    echo "Shutting down domain $domain_name gracefully (current state: $state)..."
    virsh shutdown "$domain_name"
    return $?
  fi
}

# Create a snapshot of a libvirt domain
# Usage: libvirt_snapshot_domain <domain_name> <snapshot_name>
libvirt_snapshot_domain() {
  local domain_name="$1"
  local snapshot_name="$2"
  
  if [ -z "$domain_name" ]; then
    echo "Error: domain_name is required" >&2
    return 1
  fi
  
  if [ -z "$snapshot_name" ]; then
    echo "Error: snapshot_name is required" >&2
    return 1
  fi
  
  # Check if domain exists
  local state=$(virsh domstate "$domain_name" 2>/dev/null || echo "not-found")
  
  if [ "$state" = "not-found" ]; then
    echo "Error: Domain $domain_name not found" >&2
    return 1
  fi
  
  echo "Creating snapshot '$snapshot_name' for domain $domain_name (current state: $state)..."
  virsh snapshot-create-as --domain "$domain_name" --name "$snapshot_name" --description "Snapshot created on $(date)"
  
  if [ $? -eq 0 ]; then
    echo "Snapshot '$snapshot_name' created successfully for $domain_name"
    return 0
  else
    echo "Error: Failed to create snapshot '$snapshot_name' for $domain_name" >&2
    return 1
  fi
}

# Revert a libvirt domain to a snapshot
# Usage: libvirt_revert_snapshot <domain_name> <snapshot_name>
libvirt_revert_snapshot() {
  local domain_name="$1"
  local snapshot_name="$2"
  
  if [ -z "$domain_name" ]; then
    echo "Error: domain_name is required" >&2
    return 1
  fi
  
  if [ -z "$snapshot_name" ]; then
    echo "Error: snapshot_name is required" >&2
    return 1
  fi
  
  # Check if domain exists
  local state=$(virsh domstate "$domain_name" 2>/dev/null || echo "not-found")
  
  if [ "$state" = "not-found" ]; then
    echo "Error: Domain $domain_name not found" >&2
    return 1
  fi
  
  # Check if snapshot exists
  if ! virsh snapshot-list "$domain_name" --name | grep -q "^${snapshot_name}$"; then
    echo "Error: Snapshot '$snapshot_name' not found for domain $domain_name" >&2
    return 1
  fi
  
  echo "Reverting domain $domain_name to snapshot '$snapshot_name' (current state: $state)..."
  virsh snapshot-revert --domain "$domain_name" --snapshotname "$snapshot_name"
  
  if [ $? -eq 0 ]; then
    echo "Domain $domain_name successfully reverted to snapshot '$snapshot_name'"
    return 0
  else
    echo "Error: Failed to revert $domain_name to snapshot '$snapshot_name'" >&2
    return 1
  fi
}

# List all snapshots for a libvirt domain
# Usage: libvirt_list_snapshots <domain_name>
libvirt_list_snapshots() {
  local domain_name="$1"
  
  if [ -z "$domain_name" ]; then
    echo "Error: domain_name is required" >&2
    return 1
  fi
  
  # Check if domain exists
  local state=$(virsh domstate "$domain_name" 2>/dev/null || echo "not-found")
  
  if [ "$state" = "not-found" ]; then
    echo "Error: Domain $domain_name not found" >&2
    return 1
  fi
  
  echo "Snapshots for domain $domain_name:"
  virsh snapshot-list "$domain_name"
  return $?
}

# Delete all snapshots for a libvirt domain
# Usage: libvirt_delete_all_snapshots <domain_name>
libvirt_delete_all_snapshots() {
  local domain_name="$1"
  
  if [ -z "$domain_name" ]; then
    echo "Error: domain_name is required" >&2
    return 1
  fi
  
  # Check if domain exists
  local state=$(virsh domstate "$domain_name" 2>/dev/null || echo "not-found")
  
  if [ "$state" = "not-found" ]; then
    echo "Error: Domain $domain_name not found" >&2
    return 1
  fi
  
  # Get list of all snapshot names
  local snapshots=$(virsh snapshot-list "$domain_name" --name 2>/dev/null)
  
  if [ -z "$snapshots" ]; then
    echo "No snapshots found for domain $domain_name"
    return 0
  fi
  
  echo "Deleting all snapshots for domain $domain_name..."
  local count=0
  local failed=0
  
  while IFS= read -r snapshot_name; do
    if [ -n "$snapshot_name" ]; then
      echo "  Deleting snapshot: $snapshot_name"
      if virsh snapshot-delete --domain "$domain_name" --snapshotname "$snapshot_name" 2>/dev/null; then
        count=$((count + 1))
      else
        echo "  Error: Failed to delete snapshot '$snapshot_name'" >&2
        failed=$((failed + 1))
      fi
    fi
  done <<< "$snapshots"
  
  if [ $failed -eq 0 ]; then
    echo "Successfully deleted $count snapshot(s) for $domain_name"
    return 0
  else
    echo "Deleted $count snapshot(s), but $failed failed for $domain_name" >&2
    return 1
  fi
}

# Upload a file to a remote host using scp
# Usage: ssh_upload <hostname> <local_path> <remote_path>
ssh_upload() {
  local hostname="$1"
  local local_path="$2"
  local remote_path="$3"
  
  if [ -z "$hostname" ] || [ -z "$local_path" ] || [ -z "$remote_path" ]; then
    echo "Error: hostname, local_path, and remote_path are required" >&2
    echo "Usage: ssh_upload <hostname> <local_path> <remote_path>" >&2
    return 1
  fi
  
  local top_dir=$(get_top_dir)
  local ssh_config="$top_dir/state/ssh_config"
  
  if [ ! -f "$ssh_config" ]; then
    echo "Error: SSH config file not found at $ssh_config" >&2
    echo "Please run 'terraform apply' to generate the SSH config file" >&2
    return 1
  fi
  
  if [ ! -f "$local_path" ] && [ ! -d "$local_path" ]; then
    echo "Error: Local path does not exist: $local_path" >&2
    return 1
  fi
  
  echo "Uploading $local_path to $hostname:$remote_path..."
  scp -F "$ssh_config" "$local_path" "$hostname:$remote_path"
  return $?
}

# Execute a command on a remote host using ssh
# Usage: ssh_exec <hostname> <command>
ssh_exec() {
  local hostname="$1"
  shift  # Remove first argument, leaving the command
  local command="$@"
  
  if [ -z "$hostname" ] || [ -z "$command" ]; then
    echo "Error: hostname and command are required" >&2
    echo "Usage: ssh_exec <hostname> <command>" >&2
    return 1
  fi
  
  local top_dir=$(get_top_dir)
  local ssh_config="$top_dir/state/ssh_config"
  
  if [ ! -f "$ssh_config" ]; then
    echo "Error: SSH config file not found at $ssh_config" >&2
    echo "Please run 'terraform apply' to generate the SSH config file" >&2
    return 1
  fi
  
  echo "Executing on $hostname: $command" >&2
  ssh -F "$ssh_config" "$hostname" "$command"
  return $?
}

# Get the osImage of the first node in the cluster.
# Usage: get_first_node_os_image <kubeconfig_path>
get_first_node_os_image() {
  local kubeconfig="$1"
  local first_node
  first_node=$(kubectl get nodes --kubeconfig="$kubeconfig" \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null) || return 1

  [[ -n "$first_node" ]] || return 1

  kubectl get node "$first_node" --kubeconfig="$kubeconfig" \
    -o jsonpath='{.status.nodeInfo.osImage}' 2>/dev/null
}

# Get a Harvester setting.
# Usage: get_harvester_setting <setting_name> <kubeconfig_path>
get_harvester_setting() {
  local setting_name="$1"
  local kubeconfig="$2"

  kubectl get settings.harvesterhci.io "$setting_name" \
    --kubeconfig="$kubeconfig" -o jsonpath='{.value}' 2>/dev/null
}

# Print a list of {registry, endpoint} as one-line JSON with sorted keys, e.g.
# {"docker.io":["http://172.17.0.1:5000"]}, so two sets compare as strings.
# Usage: registry_mirrors_json <yaml-file> <yq-path>
registry_mirrors_json() {
  local list
  list=$(yq -o=json "$2 // []" "$1") || return
  jq -cS 'reduce .[] as $m ({}; .[$m.registry] = [$m.endpoint])' <<<"$list"
}
