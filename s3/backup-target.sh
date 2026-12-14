#!/usr/bin/env bash
# One disposable S3 target per local checkout or GitHub Actions runner.
set -euo pipefail
umask 077

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
image=chrislusf/seaweedfs:4.57@sha256:ac75168c58bd25cb9a01ae7e41647373c53a20894ed5696f3aa2d17f12a29e6f
bucket=harvester-e2e
# Each runner runs one job at a time. Separate local checkouts and runners
# sharing the same Docker daemon must never remove each other's targets.
if [[ ${GITHUB_ACTIONS:-} == true ]]; then
    scope="ci:${GITHUB_REPOSITORY:?}:${RUNNER_NAME:?}"
    run="${GITHUB_RUN_ID:?}-${GITHUB_RUN_ATTEMPT:?}"
    [[ $run =~ ^[0-9]+-[0-9]+$ ]] || exit 1
else
    scope="local:$root"
    run=local
fi
owner=$(printf %s "$scope" | sha256sum | cut -c1-16)
owner_label="io.harvester.dev.s3.owner=$owner"
run_label="io.harvester.dev.s3.run=$run"
name="harvester-dev-s3-$owner-$run"
state="$root/state/s3"
if [[ $run != local ]]; then
    state="${RUNNER_TEMP:?}/$name"
fi

remove_containers() {
    # The /data volume is anonymous. Remove it with its owning container.
    docker ps -aq --filter "label=$owner_label" "$@" | xargs -r docker rm -fv
}

down() {
    local rc=0 env_file="$state/robot.env"
    if [[ -L $state ]]; then
        echo "Refusing to clean up a symlinked S3 state directory" >&2
        return 1
    fi
    # During startup the credentials are available for log redaction only.
    if [[ -f $state/robot.env.tmp ]]; then
        env_file="$state/robot.env.tmp"
    fi
    if [[ -n ${S3_LOG_DIR:-} && -s $env_file ]]; then
        # Both keys are hexadecimal. Strip them before archiving server logs.
        if ! mkdir -p "$S3_LOG_DIR" || ! docker logs "$name" 2>&1 |
            awk -F= 'NR==FNR { if ($1 ~ /ACCESS_KEY/) keys[$2]=1; next }
                { for (key in keys) gsub(key, "***"); print }' \
                "$env_file" - > "$S3_LOG_DIR/seaweedfs.log"; then
            echo "Failed to save S3 logs" >&2
            rc=1
        fi
    fi
    remove_containers --filter "label=$run_label" || rc=1
    rm -f -- "$state/robot.env" "$state/robot.env.tmp" || rc=1
    rmdir --ignore-fail-on-non-empty "$state" 2>/dev/null || true
    return "$rc"
}

signed() {
    # Older curl versions omit the port from the canonical Host. Send the
    # same host without a port so signing agrees with the S3 server.
    curl -q --noproxy '*' --fail --silent --show-error --max-time 30 \
        --aws-sigv4 aws:amz:us-east-1:s3 --header "Host: $host" \
        --config - "$@" <<< "user = \"$access:$secret\""
}

up() {
    local host access secret address url probe checksum result old
    host=$(yq -e '.networks.mgmt.bridge_ip' "$root/config.yaml")
    if [[ ! $host =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ || $host == 0.0.0.0 ]]; then
        echo "Expected a specific management bridge IPv4 address" >&2
        exit 1
    fi

    if [[ $run != local ]]; then
        # Recover resources left over from a cancelled job on this runner.
        remove_containers
        for old in "$RUNNER_TEMP/harvester-dev-s3-$owner-"*; do
            [[ -d $old && ! -L $old ]] || continue
            rm -f -- "$old/robot.env" "$old/robot.env.tmp"
            rmdir --ignore-fail-on-non-empty "$old"
        done
    fi

    mkdir -p "$(dirname "$state")"
    mkdir "$state" || { echo "Run task s3-down to clean up the previous target." >&2; exit 1; }
    trap down EXIT
    access=$(openssl rand -hex 10)
    secret=$(openssl rand -hex 32)
    if [[ $run != local ]]; then
        printf '::add-mask::%s\n' "$access" "$secret"
    fi

    AWS_ACCESS_KEY_ID=$access AWS_SECRET_ACCESS_KEY=$secret S3_BUCKET=$bucket \
        docker run -d --name "$name" --label "$owner_label" --label "$run_label" \
        --env AWS_ACCESS_KEY_ID --env AWS_SECRET_ACCESS_KEY --env S3_BUCKET \
        --volume /data --publish "$host::8333" "$image" mini -dir=/data \
        -master.telemetry=false -webdav=false -admin.ui=false -admin.allowInsecureBind=false \
        -vector=false -s3.port.iceberg=0 -s3.port.lance=0 -mq.broker=false

    address=$(docker port "$name" 8333/tcp)
    if [[ $address != "$host:"* || ! ${address#*:} =~ ^[0-9]+$ ]]; then
        echo "Unexpected Docker port mapping for $name" >&2
        exit 1
    fi
    url="http://$address/$bucket"
    printf '%s=%s\n' \
        BACKUP_TARGET_ENDPOINT "http://$address" \
        BACKUP_TARGET_BUCKET_NAME "$bucket" \
        BACKUP_TARGET_BUCKET_REGION us-east-1 \
        BACKUP_TARGET_ACCESS_KEY_ID "$access" \
        BACKUP_TARGET_SECRET_ACCESS_KEY "$secret" > "$state/robot.env.tmp"

    # mini creates the bucket asynchronously. Retry connection errors and
    # early 404 responses until a signed HEAD succeeds.
    signed --head --output /dev/null --retry 60 --retry-delay 2 --retry-all-errors \
        --retry-max-time 120 "$url"
    if [[ $(curl -q --noproxy '*' --silent --max-time 5 -o /dev/null -w '%{http_code}' "$url") != 403 ]]; then
        echo "Expected anonymous bucket listing to be denied" >&2
        exit 1
    fi

    # A signed HEAD can succeed while the filer is still electing a lock
    # server. Retry the same probe key on timeouts and transient 5xx errors.
    probe=$(openssl rand -hex 16)
    # Older curl versions sign the payload but do not send its hash to S3.
    checksum=$(printf %s "$probe" | sha256sum | cut -d' ' -f1)
    signed --retry 4 --retry-delay 2 --retry-max-time 90 --output /dev/null \
        --header "x-amz-content-sha256: $checksum" \
        --data-binary "$probe" -X PUT "$url/$probe"
    result=$(signed "$url/$probe")
    if [[ $result != "$probe" ]]; then
        echo "S3 read-back did not match the uploaded object" >&2
        exit 1
    fi
    signed -X DELETE "$url/$probe" -o /dev/null

    mv -- "$state/robot.env.tmp" "$state/robot.env"
    if [[ $run != local ]]; then
        printf 'E2E_BACKUP_TARGET_ENV=%s\n' "$state/robot.env" >> "${GITHUB_ENV:?}"
    fi
    trap - EXIT
    echo "S3 target ready at $url. Connection details in $state/robot.env"
}

case ${1:-} in
    up) up ;;
    down) down ;;
    *) echo "Usage: $0 {up|down}" >&2; exit 2 ;;
esac
