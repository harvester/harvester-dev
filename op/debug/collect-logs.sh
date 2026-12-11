#!/bin/bash
# Collect logs of the dev environment into a directory, for debugging a
# failure after the environment is gone (e.g. in CI).
#
# Usage: collect-logs.sh [<output-dir>]
#   default output dir: debug/logs-<timestamp>
#
# See lib.sh for how failures and secrets are handled.
set -u -o pipefail

SCRIPT_NAME=collect-logs
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

init_out "${1:-}"
collect_host
collect_admin
collect_nodes
collect_cluster
finish
