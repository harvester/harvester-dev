#!/bin/bash
# Generate an isolated harvester-dev configuration directory:
# DIR/config.yaml and DIR/state/keys/id_rsa{,.pub}. Several environments
# (dev setups, CI runners, ...) can then share one host without collisions.
#
# Subnets, VNC ports and bridge names are picked so they do not collide with
# the host or with configs generated earlier on the same host. They are
# kept as host-local reservations (one file per prefix) and allocation is
# serialized with flock, so concurrent runs get distinct resources.
#
# Touches the repository's own config.yaml and state/ only when DIR is the
# repository itself (--output ./).
set -euo pipefail

# Builtins only up to check_tools, so --help works without any tool.
SCRIPT_SRC="${BASH_SOURCE[0]}"
[[ "$SCRIPT_SRC" == */* ]] || SCRIPT_SRC="./$SCRIPT_SRC"
SCRIPT_DIR="$(cd "${SCRIPT_SRC%/*}" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SAMPLE="$ROOT_DIR/config.yaml.sample"

# Fixed paths, so every user on a host shares the same reservations and
# lock. Not under /var/tmp, which systemd-tmpfiles cleans up on many
# distros. Reservations live directly in the admin-created (root-owned)
# dir: on a sticky dir the dir owner may delete anyone's files, so no
# ordinary user should own it.
STATE_DIR=/var/lib/harvester-dev
LOCK_FILE="$STATE_DIR/lock"
VNC_PORT_MIN=5920
VNC_PORT_MAX=5999
# Ports reserved per config: nodes first, then iso_boot nodes.
VNC_NODE_SLOTS=10
VNC_ISO_SLOTS=10

usage() {
  local text
  IFS= read -r -d '' text <<EOF || true
Usage: $0 --prefix PREFIX --output DIR [--force [--new-keys]] [--no-reserve]

Generate DIR/config.yaml and DIR/state/keys/id_rsa{,.pub} for an isolated environment.

  --prefix PREFIX  domain prefix, lowercase letters, digits and '-',
                   starting with a letter, at most 32 characters
  --output DIR     output directory
  --force          overwrite DIR/config.yaml and release any previous
                   reservation of PREFIX or DIR; an existing SSH key pair in
                   DIR/state/keys is kept
  --new-keys       with --force, also replace the SSH key pair (locks you
                   out of VMs and golden images that use the old key)
  --no-reserve     quick local config: do not lock or write a reservation
                   (no host setup needed); existing reservations are
                   still avoided if readable, but the result is not
                   reserved

Without --force, existing DIR/config.yaml or DIR/state/keys/id_rsa* is an
error. DIR may be a harvester-dev checkout itself (--output ./).

Reservations (<prefix>.yaml) and the lock are kept in $STATE_DIR,
shared by all users of the host. One-time host setup:
  sudo install -d -m 1777 $STATE_DIR
EOF
  printf '%s' "$text"
  exit 1
}

log() { echo "generate-config: $*" >&2; }
die() { log "error: $*"; exit 1; }

PREFIX="" OUTPUT="" FORCE=false NEW_KEYS=false NO_RESERVE=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --prefix) [[ $# -ge 2 ]] || usage; PREFIX="$2"; shift 2 ;;
    --output) [[ $# -ge 2 ]] || usage; OUTPUT="$2"; shift 2 ;;
    --force)  FORCE=true; shift ;;
    --new-keys) NEW_KEYS=true; shift ;;
    --no-reserve) NO_RESERVE=true; shift ;;
    -h|--help) usage ;;
    *) log "unknown argument: $1"; usage ;;
  esac
done

[[ -n "$PREFIX" && -n "$OUTPUT" ]] || usage
[[ "$PREFIX" =~ ^[a-z][a-z0-9-]{0,31}$ && "$PREFIX" != *- ]] ||
  die "invalid prefix '$PREFIX': use [a-z][a-z0-9-]*, at most 32 chars, not ending in '-'"
# Check every tool this script and its helpers (plan-networks.sh,
# generate-mac-addresses.sh, validate-config.py) need before any side
# effect, and report all problems at once. virsh is optional.
check_tools() {
  local cmd missing=() hints=() yq_version
  for cmd in yq python3 ssh-keygen flock ip ss sha1sum awk sed grep cut tr \
    sort uniq stat mktemp mkdir mv cp rm chmod cat date dirname id; do
    command -v "$cmd" >/dev/null || missing+=("$cmd")
  done
  if [[ " ${missing[*]} " == *" yq "* ]]; then
    hints+=("install yq (mikefarah v4) with ./scripts/install-yq.sh")
  else
    yq_version=$(yq --version 2>&1 || true)
    if [[ "$yq_version" != *mikefarah* || ! "$yq_version" =~ version\ v?4\. ]]; then
      missing+=("yq (mikefarah v4)")
      hints+=("found '$yq_version' at $(command -v yq), which is not mikefarah yq v4 (the Python yq has the same name but other syntax); install it with ./scripts/install-yq.sh")
    fi
  fi
  if [[ " ${missing[*]} " != *" python3 "* ]] &&
    ! python3 -c 'import yaml' 2>/dev/null; then
    missing+=("PyYAML")
    hints+=("install the python3-PyYAML (SUSE/Fedora) or python3-yaml (Debian/Ubuntu) package")
  fi
  ((${#missing[@]} == 0)) && return 0
  local list
  list=$(IFS=$'\t'; echo "${missing[*]}")
  log "error: missing required tools: ${list//$'\t'/, }"
  for cmd in "${hints[@]}"; do log "  hint: $cmd"; done
  exit 1
}
check_tools

mkdir -p "$OUTPUT"
OUTPUT="$(cd "$OUTPUT" && pwd)"
[[ "$NEW_KEYS" != true || "$FORCE" == true ]] || die "--new-keys requires --force"
if [[ -e "$OUTPUT/config.yaml" && "$FORCE" != true ]]; then
  die "$OUTPUT/config.yaml already exists, use --force to regenerate"
fi

# Existing SSH keys may be in use by VMs and golden images: never replace
# them unless asked to with --force --new-keys.
KEY_DIR="$OUTPUT/state/keys"
KEEP_KEYS=false
if [[ -e "$KEY_DIR/id_rsa" || -e "$KEY_DIR/id_rsa.pub" ]]; then
  if [[ "$FORCE" != true ]]; then
    die "SSH keys exist in $KEY_DIR; use --force to regenerate config.yaml and keep them, or --force --new-keys to replace them"
  elif [[ "$NEW_KEYS" != true ]]; then
    [[ -f "$KEY_DIR/id_rsa" && -f "$KEY_DIR/id_rsa.pub" ]] ||
      die "incomplete SSH key pair in $KEY_DIR (need id_rsa and id_rsa.pub); use --force --new-keys to replace it"
    KEEP_KEYS=true
  fi
fi

# ---------------------------------------------------------------------------
# IPv4 helpers
# ---------------------------------------------------------------------------
ip2int() {
  local IFS=. a b c d
  read -r a b c d <<<"$1"
  echo $(((a << 24) | (b << 16) | (c << 8) | d))
}

# Print "start end" integers for an IPv4 CIDR (a bare address is a /32).
cidr_range() {
  local addr="${1%/*}" len=32 ip mask
  [[ "$1" == */* ]] && len="${1#*/}"
  ip=$(ip2int "$addr")
  mask=$(((0xffffffff << (32 - len)) & 0xffffffff))
  echo "$((ip & mask)) $(((ip & mask) | (~mask & 0xffffffff)))"
}

