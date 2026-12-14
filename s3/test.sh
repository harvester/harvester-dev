#!/usr/bin/env bash
# Loopback smoke test. No VMs, credentials or existing config.yaml required.
set -euo pipefail
umask 077
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
work=$(mktemp -d)
mkdir "$work/s3"
cp "$root/s3/backup-target.sh" "$work/s3/"
cd "$work"
printf 'networks:\n  mgmt:\n    bridge_ip: 127.0.0.1\n' > config.yaml
unset GITHUB_ACTIONS GITHUB_ENV S3_LOG_DIR
cleanup() {
    ./s3/backup-target.sh down || true
    rm -rf -- "$work"
}
trap cleanup EXIT

./s3/backup-target.sh up
owner=$(printf 'local:%s' "$(pwd -P)" | sha256sum | cut -c1-16)
filter="label=io.harvester.dev.s3.owner=$owner"
container=$(docker ps -aq --filter "$filter")
volume=$(docker inspect --format '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Name}}{{end}}{{end}}' "$container")
[[ -n $volume ]]
env_file=state/s3/robot.env
[[ $(stat -c %a state/s3) == 700 ]]
[[ $(stat -c %a "$env_file") == 600 ]]
[[ $(wc -l < "$env_file") == 5 ]]
grep -Eq '^BACKUP_TARGET_ENDPOINT=http://127\.0\.0\.1:[0-9]+$' "$env_file"
grep -qx 'BACKUP_TARGET_BUCKET_NAME=harvester-e2e' "$env_file"
grep -qx 'BACKUP_TARGET_BUCKET_REGION=us-east-1' "$env_file"
grep -Eq '^BACKUP_TARGET_ACCESS_KEY_ID=[0-9a-f]{20}$' "$env_file"
grep -Eq '^BACKUP_TARGET_SECRET_ACCESS_KEY=[0-9a-f]{64}$' "$env_file"
if ./s3/backup-target.sh up >/dev/null 2>&1; then
    echo "Unexpectedly replaced a running local S3 target" >&2
    exit 1
fi
awk -F= '/ACCESS_KEY/ {print $2}' "$env_file" > keys
S3_LOG_DIR="$work/logs" ./s3/backup-target.sh down
containers=$(docker ps -aq --filter "$filter")
volumes=$(docker volume ls -q --filter "name=$volume")
[[ -z $containers && -z $volumes && ! -e state/s3 && -s logs/seaweedfs.log ]]
if grep -qFf keys logs/seaweedfs.log; then
    echo "Credentials found in S3 logs" >&2
    exit 1
fi
./s3/backup-target.sh down
echo "S3 smoke test passed"
