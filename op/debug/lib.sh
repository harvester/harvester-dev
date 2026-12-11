#!/bin/bash
# Shared code of the debug scripts (collect-logs.sh, support-bundle.sh).
# Source-only; the caller sets SCRIPT_NAME for log lines.
#
# Best effort: every probe has a timeout and its failure is recorded in the
# output instead of stopping the script, so a dead node or an unreachable
# cluster does not prevent collecting the rest.
#
# Files known to hold secrets are not collected (config.yaml, kubeconfig,
# the node configs served by the admin node, /oem and /etc/rancher on the
# nodes), and collected text goes through a redaction filter. Still review
# the output before sharing it.

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib.sh"

TOP_DIR=$(get_top_dir)
CONFIG_FILE=$(get_config_file)
KUBECONFIG_FILE=$(get_kubeconfig_file)
SSH_CONFIG="$TOP_DIR/state/ssh_config"

require_cmd yq virsh ssh timeout
[ -f "$CONFIG_FILE" ] || die "config file not found: $CONFIG_FILE"

PREFIX=$(yq '.provider.domain_prefix' "$CONFIG_FILE")
NODE_COUNT=$(yq '.node_count' "$CONFIG_FILE")
uri=$(yq '.provider.libvirt.uri // ""' "$CONFIG_FILE")
[ -n "$uri" ] && export LIBVIRT_DEFAULT_URI="$uri"