netmask2len() {
  local n len=0
  n=$(ip2int "$1")
  while ((n & 0x80000000)); do len=$((len + 1)); n=$(((n << 1) & 0xffffffff)); done
  echo "$len"
}

IPV4_CIDR_RE='^([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?$'

# ---------------------------------------------------------------------------
# libvirt
# ---------------------------------------------------------------------------
if [[ -S /var/run/libvirt/virtqemud-sock ]]; then
  LIBVIRT_URI="qemu:///system?socket=/var/run/libvirt/virtqemud-sock"
else
  LIBVIRT_URI="qemu:///system?socket=/var/run/libvirt/libvirt-sock"
fi

# Probes use a read-only connection. LIBVIRT_URI (written to config.yaml)
# names the read-write socket, which overrides -r and asks polkit for
# org.libvirt.unix.manage. stdin is /dev/null so polkit can never prompt.
LIBVIRT_RO_URI="qemu:///system"
virsh_ro() { virsh -r -c "$LIBVIRT_RO_URI" "$@" </dev/null; }

VIRSH_OK=false
if command -v virsh >/dev/null && virsh_ro net-list --all --name >/dev/null 2>&1; then
  VIRSH_OK=true
else
  log "warning: cannot query libvirt read-only at $LIBVIRT_RO_URI; libvirt networks and domains not checked"
