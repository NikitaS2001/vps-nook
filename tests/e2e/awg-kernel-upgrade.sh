#!/usr/bin/env bash
# Forward kernel-update gate for the pinned AmneziaWG module.
#
# The supported kernel boundary is owned by the role helper; this script only
# proves the distro update path on a disposable guest:
#   compatible install -> forward signed kernel+headers -> reboot on the target
#   ABI -> DKMS hook evidence -> loaded pinned module -> fresh matching-client
#   handshake -> controller no-change rerun with preserved identities.
#
# Usage:
#   tests/e2e/awg-kernel-upgrade.sh [--probe-only]
#
# Environment:
#   QEMU_IMAGE            cloud image URL (required)
#   QEMU_IMAGE_SHA256     pinned image checksum (required)
#   QEMU_IMAGE_CACHE_DIR  verified raw-image cache directory
#   QEMU_USER             cloud image user (debian/ubuntu)
#   QEMU_RAM_MIB          guest RAM (default 2048; AWG minimum 952)
#   E2E_ARTIFACT_DIR      persistent predicate/log directory
#   NOOK_VPN_BACKEND      must be awg
set -Eeuo pipefail
IFS=$'\n\t'
umask 077

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
readonly ROOT_DIR
E2E_DIR="${ROOT_DIR}/tests/e2e"
# shellcheck source=tests/e2e/common.sh
source "${E2E_DIR}/common.sh"

PROBE_ONLY=false
REFUSAL=""
case "${1:-}" in
    '') ;;
    --probe-only) PROBE_ONLY=true ;;
    --refusal=*) REFUSAL="${1#*=}" ;;
    -h|--help) sed -n '2,20p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo 'Unknown argument' >&2; exit 2 ;;
esac

: "${QEMU_IMAGE:?QEMU_IMAGE is required}"
: "${QEMU_IMAGE_SHA256:?QEMU_IMAGE_SHA256 is required}"
: "${QEMU_USER:?QEMU_USER is required}"
[[ "${NOOK_VPN_BACKEND:-awg}" == awg ]] || { echo '[FAIL] kernel-upgrade gate requires NOOK_VPN_BACKEND=awg' >&2; exit 2; }

DISTRO="${QEMU_USER}"
[[ ${DISTRO} == debian || ${DISTRO} == ubuntu ]] || { echo '[FAIL] QEMU_USER must be debian or ubuntu' >&2; exit 2; }

QEMU_RAM_MIB="${QEMU_RAM_MIB:-2048}"
QEMU_SSH_PORT="${QEMU_SSH_PORT:-2282}"
QEMU_ADMIN_PORT="${QEMU_ADMIN_PORT:-2281}"
QEMU_WG_PORT="${QEMU_WG_PORT:-51882}"

if [[ -n ${REFUSAL} ]]; then
    echo "[E2E] Delegating the forward-update refusal fixtures to the installer harness..."
    exec env \
        QEMU_SSH_PORT="${QEMU_SSH_PORT}" QEMU_ADMIN_PORT="${QEMU_ADMIN_PORT}" QEMU_WG_PORT="${QEMU_WG_PORT}" \
        NOOK_VPN_BACKEND=awg \
        bash "${E2E_DIR}/qemu-install.sh" "--kernel-refusal-test=${REFUSAL}"
fi

if [[ ${PROBE_ONLY} == false ]]; then
    # The forward-update scenario is owned by the installer harness: it already
    # provides the installer, retained client, controller rerun and reboot owner.
    echo "[E2E] Delegating the forward-update scenario to the installer harness..."
    exec env \
        QEMU_SSH_PORT="${QEMU_SSH_PORT}" QEMU_ADMIN_PORT="${QEMU_ADMIN_PORT}" QEMU_WG_PORT="${QEMU_WG_PORT}" \
        NOOK_VPN_BACKEND=awg \
        bash "${E2E_DIR}/qemu-install.sh" \
        --client-test --reboot-test --idempotency-test --kernel-upgrade-test
fi

ARTIFACT_DIR="${E2E_ARTIFACT_DIR:-${ROOT_DIR}/tests/e2e/artifacts/awg-kernel-upgrade-${DISTRO}}"
install -d -m 0700 "${ARTIFACT_DIR}"
PREDICATES="${ARTIFACT_DIR}/predicates.log"
: >"${PREDICATES}"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ztvps-kernel.XXXXXX")"
STATE_SENTINEL="${TMP_DIR}/.lifecycle-state"
printf 'ztvps-lifecycle-v1\n' >"${STATE_SENTINEL}"
init_owned_qemu "${TMP_DIR}"
ssh-keygen -q -t ed25519 -N '' -f "${TMP_DIR}/id_ed25519" -C e2e-kernel-upgrade
# Invoked from the EXIT trap only; shellcheck cannot see that call site.
# shellcheck disable=SC2317
cleanup() {
    local rc=$? ok=true
    trap - EXIT
    if [[ -d ${TMP_DIR} ]]; then
        cleanup_owned_qemu "${TMP_DIR}" --sentinel "${STATE_SENTINEL}" ztvps-lifecycle-v1 || ok=false
    fi
    if [[ ${ok} == true ]]; then
        echo 'cleanup.qemu_stopped=PASS' | tee -a "${PREDICATES}"
        echo 'cleanup.ephemeral_state_removed=PASS' | tee -a "${PREDICATES}"
    else
        echo 'cleanup.complete=FAIL' | tee -a "${PREDICATES}" >&2
        rc=1
    fi
    exit "${rc}"
}
trap cleanup EXIT