# init_out [<output-dir>]: create the output dir and the SUMMARY header.
# Default: debug/logs-<timestamp>.
init_out() {
  OUT="${1:-$TOP_DIR/debug/logs-$(date +%Y%m%d-%H%M%S)}"
  # task runs the scripts from op/, so resolve a relative path against the
  # directory task was called from
  [[ "$OUT" == /* ]] || OUT="${CALLER_DIR:-$PWD}/$OUT"
  mkdir -p "$OUT" || die "cannot create output dir: $OUT"
  OUT=$(cd "$OUT" && pwd)
  SUMMARY="$OUT/SUMMARY.txt"
  {
    echo "Collected at: $(date -u +'%F %T') UTC"
    echo "Host: $(uname -n)"
    echo
    echo "Domains:"
    timeout 30 virsh list --all 2>&1 | awk -v p="${PREFIX}-" 'NR <= 2 || index($2, p) == 1'
    echo
  } >"$SUMMARY"
}

# run <file> <timeout> <cmd>...: save the output of a command into
# $OUT/<file>, with the command line and its exit code. The command is
# logged as $RUN_DESC if set, else as the command line.
run() {
  local file="$OUT/$1" t="$2" rc desc
  shift 2
  desc="${RUN_DESC:-$*}"
  mkdir -p "$(dirname "$file")"
  log "$desc (timeout ${t}s) > ${file#"$OUT"/}"
  {
    echo "\$ $*"
    timeout --kill-after=10 "$t" "$@"
    rc=$?
    # keep the markers on their own line (e.g. after kubectl -o jsonpath)
    [ -n "$(tail -c 1 "$file")" ] && echo
    [ "$rc" = 124 ] && echo "[timed out after ${t}s]"
    echo "[exit $rc]"
  } >"$file" 2>&1
  if [ "$rc" = 124 ]; then
    log "WARN: $desc: timed out after ${t}s"
  elif [ "$rc" != 0 ]; then
    log "WARN: $desc: exit $rc"
  fi
}

# ok <file>: the command saved by run() in $OUT/<file> succeeded
ok() { [ "$(tail -n 1 "$OUT/$1" 2>/dev/null)" = "[exit 0]" ]; }

# output <file>: the output of the command saved by run() in $OUT/<file>
output() { sed '1d;$d' "$OUT/$1"; }

# remote <host> <file> <timeout> <remote-cmd>
remote() {
  RUN_DESC="$1: $4" run "$2" "$3" ssh -F "$SSH_CONFIG" -o BatchMode=yes "$1" "$4"
}

reachable() {
  log "$1: checking ssh (timeout 20s)"
  timeout 20 ssh -F "$SSH_CONFIG" -o BatchMode=yes "$1" true >/dev/null 2>&1
}

summary() { echo "$*" >>"$SUMMARY"; }

collect_host() {
  local net dom d

  log "collecting host"
  run host/virsh-list.txt 30 virsh list --all
  run host/virsh-net-list.txt 30 virsh net-list --all
  for net in $(timeout 30 virsh net-list --name 2>/dev/null); do
    run "host/net-dhcp-leases-$net.txt" 30 virsh net-dhcp-leases "$net"
  done
  run host/df.txt 30 df -h
  run host/free.txt 30 free -m

  for dom in $(timeout 30 virsh list --all --name 2>/dev/null | grep "^${PREFIX}-"); do
    d="host/domains/$dom"
    run "$d/dominfo.txt" 30 virsh dominfo "$dom"
    run "$d/domiflist.txt" 30 virsh domiflist "$dom"
    run "$d/domblklist.txt" 30 virsh domblklist "$dom"
    # The serial console has no log file; a screenshot of the graphical
    # console shows where a node is stuck (installer, emergency shell, ...).
    # virsh picks the file extension (png or ppm) from the image format.
    if [ "$(timeout 30 virsh domstate "$dom" 2>/dev/null)" = "running" ]; then
      log "virsh screenshot $dom (timeout 30s) > $d/"
      if ! (cd "$OUT/$d" && timeout 30 virsh screenshot "$dom" >/dev/null 2>&1); then
        log "WARN: virsh screenshot $dom failed"
        echo "screenshot failed" >"$OUT/$d/screenshot-failed.txt"
      fi
    fi
    # usually readable by root only
    if [ -r "/var/log/libvirt/qemu/$dom.log" ]; then
      log "tail /var/log/libvirt/qemu/$dom.log > $d/qemu.log"
      tail -n 2000 "/var/log/libvirt/qemu/$dom.log" >"$OUT/$d/qemu.log"
    else
      log "skip /var/log/libvirt/qemu/$dom.log: not readable"
    fi
  done

  if command -v docker >/dev/null 2>&1; then
    run host/artifacts-server.log 60 docker logs --tail 5000 "${PREFIX}-artifacts-server"
  fi
}

collect_admin() {
  local d=admin

  if ! reachable admin; then
    log "WARN: admin: ssh unreachable, skipped"
    summary "admin: ssh unreachable"
    return
  fi
  summary "admin: ssh ok"
  log "collecting admin node"
  # dnsmasq (DHCP/TFTP for the PXE install) logs to syslog
  remote admin "$d/messages.log" 60 'sudo tail -n 20000 /var/log/messages'
  # shows which installer files the nodes fetched; /www holds the node
  # configs with the cluster token, never collect those
  remote admin "$d/nginx-access.log" 60 'sudo tail -n 20000 /var/log/nginx/access.log'
  remote admin "$d/nginx-error.log" 60 'sudo tail -n 5000 /var/log/nginx/error.log'
  remote admin "$d/dnsmasq-leases.txt" 30 'cat /var/lib/misc/dnsmasq.leases'
  remote admin "$d/network.txt" 30 'ip addr; ip route; sudo iptables-save'
}

collect_node() {
  local host="$1" d="nodes/$1" unit

  if ! reachable "$host"; then
    log "WARN: $host: ssh unreachable, skipped"
    summary "$host: ssh unreachable"
    return
  fi
  summary "$host: ssh ok"
  log "collecting $host"
  remote "$host" "$d/system.txt" 60 \
    'uptime; cat /etc/os-release; ip addr; ip route; df -h; free -m'
  remote "$host" "$d/systemctl-failed.txt" 30 'sudo systemctl --failed --no-pager'
  remote "$host" "$d/journal-boots.txt" 30 'sudo journalctl --list-boots --no-pager'
  for unit in rancherd rke2-server rke2-agent rancher-system-agent; do
    remote "$host" "$d/journal-$unit.log" 120 \
      "sudo journalctl -b --no-pager -n 50000 -u $unit"
  done
  remote "$host" "$d/journal.log" 180 'sudo journalctl -b --no-pager -n 200000'
  remote "$host" "$d/crictl-ps.txt" 60 \
    'sudo /var/lib/rancher/rke2/bin/crictl --config /var/lib/rancher/rke2/agent/etc/crictl.yaml ps -a'
  remote "$host" "$d/kubectl-get-nodes.txt" 60 'sudo -i kubectl get nodes -o wide'
}

# collect all nodes in parallel
collect_nodes() {
  local i pids=()

  if [ ! -f "$SSH_CONFIG" ]; then
    summary "nodes: $SSH_CONFIG not found"
    return
  fi
  for i in $(seq 1 "$NODE_COUNT"); do
    collect_node "node$i" &
    pids+=($!)
  done
  wait "${pids[@]}"
}

# Where kubectl runs: "host", or a node alias (nodeN) to run it over ssh.
# Set by pick_kubectl; KC_OK=1 once one passed the readiness check.
KC_VIA=""
KC_TRIED=0
KC_OK=0

# kc_cmd <kubectl-args>...: set KCMD to the command line running kubectl
# with these args where KC_VIA says. Args are quoted for the remote shell.
kc_cmd() {
  if [ "$KC_VIA" = host ]; then
    KCMD=(kubectl --kubeconfig "$KUBECONFIG_FILE" --request-timeout=30s "$@")
  else
    KCMD=(ssh -F "$SSH_CONFIG" -o BatchMode=yes "$KC_VIA"
      "sudo -i kubectl --request-timeout=30s $(printf '%q ' "$@")")
  fi
}

# k <file> <timeout> <kubectl-args>...: run kubectl, saving the output
k() {
  local file="$1" t="$2"
  shift 2
  kc_cmd "$@"
  RUN_DESC="kubectl $* (via $KC_VIA)" run "$file" "$t" "${KCMD[@]}"
}

# kq <kubectl-args>...: run kubectl for a value the script needs; prints
# stdout only, nothing is saved or logged
kq() {
  kc_cmd "$@"
  timeout --kill-after=10 60 "${KCMD[@]}" </dev/null 2>/dev/null
}

# Use kubectl on the host if possible, else on the first node that serves
# the API: the host may lack kubectl, or the VIP may be down while the
# nodes are up. Every attempt is saved in cluster/readyz-<via>.txt.
pick_kubectl() {
  local i host

  if [ "$KC_TRIED" = 1 ]; then
    [ "$KC_OK" = 1 ]
    return
  fi
  KC_TRIED=1

  if [ ! -f "$KUBECONFIG_FILE" ]; then
    log "WARN: no kubeconfig at $KUBECONFIG_FILE, skip kubectl on host"
  elif ! command -v kubectl >/dev/null 2>&1; then
    log "WARN: kubectl not found in PATH ($PATH), skip kubectl on host"
  else
    KC_VIA=host
    try_kubectl && return 0
  fi

  [ -f "$SSH_CONFIG" ] || return 1
  for i in $(seq 1 "$NODE_COUNT"); do
    host="node$i"
    # skip nodes already found unreachable by the node collection
    grep -qx "$host: ssh unreachable" "$SUMMARY" && continue
    grep -qx "$host: ssh ok" "$SUMMARY" || reachable "$host" || continue
    KC_VIA=$host
    try_kubectl && return 0
  done
  return 1
}

try_kubectl() {
  local file="cluster/readyz-$KC_VIA.txt"
  k "$file" 60 get --raw /readyz
  if ok "$file"; then
    KC_OK=1
    summary "cluster: API ready (kubectl via $KC_VIA)"
    return 0
  fi
  summary "cluster: API not ready via $KC_VIA, see $file:"
  output "$file" | tail -n 3 | sed 's/^/  /' >>"$SUMMARY"
  return 1
}

collect_cluster() {
  log "collecting cluster"
  if ! pick_kubectl; then
    log "WARN: no working kubectl, skip cluster"
    summary "cluster: skipped, no working kubectl"
    return
  fi
  k cluster/nodes.txt 60 get nodes -o wide
  k cluster/nodes-describe.txt 120 describe nodes
  k cluster/pods.txt 60 get pods -A -o wide
  k cluster/events.txt 60 get events -A --sort-by=.lastTimestamp
  # how Rancher sees the nodes joining the local cluster
  k cluster/provisioning-clusters.yaml 60 get clusters.provisioning.cattle.io -A -o yaml
  k cluster/machines.txt 60 get machines.cluster.x-k8s.io -A -o wide
  k cluster/managedcharts.txt 60 get managedcharts.management.cattle.io -A
}

# Mask values of keys that look secret, and RKE2 join tokens. Best effort.
redact() {
  local key="(token|password|passwd|secret)[A-Za-z_-]*[\"']?[[:space:]]*[:=][[:space:]]*"
  find "$OUT" -type f \( -name '*.txt' -o -name '*.log' -o -name '*.yaml' \) -print0 |
    xargs -0 -r sed -i -E \
      -e 's/(K10[0-9a-f]{16,})::[^[:space:]"]+/\1::<redacted>/g' \
      -e "s/(${key})\"[^\"]*\"/\1\"<redacted>\"/gI" \
      -e "s/(${key})'[^']*'/\1'<redacted>'/gI" \
      -e "s/(${key})[^\"'[:space:],}]+/\1<redacted>/gI"
}

# finish: add the cluster nodes to SUMMARY, mask secrets, print SUMMARY
finish() {
  if [ -f "$OUT/cluster/nodes.txt" ]; then
    { echo; echo "Nodes:"; output cluster/nodes.txt; } >>"$SUMMARY"
  fi
  log "masking secrets in collected files"
  redact
  log "logs collected in $OUT"
  cat "$SUMMARY"
}