fi

libvirt_networks() {
  [[ "$VIRSH_OK" == true ]] || return 0
  virsh_ro net-list --all --name | sed '/^$/d'
}

# Print CIDRs of all libvirt networks, active or not.
libvirt_cidrs() {
  local net
  for net in $(libvirt_networks); do
    virsh_ro net-dumpxml "$net" 2>/dev/null |
      python3 -c '
import sys, xml.etree.ElementTree as ET
for ip in ET.parse(sys.stdin).getroot().iter("ip"):
    if ip.get("family", "ipv4") != "ipv4" or not ip.get("address"):
        continue
    if ip.get("prefix"):
        print(ip.get("address") + "/" + ip.get("prefix"))
    elif ip.get("netmask"):
        print(ip.get("address") + " " + ip.get("netmask"))
    else:
        print(ip.get("address") + "/24")
' | while read -r addr mask; do
        if [[ -n "${mask:-}" ]]; then
          echo "$addr/$(netmask2len "$mask")"
        else
          echo "$addr"
        fi
      done
  done
}

# ---------------------------------------------------------------------------
# Reservations: $STATE_DIR/<prefix>.yaml, written with yq. Every field is
# optional when reading, so a hand-written partial reservation still works.
# ---------------------------------------------------------------------------
READ_RESERVATIONS=true
res_files() {
  local f
  [[ "$READ_RESERVATIONS" == true ]] || return 0
  for f in "$STATE_DIR"/*.yaml; do
    [[ -f "$f" ]] && echo "$f"
  done
  return 0
}

# res_query EXPR: evaluate EXPR on every reservation (one yq call, each file
# on its own) and print the results; prints nothing without reservations.
res_query() {
  local files
  mapfile -t files < <(res_files)
  ((${#files[@]})) || return 0
  yq -N "$1" "${files[@]}" || die "cannot read reservations in $STATE_DIR"
}

# Print "PREFIX<TAB>OUTPUT<TAB>FILE" per reservation, '-' for a missing field.
res_owners() {
  res_query '(.prefix // "-" | tostring) + "\t" + (.output // "-" | tostring) + "\t" + filename'
}

# ---------------------------------------------------------------------------
# Lock and release previous reservations
# ---------------------------------------------------------------------------
if [[ "$NO_RESERVE" == true ]]; then
  # Read only: avoid existing reservations, but never create, lock or write.
  if [[ -d "$STATE_DIR" && -r "$STATE_DIR" && -x "$STATE_DIR" ]]; then
    log "--no-reserve: reading existing reservations in $STATE_DIR (no lock)"
  else
    log "--no-reserve: no readable reservations at $STATE_DIR, checking the host only"
    READ_RESERVATIONS=false
  fi
  while IFS=$'\t' read -r owner_prefix owner_output f; do
    if [[ "$owner_prefix" == "$PREFIX" || "$owner_output" == "$OUTPUT" ]]; then
      die "prefix '$owner_prefix' is reserved for $owner_output ($f); use another prefix and output, or run without --no-reserve"
    fi
  done < <(res_owners)
else
  # Environments may belong to different Unix users: the dir is sticky
  # 1777 (like /tmp) and the lock 0666.
  [[ -d "$STATE_DIR" ]] ||
    die "$STATE_DIR does not exist; create it once per host with: sudo install -d -m 1777 $STATE_DIR"
  [[ -w "$STATE_DIR" && -x "$STATE_DIR" ]] ||
    die "$STATE_DIR is not writable by $(id -un); it needs mode 1777"
  state_dir_uid=$(stat -c %u "$STATE_DIR")
  if [[ "$state_dir_uid" != 0 && "$state_dir_uid" != "$(id -u)" ]]; then
    log "warning: $STATE_DIR is owned by $(stat -c %U "$STATE_DIR"), who can delete other users' reservations; it should be root-owned"
  fi
  if [[ ! -e "$LOCK_FILE" ]]; then
    (umask 0111 && : >>"$LOCK_FILE") || die "cannot create $LOCK_FILE"
  fi
  [[ -w "$LOCK_FILE" ]] ||
    die "$LOCK_FILE is not writable by $(id -un); it needs mode 0666"
  exec 9>>"$LOCK_FILE"
  log "waiting for lock $LOCK_FILE"
  flock 9

  RES_FILE="$STATE_DIR/$PREFIX.yaml"
  owners=$(res_owners)
  while IFS=$'\t' read -r owner_prefix owner_output f; do
    [[ -n "$f" ]] || continue
    if [[ "$owner_prefix" == "$PREFIX" || "$owner_output" == "$OUTPUT" ]]; then
      if [[ "$FORCE" != true ]]; then
        die "prefix '$owner_prefix' is already reserved for $owner_output ($f), use --force to regenerate"
      fi
      entry_uid=$(stat -c %u "$f")
      if [[ "$entry_uid" != "$(id -u)" && "$(id -u)" != 0 ]]; then
        die "reservation $f is owned by $(stat -c %U "$f") (uid $entry_uid); only that user (or root) can release it"
      fi
      log "releasing previous reservation $f"
      rm -f "$f" 2>/dev/null ||
        die "cannot remove $f; remove it as its owner"
    fi
  done <<<"$owners"
fi

# ---------------------------------------------------------------------------
# Prefix and bridge names
# ---------------------------------------------------------------------------
if [[ "$VIRSH_OK" == true ]]; then
  existing=$(virsh_ro list --all --name | grep -E "^${PREFIX}-" || true)
  if [[ -n "$existing" ]]; then
    if [[ "$FORCE" != true ]]; then
      die "libvirt domains with prefix '$PREFIX-' exist: $(echo "$existing" | tr '\n' ' ')"
    fi
    log "warning: libvirt domains with prefix '$PREFIX-' exist: $(echo "$existing" | tr '\n' ' ')"
  fi
fi

# Linux interface names are limited to 15 characters.
if ((${#PREFIX} <= 10)); then
  BRIDGE_BASE="$PREFIX"
else
  BRIDGE_BASE="hd$(printf '%s' "$PREFIX" | sha1sum | cut -c1-6)"
fi
NAT_BRIDGE="$BRIDGE_BASE-nat"
MGMT_BRIDGE="$BRIDGE_BASE-mgmt"
DATA_BRIDGE="$BRIDGE_BASE-data"

used_names="$(ip -o link show | awk -F': ' '{print $2}' | cut -d@ -f1)
$(libvirt_networks)
$(res_query '.networks[]?.bridge | select(. != null)')"
for br in "$NAT_BRIDGE" "$MGMT_BRIDGE" "$DATA_BRIDGE"; do
  if grep -qxF "$br" <<<"$used_names"; then
    [[ "$FORCE" == true ]] || die "bridge or libvirt network '$br' already exists or is reserved"
    log "warning: bridge or libvirt network '$br' already exists"
  fi
done

# ---------------------------------------------------------------------------
# Subnets
# ---------------------------------------------------------------------------
mapfile -t USED_CIDRS < <(
  {
    ip -4 -o addr show | awk '{print $4}'
    ip -4 route show table all | awk '{ if ($1 ~ /^[0-9]/) print $1; else print $2 }'
    libvirt_cidrs
    res_query '.networks[]?.subnet | select(. != null)'
  } | grep -E "$IPV4_CIDR_RE" | sort -u
)
USED_RANGES=()
for c in "${USED_CIDRS[@]}"; do
  USED_RANGES+=("$(cidr_range "$c")")
done

subnet_free() {
  local start end r us ue
  read -r start end <<<"$(cidr_range "$1")"
  for r in "${USED_RANGES[@]}"; do
    read -r us ue <<<"$r"
    ((start <= ue && us <= end)) && return 1
  done
  return 0
}

claim_subnet() {
  USED_RANGES+=("$(cidr_range "$1")")
}

# pick_subnet A B_MIN B_MAX C_MIN C_MAX: print the first free A.B.C.0/24.
# Runs in a subshell, so callers claim the result themselves.
pick_subnet() {
  local a=$1 b c s
  for ((b = $2; b <= $3; b++)); do
    for ((c = $4; c <= $5; c++)); do
      s="$a.$b.$c.0/24"
      if subnet_free "$s"; then
        echo "$s"
        return 0
      fi
    done
  done
  return 1
}

NAT_SUBNET=$(pick_subnet 192 168 168 130 250) || die "no free NAT subnet in 192.168.130-250.0/24"
claim_subnet "$NAT_SUBNET"
MGMT_SUBNET=$(pick_subnet 10 100 199 0 255) || die "no free subnet in 10.100-199.x.0/24"
claim_subnet "$MGMT_SUBNET"
DATA_SUBNET=$(pick_subnet 10 100 199 0 255) || die "no free subnet in 10.100-199.x.0/24"
claim_subnet "$DATA_SUBNET"

# ---------------------------------------------------------------------------
# Build config in a temp dir
# ---------------------------------------------------------------------------
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT
CONFIG="$WORK_DIR/config.yaml"
cp "$SAMPLE" "$CONFIG"

yq -i "
  .provider.domain_prefix = \"$PREFIX\" |
  .provider.libvirt.uri = \"$LIBVIRT_URI\"
" "$CONFIG"

"$SCRIPT_DIR/plan-networks.sh" \
  --nat "$NAT_BRIDGE,$NAT_SUBNET" \
  --mgmt "$MGMT_BRIDGE,$MGMT_SUBNET" \
  --data "$DATA_BRIDGE,$DATA_SUBNET" \
  "$CONFIG" >&2

# ---------------------------------------------------------------------------
# VNC ports
# ---------------------------------------------------------------------------
NODE_COUNT=$(yq '.nodes | length' "$CONFIG")
ISO_COUNT=$(yq '.iso_boot.count // 0' "$CONFIG")
NODE_SLOTS=$((NODE_COUNT > VNC_NODE_SLOTS ? NODE_COUNT : VNC_NODE_SLOTS))
ISO_SLOTS=$((ISO_COUNT > VNC_ISO_SLOTS ? ISO_COUNT : VNC_ISO_SLOTS))
VNC_BLOCK=$((NODE_SLOTS + ISO_SLOTS))

mapfile -t LISTEN_PORTS < <(ss -ltnH | awk '{print $4}' | sed 's/.*://' | sort -un)
mapfile -t CLAIMED_PORT_RANGES < <(res_query '
  select(.vnc_ports.min != null and .vnc_ports.max != null) |
  (.vnc_ports.min | tostring) + " " + (.vnc_ports.max | tostring)')

port_block_free() {
  local lo=$1 hi=$2 p r rl rh
  for p in "${LISTEN_PORTS[@]}"; do
    ((p >= lo && p <= hi)) && return 1
  done
  for r in "${CLAIMED_PORT_RANGES[@]}"; do
    read -r rl rh <<<"$r"
    ((lo <= rh && rl <= hi)) && return 1
  done
  return 0
}

VNC_START=""
for ((p = VNC_PORT_MIN; p + VNC_BLOCK - 1 <= VNC_PORT_MAX; p += VNC_BLOCK)); do
  if port_block_free "$p" $((p + VNC_BLOCK - 1)); then
    VNC_START=$p
    break
  fi
done
[[ -n "$VNC_START" ]] || die "no free block of $VNC_BLOCK VNC ports in $VNC_PORT_MIN-$VNC_PORT_MAX"
VNC_END=$((VNC_START + VNC_BLOCK - 1))
ISO_VNC_START=$((VNC_START + NODE_SLOTS))

for ((i = 0; i < NODE_COUNT; i++)); do
  yq -i ".nodes[$i].vnc_port = $((VNC_START + i))" "$CONFIG"
done
yq -i ".iso_boot.vnc_port_start = $ISO_VNC_START" "$CONFIG"

# ---------------------------------------------------------------------------
# MACs: unique within the config and against other reservations
# ---------------------------------------------------------------------------
claimed_macs=$(res_query '(.vip_mac, .nodes[]?.macs[]?) | select(. != null)')
config_macs() {
  yq '.nodes[].interfaces[].mac, .vip_mac' "$CONFIG"
}
for attempt in 1 2 3 4 5; do
  "$SCRIPT_DIR/generate-mac-addresses.sh" "$CONFIG" >&2
  macs=$(config_macs)
  if [[ -z "$(sort <<<"$macs" | uniq -d)" ]] &&
    ! grep -qxFf <(printf '%s\n' "$macs") <<<"$claimed_macs"; then
    break
  fi
  ((attempt < 5)) || die "could not generate unique MAC addresses"
  log "MAC collision, regenerating"
done

# ---------------------------------------------------------------------------
# SSH keys and validation
# ---------------------------------------------------------------------------
if [[ "$KEEP_KEYS" != true ]]; then
  mkdir -p "$WORK_DIR/state/keys"
  ssh-keygen -q -t rsa -b 4096 -N "" -C "harvester-dev-$PREFIX" \
    -f "$WORK_DIR/state/keys/id_rsa"
  chmod 600 "$WORK_DIR/state/keys/id_rsa"
fi

python3 "$SCRIPT_DIR/validate-config.py" "$CONFIG" >&2

# ---------------------------------------------------------------------------
# Reserve and write output
# ---------------------------------------------------------------------------
if [[ "$NO_RESERVE" != true ]]; then
  RES_TMP=$(mktemp "$STATE_DIR/.$PREFIX.XXXXXX")
  chmod 644 "$RES_TMP"
  # MACs and the timestamp are quoted: an all-digit MAC is a base-60
  # integer in YAML 1.1 (PyYAML).
  R_PREFIX="$PREFIX" R_OUTPUT="$OUTPUT" R_CREATED="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  NAT_BRIDGE="$NAT_BRIDGE" NAT_SUBNET="$NAT_SUBNET" \
  MGMT_BRIDGE="$MGMT_BRIDGE" MGMT_SUBNET="$MGMT_SUBNET" \
  DATA_BRIDGE="$DATA_BRIDGE" DATA_SUBNET="$DATA_SUBNET" \
  VNC_START="$VNC_START" VNC_END="$VNC_END" \
    yq '{
      "prefix": strenv(R_PREFIX),
      "output": strenv(R_OUTPUT),
      "created": strenv(R_CREATED),
      "networks": {
        "nat": {"bridge": strenv(NAT_BRIDGE), "subnet": strenv(NAT_SUBNET)},
        "mgmt": {"bridge": strenv(MGMT_BRIDGE), "subnet": strenv(MGMT_SUBNET)},
        "data": {"bridge": strenv(DATA_BRIDGE), "subnet": strenv(DATA_SUBNET)}
      },
      "vnc_ports": {"min": env(VNC_START), "max": env(VNC_END)},
      "vip_mac": .vip_mac,
      "nodes": [.nodes[] | {"macs": [.interfaces[].mac]}]
    } | (.created, .vip_mac, .nodes[].macs[]) style="double"
      | (.networks[], .vnc_ports, .nodes[].macs) style="flow"' \
    "$CONFIG" >"$RES_TMP"
  mv "$RES_TMP" "$RES_FILE"
fi

if [[ "$KEEP_KEYS" == true ]]; then
  log "kept existing SSH key pair in $KEY_DIR"
else
  mkdir -p "$KEY_DIR"
  [[ -e "$KEY_DIR/id_rsa" || -e "$KEY_DIR/id_rsa.pub" ]] &&
    log "replacing SSH key pair in $KEY_DIR (--new-keys)"
  rm -f "$KEY_DIR/id_rsa" "$KEY_DIR/id_rsa.pub"
  cp -p "$WORK_DIR/state/keys/id_rsa" "$WORK_DIR/state/keys/id_rsa.pub" "$KEY_DIR/"
  log "wrote new SSH key pair to $KEY_DIR"
fi
cp "$CONFIG" "$OUTPUT/config.yaml"

log "wrote $OUTPUT/config.yaml"
if [[ "$NO_RESERVE" == true ]]; then
  log "warning: --no-reserve: these resources are not reserved; a later generation may hand out the same subnets, bridges and VNC ports"
else
  log "reservation: $RES_FILE"
fi
cat <<EOF
prefix:      $PREFIX
output:      $OUTPUT
libvirt_uri: $LIBVIRT_URI
nat:         $NAT_BRIDGE $NAT_SUBNET
mgmt:        $MGMT_BRIDGE $MGMT_SUBNET
data:        $DATA_BRIDGE $DATA_SUBNET
vnc_ports:   nodes $VNC_START-$((VNC_START + NODE_COUNT - 1)), iso_boot from $ISO_VNC_START (reserved $VNC_START-$VNC_END)
EOF
