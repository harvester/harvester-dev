#!/bin/bash -e
# Enable Harvester addons and wait until they and their resources are ready.
# Usage: smoke-addons-ready.sh [ADDON...]
#
# Addons to test, first match wins:
#   1. ADDON arguments
#   2. .tests.addons.names in config.yaml
#   3. every built-in (non-standalone) addon in smoke/addons_config.yaml.sample
# Dependencies (dependsOn) of a selected addon are added automatically.
#
# Standalone addons are installed from their manifest when their Addon
# object does not exist yet. An existing Addon object is left as is.

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"
source "$SCRIPT_DIR/../lib.sh"

DEFAULT_MANIFEST_URL='https://raw.githubusercontent.com/harvester/harvester/{ref}/addons/standalone/{name}/addon.yaml'

TOP_DIR=$(get_top_dir)
SMOKE_DIR=$(get_smoke_dir)
CONFIG=$(get_config_file)
KUBECONFIG_FILE=$(get_kubeconfig_file)
VERSIONS_FILE="$TOP_DIR/state/versions.yaml"

if [ ! -f "$KUBECONFIG_FILE" ]; then
  echo "Error: kubeconfig file not found at $KUBECONFIG_FILE."
  exit 1
fi

# Prepare the addon test configuration.
addons_config="$TOP_DIR/state/addons_config.yaml"
rm -f "$addons_config"
cp "$SMOKE_DIR/addons_config.yaml.sample" "$addons_config"

# Select the addons to test.
selected=("$@")
if [ "${#selected[@]}" -eq 0 ]; then
  mapfile -t selected < <(yq '.tests.addons.names // [] | .[]' "$CONFIG")
fi

if [ "${#selected[@]}" -eq 0 ]; then
  yq -i '.addons = [.addons[] | select(.standalone != true)]' "$addons_config"

  NODE_COUNT=$(yq '.node_count' "$CONFIG")
  if [ "$NODE_COUNT" -lt 2 ]; then
    echo "Removing descheduler from the addon test configuration because node_count is less than 2"
    yq -i 'del(.addons[] | select(.namespace == "kube-system" and .name == "descheduler"))' "$addons_config"
  fi
else
  for name in "${selected[@]}"; do
    if [ "$(NAME="$name" yq '[.addons[] | select(.name == strenv(NAME))] | length' "$addons_config")" -eq 0 ]; then
      echo "Error: addon '$name' is not available in the addon test configuration." >&2
      echo "Available addons: $(yq '[.addons[].name] | join(" ")' "$addons_config")" >&2
      exit 1
    fi
  done

  # Add the dependencies of the selected addons until nothing changes.
  while true; do
    mapfile -t deps < <(NAMES="$(printf '%s\n' "${selected[@]}")" yq '
      (strenv(NAMES) | split("\n")) as $names |
      [.addons[] | select(.name as $n | $names | any_c(. == $n)) | .dependsOn // [] | .[].name] |
      unique | .[] | select(. as $d | $names | any_c(. == $d) | not)' "$addons_config")
    [ "${#deps[@]}" -eq 0 ] && break
    echo "Adding dependencies of the selected addons: ${deps[*]}"
    selected+=("${deps[@]}")
  done

  # Keep the order of the sample so dependencies come first.
  NAMES="$(printf '%s\n' "${selected[@]}")" yq -i '
    (strenv(NAMES) | split("\n")) as $names |
    .addons = [.addons[] | select(.name as $n | $names | any_c(. == $n))]' "$addons_config"
fi

# Apply values overrides from config.yaml.
mapfile -t override_names < <(yq '.tests.addons.values_override // {} | keys | .[]' "$CONFIG")
for name in "${override_names[@]}"; do
  if [ "$(NAME="$name" yq '[.addons[] | select(.name == strenv(NAME))] | length' "$addons_config")" -eq 0 ]; then
    continue
  fi
  echo "Using values override for addon $name from config.yaml"
  VALUES="$(NAME="$name" yq '.tests.addons.values_override[strenv(NAME)]' "$CONFIG")" NAME="$name" \
    yq -i '(.addons[] | select(.name == strenv(NAME))).valuesOverride = strenv(VALUES)' "$addons_config"
done

# Resolve the git ref of the standalone addon manifests: config, then the
# cluster's release branch, then master.
resolve_manifest_ref() {
  local ref branch
  ref=$(yq '.tests.addons.standalone_ref // ""' "$CONFIG")
  if [ -n "$ref" ]; then
    echo "$ref configured"
    return
  fi
  branch=""
  if [ -f "$VERSIONS_FILE" ]; then
    branch=$(yq '.branch // ""' "$VERSIONS_FILE")
  fi
  if [ -n "$branch" ]; then
    echo "$branch detected"
  else
    echo "master default"
  fi
}

# fetch_manifest <source> <output-file> [quiet]: <source> is a URL or a
# local path. With quiet, a failure prints no error.
fetch_manifest() {
  case "$1" in
    http://*|https://*)
      if [ -n "${3:-}" ]; then
        curl -fsL -o "$2" "$1"
      else
        curl -fsSL -o "$2" "$1"
      fi
      ;;
    *)
      if [ -n "${3:-}" ]; then
        cp "$1" "$2" 2>/dev/null
      else
        cp "$1" "$2"
      fi
      ;;
  esac
}

install_standalone_addons() {
  local url_template ref ref_source namespace name src manifest quiet
  mapfile -t standalone < <(yq '.addons[] | select(.standalone == true) | .namespace + "/" + .name' "$addons_config")
  [ "${#standalone[@]}" -eq 0 ] && return

  url_template=$(yq ".tests.addons.standalone_manifest_url // \"$DEFAULT_MANIFEST_URL\"" "$CONFIG")
  read -r ref ref_source < <(resolve_manifest_ref)
  manifest="$TOP_DIR/state/standalone-addon.yaml"

  for addon in "${standalone[@]}"; do
    namespace=${addon%%/*}
    name=${addon#*/}
    if kubectl --kubeconfig "$KUBECONFIG_FILE" get addons.harvesterhci.io -n "$namespace" "$name" >/dev/null 2>&1; then
      echo "Standalone addon $addon is already installed; using the existing Addon object"
      continue
    fi

    src=${url_template//\{ref\}/$ref}
    src=${src//\{name\}/$name}
    quiet=""
    [ "$ref_source" = "detected" ] && quiet=1
    if ! fetch_manifest "$src" "$manifest" "$quiet"; then
      if [ "$ref_source" != "detected" ]; then
        echo "Error: failed to fetch the manifest of standalone addon $name from $src" >&2
        exit 1
      fi
      echo "Manifest of $name not found for branch $ref; falling back to master"
      src=${url_template//\{ref\}/master}
      src=${src//\{name\}/$name}
      fetch_manifest "$src" "$manifest" || {
        echo "Error: failed to fetch the manifest of standalone addon $name from $src" >&2
        exit 1
      }
    fi

    echo "Installing standalone addon $addon from $src"
    kubectl --kubeconfig "$KUBECONFIG_FILE" apply -f "$manifest"
  done
  rm -f "$manifest"
}

install_standalone_addons

echo "Running smoke test for Harvester addons: $(yq '[.addons[].name] | join(" ")' "$addons_config")"

addon_timeout=$(yq '.tests.addons.timeout // "5m"' "$CONFIG")

set -x
cd "$SMOKE_DIR"
go test -v -count 1 -timeout 4h ./pkg/addons -run TestAddons \
  -addonsconfig "$addons_config" \
  -addontimeout "$addon_timeout" \
  -kubeconfig "$KUBECONFIG_FILE"
