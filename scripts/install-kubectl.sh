#!/usr/bin/env bash
set -euo pipefail

KUBECTL_VERSION="1.36.8"
KUBECTL_SHA256="ce77dd448bc306a1dee7b5913fa805b2dd1d6039340b8032b17be1b1c0c79f4d"
KUBECTL_URL="https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/amd64/kubectl"
INSTALL_DIR="${HOME}/bin"

FORCE=false
for arg in "$@"; do
    case "${arg}" in
        --force) FORCE=true ;;
        *) echo "Unknown option: ${arg}" >&2; exit 1 ;;
    esac
done

if command -v kubectl &>/dev/null; then
    if [[ "${FORCE}" == false ]]; then
        echo "kubectl is already installed: $(command -v kubectl)"
        exit 0
    fi
elif [[ "${FORCE}" == false ]]; then
    read -r -p "kubectl was not found in PATH. Install kubectl v${KUBECTL_VERSION} to ${INSTALL_DIR}? [y/N] " answer
    case "${answer}" in
        [yY][eE][sS]|[yY]) ;;
        *)
            echo "Aborted."
            exit 1
            ;;
    esac
fi

mkdir -p "${INSTALL_DIR}"

TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TMPDIR}"' EXIT

BINARY="${TMPDIR}/kubectl"

echo "Downloading kubectl v${KUBECTL_VERSION}..."
curl -fsSL -o "${BINARY}" "${KUBECTL_URL}"

echo "Validating checksum..."
echo "${KUBECTL_SHA256}  ${BINARY}" | sha256sum --check --status || {
    echo "ERROR: checksum mismatch — download may be corrupted or tampered with." >&2
    exit 1
}

install -m 0755 "${BINARY}" "${INSTALL_DIR}/kubectl"

echo "kubectl v${KUBECTL_VERSION} installed to ${INSTALL_DIR}/kubectl"

if [[ ":${PATH}:" != *":${INSTALL_DIR}:"* ]]; then
    echo "NOTE: ${INSTALL_DIR} is not in your PATH. Add the following to your shell profile:"
    echo "  export PATH=\"\${HOME}/bin:\${PATH}\""
fi