boot_vm "${TMP_DIR}" "${QEMU_IMAGE}" 20 "${QEMU_RAM_MIB}" 2 ztvps-kernel-upgrade ztvps-kernel-upgrade '' \
    "hostfwd=tcp:127.0.0.1:${QEMU_SSH_PORT}-:22" \
    "hostfwd=tcp:127.0.0.1:${QEMU_ADMIN_PORT}-:${E2E_SSH_PORT:-2222}" \
    "hostfwd=udp:127.0.0.1:${QEMU_WG_PORT}-:${E2E_WG_PORT:-51820}"

GUEST="${QEMU_USER}@127.0.0.1"
require_ssh_ready "${GUEST}" "${QEMU_SSH_PORT}" "${TMP_DIR}/id_ed25519" 60
E2E_KNOWN_HOSTS="${TMP_DIR}/known_hosts"
: >"${E2E_KNOWN_HOSTS}"; chmod 0600 "${E2E_KNOWN_HOSTS}"
record_ssh_host_key 127.0.0.1 "${QEMU_SSH_PORT}" "${E2E_KNOWN_HOSTS}"
export E2E_KNOWN_HOSTS

remote() { run_remote "${GUEST}" "${QEMU_SSH_PORT}" "${TMP_DIR}/id_ed25519" "$@"; }
remote_stdin() { run_remote_stdin "${GUEST}" "${QEMU_SSH_PORT}" "${TMP_DIR}/id_ed25519" "$@"; }

installed="$(remote 'uname -r')"
# shellcheck disable=SC2016  # expanded by the guest shell, not locally
installed_pkg="$(remote 'dpkg-query -W "linux-image-$(uname -r)" 2>/dev/null || echo none')"
echo "installed_kernel=${installed}" | tee -a "${PREDICATES}"
echo "installed_kernel_package=${installed_pkg}" | tee -a "${PREDICATES}"

set +e
apt_out="$(run_remote_authenticated "${GUEST}" "${QEMU_SSH_PORT}" "${TMP_DIR}/id_ed25519" "${E2E_KNOWN_HOSTS}" 'sudo apt-get update -qq' 2>&1)"
apt_status=$?
set -e
apt_ok=false
if [[ ${apt_status} -eq 0 ]]; then apt_ok=true; else
    echo "apt_update_status=${apt_status}" | tee -a "${PREDICATES}"
    printf '%s\n' "${apt_out}" | tail -5 >&2
fi
remote_stdin 'sudo -n bash -s' >"${TMP_DIR}/available.txt" 2>"${TMP_DIR}/available.err" <<'REMOTE' || true
set -euo pipefail
. /etc/os-release
case "${ID}" in
  debian) pattern='^linux-image-6\.1\.0-[0-9]+-(cloud-)?amd64$'; hdr='^linux-headers-6\.1\.0-[0-9]+-(cloud-)?amd64$' ;;
  ubuntu) pattern='^linux-image-6\.8\.0-[0-9]+-generic$'; hdr='^linux-headers-6\.8\.0-[0-9]+-generic$' ;;
  *) exit 3 ;;
esac
echo '[available]'
apt-cache search --names-only "${pattern}" 2>/dev/null | awk '{print $1}' | sed 's/^linux-image-//' | sort -u
echo '[headers]'
apt-cache search --names-only "${hdr}" 2>/dev/null | awk '{print $1}' | sort -u
REMOTE

python3 - "${TMP_DIR}/available.txt" "${DISTRO}" "${installed}" "${apt_ok}" "${ROOT_DIR}" <<'PY' | tee -a "${PREDICATES}"
import importlib.util, os, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location(
    "kernel_upgrade_plan", Path(sys.argv[5], "tests/e2e/kernel_upgrade_plan.py"))
plan = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = plan
spec.loader.exec_module(plan)
available, headers, section = [], [], None
for line in Path(sys.argv[1]).read_text().splitlines():
    line = line.strip()
    if line == "[available]":
        section = available
    elif line == "[headers]":
        section = headers
    elif line and section is not None:
        section.append(line)
result = plan.decide(
    distro=sys.argv[2], installed=sys.argv[3], available=available,
    headers=headers, apt_ok=sys.argv[4] == "true",
)
print(f"available_count={len(available)}")
print(f"headers_count={len(headers)}")
print(f"decision={result['outcome']}")
if result.get("target"):
    print(f"target={result['target']}")
PY

decision="$(grep -m1 '^decision=' "${PREDICATES}" | cut -d= -f2)"
case "${decision}" in
    TARGET) ;;
    NO_NEWER_ABI)
        echo 'predicate.kernel_update=FAIL:NO_NEWER_ABI' | tee -a "${PREDICATES}" >&2
        echo '[FAIL] no strictly newer supported kernel is published; refusing to record an unproven pass' >&2
        exit 1
        ;;
    *)
        echo "predicate.kernel_update=FAIL:${decision}" | tee -a "${PREDICATES}" >&2
        exit 1
        ;;
esac

target="$(grep -m1 '^target=' "${PREDICATES}" | cut -d= -f2)"
echo "predicate.kernel_update=TARGET:${target}" | tee -a "${PREDICATES}"
if [[ ${PROBE_ONLY} == true ]]; then
    echo '[E2E] probe complete' | tee -a "${PREDICATES}"
    exit 0
fi

