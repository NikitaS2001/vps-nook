#!/usr/bin/env bash
# End-to-end test of the repository installer inside a plain qemu/KVM VM.
# Needs only qemu, KVM support and genisoimage (no libvirt daemon).
#
# Usage:
#   tests/e2e/qemu-install.sh [--reboot-test] [--client-test]
#       [--idempotency-test] [--bootstrap-timeout-test]
#       [--stopped-container-test] [--invalid-caddy-test] [--vaultwarden-test]
#       [--kernel-upgrade-test] [--kernel-refusal-test]
#
# Env:
#   QEMU_IMAGE       cloud image URL or local .img/.qcow2 path
#                    (default: Ubuntu 24.04 noble server cloud image)
#   QEMU_USER        initial login user created by cloud-init (default ubuntu)
#   E2E_SOURCE_MODE  installer source mode: development or production
#                    (default development)
#   INSTALL_REF      git ref to install (default: current branch)
#   E2E_SSH_PORT     hardened SSH port configured by the installer (default 2222)
#   E2E_WG_PORT      WireGuard UDP port configured by the installer (default 51820)
#   NOOK_WG_TRAFFIC_MODE  services or full (default services)
#   QEMU_SSH_PORT    host tcp port -> guest:22  (default 2223)
#   QEMU_ADMIN_PORT  host tcp port -> guest:<E2E_SSH_PORT> (default 2222)
#   QEMU_WG_PORT     host udp port -> guest:<E2E_WG_PORT> (default 51822)
#   E2E_KEEP_STATE_ON_FAILURE  keep the VM and QEMU_STATE_DIR after failure
#                              for diagnostics (default 0; requires QEMU_STATE_DIR)
set -euo pipefail
umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${ROOT_DIR}"
E2E_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INTERNAL_DOMAIN_SUFFIX="${INTERNAL_DOMAIN_SUFFIX:-internal}"
WG_INTERNAL_DOMAIN="${WG_INTERNAL_DOMAIN:-wg.${INTERNAL_DOMAIN_SUFFIX}}"
ADGUARD_INTERNAL_DOMAIN="${ADGUARD_INTERNAL_DOMAIN:-adguard.${INTERNAL_DOMAIN_SUFFIX}}"
VAULTWARDEN_INTERNAL_DOMAIN="vw.${INTERNAL_DOMAIN_SUFFIX}"
# shellcheck disable=SC1091
# shellcheck source=tests/e2e/common.sh
source "${E2E_DIR}/common.sh"
NOOK_VPN_BACKEND="${NOOK_VPN_BACKEND:-wg}"
vpn_executable >/dev/null
export NOOK_VPN_BACKEND

INSTALLER_RELEASE_REF="$(sed -n 's/^readonly OFFICIAL_RELEASE_REF="\([^"]*\)"$/\1/p' "${ROOT_DIR}/install.sh")"
[[ "${INSTALLER_RELEASE_REF}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
    || fail "could not derive the production release ref from install.sh"
readonly INSTALLER_RELEASE_REF

list_existing_source_paths() {
    local source_root="$1" path
    while IFS= read -r -d '' path; do
        if [[ -e ${source_root}/${path} || -L ${source_root}/${path} ]]; then
            printf '%s\0' "${path}"
        fi
    done < <(git -C "${source_root}" ls-files -z --cached --others --exclude-standard)
}

snapshot_source() {
    local source_root="$1" destination="$2"
    mkdir -p "${destination}"
    list_existing_source_paths "${source_root}" | \
        tar -C "${source_root}" --null -cf - --files-from - | tar -xf - -C "${destination}"
}

build_installer_credential_env() {
    local state_mode="$1" admin_password="$2" adguard_password="$3"
    local wg_password="$4" public_key="$5"
    local quoted_admin quoted_adguard quoted_wg quoted_key

    case "${state_mode}" in
        fresh)
            printf -v quoted_admin '%q' "${admin_password}"
            printf -v quoted_adguard '%q' "${adguard_password}"
            printf -v quoted_wg '%q' "${wg_password}"
            printf -v quoted_key '%q' "${public_key}"
            printf 'NOOK_ADMIN_PASSWORD=%s NOOK_ADGUARD_PASSWORD=%s NOOK_WG_PASSWORD=%s NOOK_SSH_PUBKEY=%s' \
                "${quoted_admin}" "${quoted_adguard}" "${quoted_wg}" "${quoted_key}"
            ;;
        existing) ;;
        *) fail "unknown installer state mode: ${state_mode}" ;;
    esac
}

build_vaultwarden_command() {
    local command="$1" quoted word
    local result=""
    shift
    local -a words=(
        sudo
        /opt/vps-nook-installer/repo/examples/vaultwarden/manage.sh
        "${command}"
        "$@"
        --project-root
        /opt/vps-nook
    )

    for word in "${words[@]}"; do
        printf -v quoted '%q' "${word}"
        result+="${result:+ }${quoted}"
    done
    printf '%s\n' "${result}"
}

if [[ ${1:-} == --self-test-source-list ]]; then
    [[ $# -eq 2 && -d $2 ]] || fail '--self-test-source-list requires one directory'
    list_existing_source_paths "$2"
    exit 0
fi
if [[ ${1:-} == --self-test-source-snapshot ]]; then
    [[ $# -eq 3 && -d $2 ]] || fail '--self-test-source-snapshot requires source and destination'
    snapshot_source "$2" "$3"
    exit 0
fi
if [[ ${1:-} == --self-test-installer-env ]]; then
    [[ $# -eq 2 ]] || fail '--self-test-installer-env requires fresh or existing'
    build_installer_credential_env "$2" "admin'secret" 'adguard secret' "wg\$secret" \
        'ssh-ed25519 AAAA fixture'
    exit 0
fi
if [[ ${1:-} == --self-test-vaultwarden-command ]]; then
    [[ $# -ge 2 ]] || fail '--self-test-vaultwarden-command requires a command'
    build_vaultwarden_command "${@:2}"
    exit 0
fi

DEFAULT_IMAGE="https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
QEMU_IMAGE="${QEMU_IMAGE:-${DEFAULT_IMAGE}}"
QEMU_USER="${QEMU_USER:-ubuntu}"
QEMU_RAM_MIB="${QEMU_RAM_MIB:-2048}"
[[ "${QEMU_RAM_MIB}" =~ ^[1-9][0-9]*$ ]] || fail "QEMU_RAM_MIB must be a positive integer"
E2E_SOURCE_MODE="${E2E_SOURCE_MODE:-development}"
INSTALL_REF="${INSTALL_REF:-$(git rev-parse --abbrev-ref HEAD)}"
E2E_SSH_PORT="${E2E_SSH_PORT:-2222}"
E2E_WG_PORT="${E2E_WG_PORT:-51820}"
QEMU_SSH_PORT="${QEMU_SSH_PORT:-2223}"
QEMU_ADMIN_PORT="${QEMU_ADMIN_PORT:-2222}"
QEMU_WG_PORT="${QEMU_WG_PORT:-51822}"

case "${E2E_SOURCE_MODE}" in
    development|production) ;;
    *)
        echo "E2E_SOURCE_MODE must be development or production" >&2
        exit 1
        ;;
esac

DO_REBOOT=false
DO_CLIENT_TEST=false
DO_IDEMPOTENCY=false
DO_BOOTSTRAP_TIMEOUT=false
DO_STOPPED_CONTAINER=false
DO_INVALID_CADDY=false
DO_VAULTWARDEN=false
DO_KERNEL_UPGRADE=false
DO_KERNEL_REFUSAL=false
for arg in "$@"; do
    case "${arg}" in
        --reboot-test) DO_REBOOT=true ;;
        --client-test) DO_CLIENT_TEST=true ;;
        --idempotency-test) DO_IDEMPOTENCY=true ;;
        --bootstrap-timeout-test) DO_BOOTSTRAP_TIMEOUT=true ;;
        --stopped-container-test) DO_STOPPED_CONTAINER=true ;;
        --invalid-caddy-test) DO_INVALID_CADDY=true; DO_IDEMPOTENCY=true ;;
        --vaultwarden-test) DO_VAULTWARDEN=true; DO_CLIENT_TEST=true ;;
        --kernel-upgrade-test) DO_KERNEL_UPGRADE=true; DO_CLIENT_TEST=true; DO_IDEMPOTENCY=true ;;
        --kernel-refusal-test) DO_KERNEL_REFUSAL=true ;;
        *) fail "Unknown argument: ${arg}" ;;
    esac
done

for tool in qemu-system-x86_64 qemu-img genisoimage curl ssh-keygen openssl; do
    command -v "${tool}" >/dev/null || fail "required tool not found: ${tool}"
done
command -v ssh >/dev/null || fail "required tool not found: ssh"

if [[ -n "${QEMU_STATE_DIR:-}" ]]; then
    qemu_owner_cli check-path "${QEMU_STATE_DIR}"
    mkdir -p -- "${QEMU_STATE_DIR}"
    chmod 0700 "${QEMU_STATE_DIR}"
    TMP_DIR="$(cd -- "${QEMU_STATE_DIR}" && pwd -P)"
    [[ -z "$(find "${TMP_DIR}" -mindepth 1 -maxdepth 1 -print -quit)" ]] || \
        fail "QEMU_STATE_DIR must be empty"
else
    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ztvps-qemu.XXXXXX")"
fi
STATE_SENTINEL="${TMP_DIR}/.qemu-install-state"
printf 'qemu-install-v1\n' >"${STATE_SENTINEL}"
QEMU_PID=""
init_owned_qemu "${TMP_DIR}"
CLIENT_PREPARED=false
CLIENT_EXTENSION_READY=false
SERIAL_OBSERVER_PID=""
SERIAL_OBSERVER_CANCEL_FD=""
BOOT_FIXTURE_ARMED=false
cleanup() {
    local exit_status=$?
    # Closing our owned pipe cancels only this observer, even if Bash has
    # already reaped it and its numeric PID has been reused.
    if [[ -n "${SERIAL_OBSERVER_CANCEL_FD}" ]]; then
        exec {SERIAL_OBSERVER_CANCEL_FD}>&-
        SERIAL_OBSERVER_CANCEL_FD=""
    fi
    if [[ -n "${SERIAL_OBSERVER_PID}" ]]; then
        wait "${SERIAL_OBSERVER_PID}" 2>/dev/null || true
        SERIAL_OBSERVER_PID=""
    fi
    if [[ "${E2E_KEEP_STATE_ON_FAILURE:-0}" == 1 && ${exit_status} -ne 0 ]]; then
        [[ -n "${QEMU_STATE_DIR:-}" ]] || \
            fail "E2E_KEEP_STATE_ON_FAILURE requires QEMU_STATE_DIR"
        echo "[E2E] Failure state preserved at ${TMP_DIR} (qemu pid ${QEMU_PID})" >&2
        return
    fi
    if [[ "${CLIENT_PREPARED}" == true ]]; then
        run_guest_client cleanup || exit_status=1
    fi
    if [[ "${BOOT_FIXTURE_ARMED}" == true ]]; then
        run_remote "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
            "sudo systemctl disable nook-e2e-ready.service && sudo rm -f /etc/systemd/system/nook-e2e-ready.service && sudo rm -rf '${BOOT_GUEST_STATE}' && sudo systemctl daemon-reload" \
            || exit_status=1
    fi
    if ! cleanup_owned_qemu "${TMP_DIR}" --sentinel "${STATE_SENTINEL}" qemu-install-v1; then
        echo "[CLEANUP] QEMU state retained: ownership/exit not confirmed" >&2
        exit_status=1
    fi
    return "${exit_status}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# Keep the installed tree and later client checks on the same source revision.
SOURCE_DIR="${TMP_DIR}/source"
snapshot_source "${ROOT_DIR}" "${SOURCE_DIR}"

# --- test fixtures ----------------------------------------------------------
ssh-keygen -q -t ed25519 -N "" -f "${TMP_DIR}/id_ed25519" -C "e2e-ztvps"
PUBKEY="$(cat "${TMP_DIR}/id_ed25519.pub")"
ADMIN_PASS="$(openssl rand -hex 12)"
ADGUARD_PASS="$(openssl rand -hex 12)"
WG_PASS="${NOOK_WG_PASSWORD:-Twelve\$COMPOSE_PROBE}"
WG_TRAFFIC_MODE="${NOOK_WG_TRAFFIC_MODE:-services}"
CLIENT_GUEST_STATE="/var/lib/nook-client-${TMP_DIR##*/}"

run_guest_client() {
    local action="$1"
    {
        printf 'set -euo pipefail\numask 077\n'
        printf 'export WG_PASSWORD=%q WG_PORT=%q WG_TRAFFIC_MODE=%q NOOK_VPN_BACKEND=%q WG_INTERNAL_DOMAIN=%q ADGUARD_INTERNAL_DOMAIN=%q CLIENT_ACTION=%q CLIENT_STATE=%q VAULTWARDEN_INTERNAL_DOMAIN=%q\n' \
            "${WG_PASS}" "${E2E_WG_PORT}" "${WG_TRAFFIC_MODE}" "${NOOK_VPN_BACKEND}" \
            "${WG_INTERNAL_DOMAIN}" "${ADGUARD_INTERNAL_DOMAIN}" "${action}" "${CLIENT_GUEST_STATE}" \
            "$([[ "${CLIENT_EXTENSION_READY}" == true ]] && printf '%s' "${VAULTWARDEN_INTERNAL_DOMAIN}")"
        cat "${SOURCE_DIR}/tests/e2e/client-in-guest.sh"
    } | run_remote_stdin "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" 'sudo bash -s'
}

reboot_and_await_guest() {
    local nonce previous_boot event_fd event boot reboot_status=0
    nonce="$(openssl rand -hex 16)"
    BOOT_GUEST_STATE="/var/lib/nook-reboot-${TMP_DIR##*/}"
    previous_boot="$(run_remote "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" \
        "${TMP_DIR}/id_ed25519" 'cat /proc/sys/kernel/random/boot_id')"
    BOOT_FIXTURE_ARMED=true
    {
        printf 'set -euo pipefail\numask 077\nmkdir -p -m 0700 %q\n' "${BOOT_GUEST_STATE}"
        printf 'cat >%q <<'"'"'READY_SCRIPT'"'"'\n' "${BOOT_GUEST_STATE}/ready.sh"
        printf 'set -euo pipefail\n'
        declare -f await_container_health
        printf 'await_container_health true\n'
        cat <<BOOT_SCRIPT
printf '\\nNOOK_READY ${nonce} %s\\n' "\$(cat /proc/sys/kernel/random/boot_id)" >/dev/ttyS0
BOOT_SCRIPT
        printf 'READY_SCRIPT\n'
        cat <<UNIT
cat >/etc/systemd/system/nook-e2e-ready.service <<'READY_UNIT'
[Unit]
After=docker.service ssh.service
Requires=docker.service ssh.service
[Service]
Type=oneshot
ExecStart=/bin/bash ${BOOT_GUEST_STATE}/ready.sh
TimeoutStartSec=210
[Install]
WantedBy=multi-user.target
READY_UNIT
systemctl daemon-reload
systemctl enable nook-e2e-ready.service
UNIT
    } | run_remote_stdin "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" \
        "${TMP_DIR}/id_ed25519" 'sudo bash -se'
    # inotify is armed and acknowledged before reboot. The guest's nonce is
    # emitted only after new-boot service health, never by a host timer.
    coproc BOOT_EVENTS {
        # Preserve the coprocess control pipe separately from Python's heredoc.
        exec python3 - "${TMP_DIR}/serial.log" "${nonce}" 3<&0 <<'PYBOOT'
import ctypes
import os
import selectors
import sys
import time

libc = ctypes.CDLL(None, use_errno=True)
descriptor = libc.inotify_init1(os.O_CLOEXEC | os.O_NONBLOCK)
if descriptor < 0:
    raise OSError(ctypes.get_errno(), "inotify_init1")
with os.fdopen(descriptor, "rb", buffering=0) as events, open(sys.argv[1], encoding="utf-8", errors="replace") as serial:
    if libc.inotify_add_watch(events.fileno(), os.fsencode(sys.argv[1]), 2 | 1024 | 2048) < 0:
        raise OSError(ctypes.get_errno(), "inotify_add_watch")
    serial.seek(0, os.SEEK_END)
    with selectors.DefaultSelector() as selector:
        selector.register(events, selectors.EVENT_READ)
        selector.register(3, selectors.EVENT_READ)
        print("ARMED", flush=True)
        deadline = time.monotonic() + 240
        pending = ""
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise SystemExit("guest readiness event timeout")
            ready = selector.select(remaining)
            if not ready:
                raise SystemExit("guest readiness event timeout")
            if any(key.fd == 3 for key, _ in ready):
                raise SystemExit("guest readiness observation cancelled")
            os.read(events.fileno(), 65536)
            pending += serial.read()
            lines = pending.split("\n")
            pending = lines.pop()
            for line in lines:
                if line.startswith("NOOK_READY " + sys.argv[2] + " "):
                    print(line.strip(), flush=True)
                    raise SystemExit(0)
PYBOOT
    }
    SERIAL_OBSERVER_PID="${BOOT_EVENTS_PID}"
    event_fd="${BOOT_EVENTS[0]}"
    local observer_input_fd="${BOOT_EVENTS[1]}"
    # Bash may close its coproc descriptors on asynchronous reap. Keep our own
    # writer until cleanup/success, then let EOF cancel the exact reader.
    exec {SERIAL_OBSERVER_CANCEL_FD}>&"${BOOT_EVENTS[1]}"
    exec {observer_input_fd}>&-
    IFS= read -r -t 10 -u "${event_fd}" event
    [[ "${event}" == ARMED ]] || fail "reboot observer did not arm"
    run_remote "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'sudo systemctl reboot' || reboot_status=$?
    # SSH may close during an accepted reboot. Only the nonce/new-boot event
    # and subsequent authenticated connection can establish success.
    [[ "${reboot_status}" == 0 || "${reboot_status}" == 255 ]] || fail "reboot command failed"
    IFS= read -r -t 250 -u "${event_fd}" event
    [[ "${event}" == "NOOK_READY ${nonce} "* ]] || fail "unexpected reboot readiness event"
    boot="${event##* }"
    [[ "${boot}" =~ ^[0-9a-f-]{36}$ && "${boot}" != "${previous_boot}" ]] || fail "stale boot event"
    wait "${SERIAL_OBSERVER_PID}"
    SERIAL_OBSERVER_PID=""
    exec {SERIAL_OBSERVER_CANCEL_FD}>&-
    SERIAL_OBSERVER_CANCEL_FD=""
    [[ "$(run_remote "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'cat /proc/sys/kernel/random/boot_id')" == "${boot}" ]] || fail "SSH boot identity differs from event"
}

copy_repo_to_guest() {
    local target="$1" port="$2" key="$3"
    run_remote "${target}" "${port}" "${key}" \
        "if ! command -v git >/dev/null || ! command -v strace >/dev/null; then
            sudo apt-get update -qq && sudo apt-get install -y -qq git strace || exit \$?
        fi
        command -v git >/dev/null && command -v strace >/dev/null &&
            python3 -c 'import os; descriptor = os.pidfd_open(os.getpid()); os.close(descriptor)'" || return
    tar -C "${SOURCE_DIR}" -czf - . | \
        run_remote_stdin "${target}" "${port}" "${key}" \
        "sudo mkdir -p /tmp/ztrepo && sudo find /tmp/ztrepo -mindepth 1 -delete && sudo tar xzf - -C /tmp/ztrepo && sudo chown -R \$(id -u):\$(id -g) /tmp/ztrepo && cd /tmp/ztrepo && git init -q -b '${INSTALL_REF}' && git add -A && git -c user.name=e2e -c user.email=e2e.invalid commit -qm e2e-source"
}

run_repository_installer() {
    local target="$1" port="$2" key="$3"
    local state_mode="${4:-fresh}"
    local credential_env=""
    local source_env=""
    local installer_log="${TMP_DIR}/installer.log"
    local installer_status=0
    vpn_executable >/dev/null || return
    credential_env="$(build_installer_credential_env \
        "${state_mode}" "${ADMIN_PASS}" "${ADGUARD_PASS}" "${WG_PASS}" "${PUBKEY}")"
    if [[ "${E2E_SOURCE_MODE}" == "development" ]]; then
        source_env="NOOK_DEV_MODE=1 NOOK_REPO_URL=/tmp/ztrepo NOOK_RELEASE_REF='${INSTALL_REF}'"
    fi
    run_remote "${target}" "${port}" "${key}" \
        "cd /tmp/ztrepo && sudo env \
        PATH='${E2E_DOCKER_PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}' \
        NOOK_NONINTERACTIVE=1 \
        ${source_env} \
        NOOK_SSH_PORT='${E2E_SSH_PORT}' \
        NOOK_WG_PORT='${E2E_WG_PORT}' \
        NOOK_ADMIN_USER=sysadmin \
        ${credential_env} \
        NOOK_WG_TRAFFIC_MODE='${WG_TRAFFIC_MODE}' \
        NOOK_VPN_BACKEND='${NOOK_VPN_BACKEND}' \
        NOOK_INTERNAL_DOMAIN_SUFFIX='${INTERNAL_DOMAIN_SUFFIX}' \
        NOOK_INTERNAL_DOMAINS='${WG_INTERNAL_DOMAIN} ${ADGUARD_INTERNAL_DOMAIN}' \
        NOOK_WG_HOST=127.0.0.1 \
        bash ./install.sh" 2>&1 | tee "${installer_log}" || installer_status=$?
    if [[ "${E2E_SOURCE_MODE}" == "development" ]]; then
        grep -Fq "NON-PRODUCTION DEVELOPMENT MODE" "${installer_log}" || \
            fail "development installer warning was not emitted"
    else
        grep -Eq "Verified signed release tag ${INSTALLER_RELEASE_REF//./\\.} for nikitasmadych2001@gmail\\.com at [0-9a-f]{40}\\." \
            "${installer_log}" || fail "production installer provenance was not emitted"
        ! grep -Fq "NON-PRODUCTION DEVELOPMENT MODE" "${installer_log}" || \
            fail "production installer emitted the development warning"
    fi
    # Callers intentionally use this function in an if/pipeline, disabling
    # errexit within it. Provenance checks must not mask a failed installer.
    return "${installer_status}"
}

run_vaultwarden_manager() {
    local target="$1" port="$2" key="$3"
    shift 3
    local vaultwarden_command
    vaultwarden_command="$(build_vaultwarden_command "$@")"
    run_remote "${target}" "${port}" "${key}" "${vaultwarden_command}"
}

verify_vaultwarden_clean_state() {
    local target="$1" port="$2" key="$3"
    # shellcheck disable=SC2016
    run_remote "${target}" "${port}" "${key}" \
        'sudo sh -eu -c '"'"'
            for path in \
                /opt/vps-nook/docker-compose.override.yml \
                /opt/vps-nook/Caddyfile.d/vaultwarden.conf \
                /opt/vps-nook/volumes/vaultwarden; do
                test ! -e "$path"
            done
            ! docker container inspect vaultwarden >/dev/null 2>&1
        '"'"''
}

verify_vaultwarden_targets() {
    local target="$1" port="$2" key="$3"
    # shellcheck disable=SC2016
    run_remote "${target}" "${port}" "${key}" \
        'sudo sh -eu -c '"'"'
            test -f /opt/vps-nook/docker-compose.override.yml
            test ! -L /opt/vps-nook/docker-compose.override.yml
            test -f /opt/vps-nook/Caddyfile.d/vaultwarden.conf
            test ! -L /opt/vps-nook/Caddyfile.d/vaultwarden.conf
            test -d /opt/vps-nook/volumes/vaultwarden
            test ! -L /opt/vps-nook/volumes/vaultwarden
            docker container inspect vaultwarden >/dev/null
        '"'"''
}

vaultwarden_core_container_ids() {
    local target="$1" port="$2" key="$3"
    run_remote "${target}" "${port}" "${key}" \
        'sudo docker inspect --format "{{.Name}}={{.Id}}" wg-easy adguard caddy'
}

verify_wg_login() {
    local target="$1" port="$2" key="$3" response
    # wg-easy 15.4 moved password login from POST /api/session to POST /api/auth/password
    # shellcheck disable=SC2016
    response="$(printf '%s\n' "${WG_PASS}" | \
        run_remote_stdin "${target}" "${port}" "${key}" \
        'IFS= read -r wg_password; curl -fsS -X POST -H "Content-Type: application/json" --data "{\"username\":\"admin\",\"password\":\"${wg_password}\",\"remember\":false}" http://127.0.0.1:51821/api/auth/password')"
    grep -q '"status":"success"' <<<"${response}" || fail "wg-easy login failed"
}

verify_bootstrap_secret_free() {
    local target="$1" port="$2" key="$3"
    # shellcheck disable=SC2016
    run_remote "${target}" "${port}" "${key}" \
        'sudo sh -eu -c '\''
            if grep -Eq "^[[:space:]]+INIT_[A-Z_]+:" /opt/vps-nook/docker-compose.yml; then exit 1; fi
            inspect_env="$(docker inspect wg-easy --format "{{range .Config.Env}}{{println .}}{{end}}")"
            if printf "%s\n" "$inspect_env" | grep -q "^INIT_PASSWORD="; then exit 1; fi
            if printf "%s\n" "$inspect_env" | grep "^INIT_" | grep -qvx "INIT_ENABLED=false"; then exit 1; fi
            if find /opt/vps-nook -maxdepth 1 -type f -name "docker-compose.yml.bak*" -print -quit | grep -q .; then exit 1; fi
        '\''' >/dev/null
}

verify_bootstrap_state() {
    local target="$1" port="$2" key="$3" expected="$4"
    run_remote "${target}" "${port}" "${key}" \
        "sudo EXPECTED_STATE='${expected}' python3 -c \"import os, pathlib, sqlite3; path=pathlib.Path('/opt/vps-nook/volumes/wg-easy/wg-easy.db'); expected=os.environ['EXPECTED_STATE']; rows=[] if not path.exists() else sqlite3.connect(path).execute('SELECT setup_step FROM general_table').fetchall(); complete=(rows == [(0,)]); raise SystemExit(0 if (complete if expected == 'complete' else not complete) else 1)\""
}

verify_bootstrap_auth_tasks_ran() {
    local log_path="$1"
    LOG_PATH="${log_path}" python3 - <<'PY'
import os
from pathlib import Path

lines = Path(os.environ["LOG_PATH"]).read_text(encoding="utf-8").splitlines()
tasks = (
    "Compose | Bootstrap | Authenticate initial wg-easy setup",
    "Compose | Bootstrap | Authenticate re-secured wg-easy setup",
)
for task in tasks:
    starts = [index for index, line in enumerate(lines) if line.startswith("TASK [") and task in line]
    if len(starts) != 1:
        raise SystemExit(1)
    start = starts[0] + 1
    end = next((index for index in range(start, len(lines)) if lines[index].startswith("TASK [")), len(lines))
    outcome = lines[start:end]
    if any("skipping:" in line for line in outcome) or not any(
        line.startswith(("ok:", "changed:")) for line in outcome
    ):
        raise SystemExit(1)
PY
}

verify_task_unchanged() {
    local log_path="$1" task_name="$2"
    LOG_PATH="${log_path}" TASK_NAME="${task_name}" python3 - <<'PY'
import os
from pathlib import Path

lines = Path(os.environ["LOG_PATH"]).read_text(encoding="utf-8").splitlines()
task_name = os.environ["TASK_NAME"]
starts = [index for index, line in enumerate(lines) if line.startswith("TASK [") and task_name in line]
if len(starts) != 1:
    raise SystemExit(1)
start = starts[0] + 1
end = next((index for index in range(start, len(lines)) if lines[index].startswith("TASK [")), len(lines))
# Ansible reports a changed task as `changed: [host]`; a no-change rerun must
# report `ok:` or `skipping:` for the same task instead.
if any(line.startswith("changed: [") for line in lines[start:end]):
    raise SystemExit(1)
if not any(line.startswith(("ok:", "skipping:")) for line in lines[start:end]):
    raise SystemExit(1)
PY
}

verify_task_skipped() {
    local log_path="$1" task_name="$2"
    LOG_PATH="${log_path}" TASK_NAME="${task_name}" python3 - <<'PY'
import os
from pathlib import Path

lines = Path(os.environ["LOG_PATH"]).read_text(encoding="utf-8").splitlines()
task_name = os.environ["TASK_NAME"]
starts = [index for index, line in enumerate(lines) if line.startswith("TASK [") and task_name in line]
if len(starts) != 1:
    raise SystemExit(1)
start = starts[0] + 1
end = next((index for index in range(start, len(lines)) if lines[index].startswith("TASK [")), len(lines))
if not any("skipping:" in line for line in lines[start:end]):
    raise SystemExit(1)
PY
}

run_compose_deployment() {
    local target="$1" port="$2" key="$3"
    local suffix="${4:-${INTERNAL_DOMAIN_SUFFIX:-internal}}"
    local wg_domain="${5:-${WG_INTERNAL_DOMAIN:-wg.internal}}"
    local adguard_domain="${6:-${ADGUARD_INTERNAL_DOMAIN:-adguard.internal}}"
    local docker_path="${7:-${E2E_DOCKER_PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}}"
    run_remote "${target}" "${port}" "${key}" \
        "sudo env PATH='${docker_path}' sh -c 'cd /opt/vps-nook-installer/repo && \
        exec /opt/vps-nook-installer/venv/bin/ansible-playbook \
        -i inventory/localhost.yml site.yml --tags compose \
        --vault-password-file /etc/vps-nook/installer-vault.pass \
        --extra-vars @/etc/vps-nook/installer-vault.yml \
        -e internal_domain_suffix=\"\$1\" \
        -e wg_internal_domain=\"\$2\" \
        -e adguard_internal_domain=\"\$3\"' \
        sh '${suffix}' '${wg_domain}' '${adguard_domain}'"
}

install_reload_audit() {
    local target="$1" port="$2" key="$3"
    run_remote "${target}" "${port}" "${key}" \
        "sudo install -d -m 0755 /tmp/e2e-docker-bin && printf '0\\n' | sudo tee /tmp/e2e-caddy-reload-count >/dev/null && printf '%s\\n' '#!/bin/sh' 'if [ \"\$1\" = exec ] && [ \"\$2\" = caddy ] && [ \"\$3\" = caddy ] && [ \"\$4\" = reload ]; then' '    count=\$(cat /tmp/e2e-caddy-reload-count)' '    printf \"%s\\\\n\" \"\$((count + 1))\" > /tmp/e2e-caddy-reload-count' '    if [ -e /tmp/e2e-caddy-fail-next-reload ]; then' '        unlink /tmp/e2e-caddy-fail-next-reload' '        exit 42' '    fi' 'fi' 'exec /usr/bin/docker \"\$@\"' | sudo tee /tmp/e2e-docker-bin/docker >/dev/null && sudo chmod 0755 /tmp/e2e-docker-bin/docker"
}

remote_reload_count() {
    local target="$1" port="$2" key="$3"
    run_remote "${target}" "${port}" "${key}" \
        "sudo cat /tmp/e2e-caddy-reload-count"
}

remote_caddy_admin_hash() {
    local target="$1" port="$2" key="$3"
    run_remote "${target}" "${port}" "${key}" \
        "sudo docker exec caddy wget -qO- http://127.0.0.1:2019/config/ | sha256sum | cut -d' ' -f1"
}

verify_caddy_site() {
    local target="$1" port="$2" key="$3" domain="$4" expected="$5"
    run_remote "${target}" "${port}" "${key}" \
        "curl -kfsS --resolve '${domain}:443:10.66.0.3' 'https://${domain}/'" | \
        grep -Fqx "${expected}" || fail "Caddy did not serve expected content for ${domain}"
}

verify_caddy_site_reachable() {
    local target="$1" port="$2" key="$3" domain="$4"
    run_remote "${target}" "${port}" "${key}" \
        "curl -kfsS --resolve '${domain}:443:10.66.0.3' 'https://${domain}/' -o /dev/null" || \
        fail "Caddy site became unreachable for ${domain}"
}

echo "[E2E] image=${QEMU_IMAGE}"
echo "[E2E] installer_commit=$(git rev-parse HEAD)"
echo "[E2E] source_mode=${E2E_SOURCE_MODE} ref=${INSTALL_REF} ssh_port=${E2E_SSH_PORT} wg_port=${E2E_WG_PORT} user=${QEMU_USER}"

# --- guest image + cloud-init seed + boot ------------------------------------
boot_vm "${TMP_DIR}" "${QEMU_IMAGE}" 20 "${QEMU_RAM_MIB}" 2 ztvps-e2e ztvps-e2e "" \
    "hostfwd=tcp:127.0.0.1:${QEMU_SSH_PORT}-:22" \
    "hostfwd=tcp:127.0.0.1:${QEMU_ADMIN_PORT}-:${E2E_SSH_PORT}" \
    "hostfwd=udp:127.0.0.1:${QEMU_WG_PORT}-:${E2E_WG_PORT}"
echo "[E2E] image_sha256=$(sha256sum "${TMP_DIR}/cloud.img" | cut -d' ' -f1)"

GUEST="${QEMU_USER}@127.0.0.1"
echo "[E2E] Waiting for cloud-init to finish (SSH on guest:22)..."
require_ssh_ready "${GUEST}" "${QEMU_SSH_PORT}" "${TMP_DIR}/id_ed25519" 60
E2E_KNOWN_HOSTS="${TMP_DIR}/known_hosts"
: >"${E2E_KNOWN_HOSTS}"
chmod 0600 "${E2E_KNOWN_HOSTS}"
record_ssh_host_key 127.0.0.1 "${QEMU_SSH_PORT}" "${E2E_KNOWN_HOSTS}"
export E2E_KNOWN_HOSTS
require_wrong_host_key_rejected "${GUEST}" "${QEMU_SSH_PORT}" "${TMP_DIR}/id_ed25519"
require_wrong_scp_host_key_rejected "${GUEST}" "${QEMU_SSH_PORT}" \
    "${TMP_DIR}/id_ed25519"

# --- copy the repo into the guest -------------------------------------------
echo "[E2E] Copying the repository into the guest..."
copy_repo_to_guest "${GUEST}" "${QEMU_SSH_PORT}" "${TMP_DIR}/id_ed25519"

echo "[E2E] Checking the installer sudo pipeline in a guest PTY..."
run_remote "${GUEST}" "${QEMU_SSH_PORT}" "${TMP_DIR}/id_ed25519" \
    "cd /tmp/ztrepo && python3 -m tests.e2e.installer_sudo"

if [[ "${NOOK_VPN_BACKEND}" == awg ]]; then
    run_remote "${GUEST}" "${QEMU_SSH_PORT}" "${TMP_DIR}/id_ed25519" \
        'sudo test ! -d /sys/module/amneziawg && sudo test ! -d /var/lib/dkms/amneziawg'
fi

if [[ "${DO_BOOTSTRAP_TIMEOUT}" == "true" ]]; then
    echo "[E2E] Injecting a bounded pre-setup wg-easy startup timeout..."
    run_remote "${GUEST}" "${QEMU_SSH_PORT}" "${TMP_DIR}/id_ed25519" \
        "python3 -c \"from pathlib import Path; path=Path('/tmp/ztrepo/roles/vps_orchestration/templates/docker-compose.yml.j2'); marker='    container_name: wg-easy\\n'; data=path.read_text(); count=data.count(marker); count == 1 or (_ for _ in ()).throw(RuntimeError('unexpected wg-easy service count')); path.write_text(data.replace(marker, marker + '    entrypoint: [\\\"sleep\\\", \\\"300\\\"]\\n'))\" && grep -q 'entrypoint: \[\"sleep\", \"300\"\]' /tmp/ztrepo/roles/vps_orchestration/templates/docker-compose.yml.j2 && cd /tmp/ztrepo && git add roles/vps_orchestration/templates/docker-compose.yml.j2 && git -c user.name=e2e -c user.email=e2e.invalid commit --amend --no-edit -q"
fi

# --- run the repository installer (non-interactive) --------------------------
echo "[E2E] Running the repository installer non-interactively (source_mode=${E2E_SOURCE_MODE})"
if [[ "${DO_BOOTSTRAP_TIMEOUT}" == "true" ]]; then
    bootstrap_failure_started="${SECONDS}"
    bootstrap_failure_log="${TMP_DIR}/bootstrap-failure.log"
    if run_repository_installer "${GUEST}" "${QEMU_SSH_PORT}" "${TMP_DIR}/id_ed25519" | \
        tee "${bootstrap_failure_log}"; then
        fail "injected wg-easy authentication timeout unexpectedly succeeded"
    fi
    bootstrap_failure_elapsed=$((SECONDS - bootstrap_failure_started))
    [[ "${bootstrap_failure_elapsed}" -ge 80 && "${bootstrap_failure_elapsed}" -le 1800 ]] || \
        fail "injected wg-easy authentication failure was not bounded"
    if grep -q "credential cleanup could not be verified" "${bootstrap_failure_log}"; then
        fail "safe upstream INIT default was rejected during cleanup"
    fi
    grep -q "secret state was scrubbed and setup remains retryable" \
        "${bootstrap_failure_log}" || fail "redacted retryable cleanup failure was not reported"
    record_ssh_host_key 127.0.0.1 "${QEMU_ADMIN_PORT}" "${E2E_KNOWN_HOSTS}"
    require_ssh_ready "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" 60
    verify_bootstrap_secret_free \
        "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
    verify_bootstrap_state \
        "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" incomplete
    echo "[E2E] Injected bootstrap failure was nonzero, bounded, secret-free, and incomplete"

    echo "[E2E] Restoring the production role and retrying normally..."
    copy_repo_to_guest \
        "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
    bootstrap_retry_log="${TMP_DIR}/bootstrap-retry.log"
    run_repository_installer \
        "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" existing | \
        tee "${bootstrap_retry_log}"
    verify_bootstrap_auth_tasks_ran "${bootstrap_retry_log}"
    verify_bootstrap_state \
        "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" complete
    echo "[E2E] Same-VM retry executed both authentication phases to durable completion"
else
    run_repository_installer "${GUEST}" "${QEMU_SSH_PORT}" "${TMP_DIR}/id_ed25519"
fi

echo "[E2E] Verifying the deployed stack on the hardened SSH port ${QEMU_ADMIN_PORT}"
if ! ssh-keygen -F "[127.0.0.1]:${QEMU_ADMIN_PORT}" \
    -f "${E2E_KNOWN_HOSTS}" >/dev/null; then
    record_ssh_host_key 127.0.0.1 "${QEMU_ADMIN_PORT}" "${E2E_KNOWN_HOSTS}"
fi
require_wrong_host_key_rejected "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" \
    "${TMP_DIR}/id_ed25519"
export E2E_SSH_PORT E2E_WG_PORT
verify_deployment "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
verify_traffic_mode "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" \
    "${TMP_DIR}/id_ed25519" "${WG_TRAFFIC_MODE}"
verify_wg_login "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
verify_bootstrap_secret_free \
    "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
echo "[E2E] wg-easy login and secret scrub verified"

if [[ "${NOOK_VPN_BACKEND}" == awg ]]; then
    echo "[E2E] Verifying standalone AWG build-service cancellation..."
    run_remote "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'sudo python3 /opt/vps-nook-installer/repo/tests/e2e/awg-build-cancellation.py /usr/local/lib/vps-nook/awg_module.py'
fi

if [[ "${DO_IDEMPOTENCY}" == true ]]; then
    echo "[E2E] Exercising interrupted initial setup before creating clients..."
    # Fresh installs copy as the cloud user. Retry source must belong to the
    # administrator after SSH cutover, including runs without timeout injection.
    copy_repo_to_guest "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
    run_remote "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'sudo docker stop wg-easy >/dev/null'
    run_remote_stdin "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'sudo python3 - /opt/vps-nook/volumes/wg-easy/wg-easy.db' \
        <"${SOURCE_DIR}/tests/e2e/bootstrap_retry.py"
    run_repository_installer \
        "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" existing
    verify_bootstrap_state "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" complete
    verify_wg_login "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
    verify_bootstrap_secret_free \
        "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
    echo "[E2E] Nonzero setup state retried to durable completion"
fi

if [[ "${DO_CLIENT_TEST}" == true ]]; then
    run_remote "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "sudo /opt/vps-nook-installer/repo/tests/e2e/prepare-vpn-client.sh '${NOOK_VPN_BACKEND}'"
    # Client preparation occurs only after production server module installation.
    CLIENT_PREPARED=true
    run_guest_client prepare
fi

if [[ "${DO_VAULTWARDEN}" == "true" ]]; then
    vaultwarden_target="sysadmin@127.0.0.1"
    echo "[E2E] Installing Vaultwarden through the operator recipe..."
    run_remote "${vaultwarden_target}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'sudo test -x /opt/vps-nook-installer/repo/examples/vaultwarden/manage.sh'
    verify_vaultwarden_clean_state \
        "${vaultwarden_target}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
    vaultwarden_core_ids_before="$(vaultwarden_core_container_ids \
        "${vaultwarden_target}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519")"
    run_vaultwarden_manager \
        "${vaultwarden_target}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" check
    verify_vaultwarden_clean_state \
        "${vaultwarden_target}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
    [[ "$(vaultwarden_core_container_ids "${vaultwarden_target}" "${QEMU_ADMIN_PORT}" \
        "${TMP_DIR}/id_ed25519")" == "${vaultwarden_core_ids_before}" ]] || \
        fail "Vaultwarden check changed a core container"

    vaultwarden_install_status=0
    run_vaultwarden_manager \
        "${vaultwarden_target}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" install || \
        vaultwarden_install_status=$?
    [[ "${vaultwarden_install_status}" -eq 0 ]] || \
        fail "Vaultwarden clean install failed with status ${vaultwarden_install_status}"
    run_vaultwarden_manager \
        "${vaultwarden_target}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" verify
    verify_vaultwarden_targets \
        "${vaultwarden_target}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
    [[ "$(vaultwarden_core_container_ids "${vaultwarden_target}" "${QEMU_ADMIN_PORT}" \
        "${TMP_DIR}/id_ed25519")" == "${vaultwarden_core_ids_before}" ]] || \
        fail "Vaultwarden install recreated a core container"

    vaultwarden_container_id_before="$(run_remote \
        "${vaultwarden_target}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'sudo docker inspect vaultwarden --format "{{.Id}}"')"
    run_vaultwarden_manager \
        "${vaultwarden_target}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" install --resume
    run_vaultwarden_manager \
        "${vaultwarden_target}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" verify
    [[ "$(run_remote "${vaultwarden_target}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'sudo docker inspect vaultwarden --format "{{.Id}}"')" == "${vaultwarden_container_id_before}" ]] || \
        fail "Vaultwarden exact resume recreated the container"
    copy_repo_to_guest \
        "${vaultwarden_target}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"

    echo "[E2E] Activating the Vaultwarden Caddy fragment through the installer..."
    [[ "${DO_CLIENT_TEST}" != true ]] || run_guest_client check
    run_repository_installer \
        "${vaultwarden_target}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" existing
    CLIENT_EXTENSION_READY=true
    [[ "${DO_CLIENT_TEST}" != true ]] || run_guest_client check
    verify_deployment \
        "${vaultwarden_target}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
    run_vaultwarden_manager \
        "${vaultwarden_target}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" install --resume
    run_vaultwarden_manager \
        "${vaultwarden_target}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" verify
    echo "[E2E] Vaultwarden recipe and installer-owned Caddy activation verified"
fi

if [[ "${DO_STOPPED_CONTAINER}" == "true" ]]; then
    stopped_log="${TMP_DIR}/stopped-container.log"
    if ! run_remote "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" \
        "${TMP_DIR}/id_ed25519" 'sudo docker stop --time 15 adguard >/dev/null'; then
        fail "could not stop AdGuard for the negative health probe"
    fi
    if (verify_deployment "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" \
        "${TMP_DIR}/id_ed25519") >"${stopped_log}" 2>&1; then
        fail "stopped AdGuard container was accepted as healthy"
    fi
    grep -q 'container adguard is not running and healthy' "${stopped_log}" || \
        fail "stopped-container failure did not identify adguard"
    {
        declare -f await_container_health
        printf 'await_container_health docker start adguard\n'
    } | run_remote_stdin "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'sudo bash -se'
    verify_deployment "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" \
        "${TMP_DIR}/id_ed25519"
    echo "[E2E] Stopped container was identified and recovered"
fi

if [[ "${DO_REBOOT}" == "true" ]]; then
    echo "[E2E] Rebooting the VM and re-verifying..."
    [[ "${DO_CLIENT_TEST}" != true ]] || run_guest_client check
    reboot_and_await_guest
    verify_deployment "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
    verify_traffic_mode "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" \
        "${TMP_DIR}/id_ed25519" "${WG_TRAFFIC_MODE}"
    if [[ "${DO_VAULTWARDEN}" == "true" ]]; then
        run_vaultwarden_manager \
            "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" install --resume
        run_vaultwarden_manager \
            "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" verify
    fi
    echo "[E2E] Reboot survival verified"
    [[ "${DO_CLIENT_TEST}" != true ]] || run_guest_client check
fi

if [[ "${DO_KERNEL_UPGRADE}" == "true" ]]; then
    echo "[E2E] Qualifying a forward signed kernel update..."
    admin="sysadmin@127.0.0.1"
    artifacts="${E2E_ARTIFACT_DIR:-${ROOT_DIR}/tests/e2e/artifacts/kernel-upgrade-${QEMU_USER}}"
    install -d -m 0700 "${artifacts}"
    predicates="${artifacts}/predicates.log"
    : >"${predicates}"
    kernel_before="$(run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" 'uname -r')"
    sshd_before="$(run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'sudo sha256sum /etc/ssh/sshd_config' | awk '{print $1}')"
    echo "predicate.kernel_before=${kernel_before}" | tee -a "${predicates}"

    echo "[E2E] Refreshing the distro archive index inside the guest..."
    if ! run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'sudo apt-get update -qq' >"${artifacts}/kernel-apt-update.log" 2>&1; then
        echo 'predicate.kernel_decision=APT_INDEX_FAILED' | tee -a "${predicates}" >&2
        fail "kernel-upgrade gate could not refresh the signed distro archive index"
    fi
    run_remote_stdin "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" 'sudo bash -s' \
        >"${artifacts}/kernel-available.txt" <<'REMOTE'
set -euo pipefail
. /etc/os-release
case "${ID}" in
  debian)
    image_pattern='^linux-image-6\.1\.0-[0-9]+-(cloud-)?amd64$'
    header_pattern='^linux-headers-6\.1\.0-[0-9]+-(cloud-)?amd64$' ;;
  ubuntu)
    image_pattern='^linux-image-6\.8\.0-[0-9]+-generic$'
    header_pattern='^linux-headers-6\.8\.0-[0-9]+-generic$' ;;
  *) exit 3 ;;
esac
echo '[available]'
apt-cache search --names-only "${image_pattern}" | awk '{print $1}' | sed 's/^linux-image-//' | sort -u
echo '[headers]'
apt-cache search --names-only "${header_pattern}" | awk '{print $1}' | sort -u
REMOTE

    decision="$(python3 - "${ROOT_DIR}" "${QEMU_USER}" "${kernel_before}" "${artifacts}/kernel-available.txt" <<'PY'
import importlib.util, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location(
    "kernel_upgrade_plan", Path(sys.argv[1], "tests/e2e/kernel_upgrade_plan.py"))
plan = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = plan
spec.loader.exec_module(plan)
available, headers, section = [], [], None
for line in Path(sys.argv[4]).read_text().splitlines():
    line = line.strip()
    if line == "[available]":
        section = available
    elif line == "[headers]":
        section = headers
    elif line and section is not None:
        section.append(line)
result = plan.decide(distro=sys.argv[2], installed=sys.argv[3], available=available,
                     headers=headers, apt_ok=True)
print(f"outcome={result['outcome']}")
print(f"target={result.get('target') or ''}")
PY
)"
    kernel_outcome="$(printf '%s\n' "${decision}" | sed -n 's/^outcome=//p')"
    kernel_target="$(printf '%s\n' "${decision}" | sed -n 's/^target=//p')"
    echo "predicate.kernel_decision=${kernel_outcome}" | tee -a "${predicates}"
    case "${kernel_outcome}" in
        TARGET) ;;
        NO_NEWER_ABI)
            echo 'predicate.kernel_update=FAIL:NO_NEWER_ABI' | tee -a "${predicates}" >&2
            fail "no strictly newer supported kernel is published for ${kernel_before}; refusing to record an unproven pass"
            ;;
        *) fail "kernel-upgrade gate refused: ${kernel_outcome}" ;;
    esac
    echo "predicate.kernel_target=${kernel_target}" | tee -a "${predicates}"

    awg_version="$(sed -n "s/^VERSION = '\([^']*\)'$/\1/p" \
        "${ROOT_DIR}/roles/vps_orchestration/files/awg_module.py")"
    [[ -n "${awg_version}" ]] || fail "could not derive the pinned AWG module version"

    echo "[E2E] Installing ${kernel_target} with matching headers through the signed distro path..."
    install_rc=0
    run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
         'linux-image-${kernel_target}' 'linux-headers-${kernel_target}'" \
        >"${artifacts}/kernel-install.log" 2>&1 || install_rc=$?

    echo "[E2E] Verifying hook evidence and the installed receipt for the target ABI before reboot..."
    verify_rc=0
    run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "sudo /usr/bin/python3 /usr/local/lib/vps-nook/awg_module.py verify-update --kernel '${kernel_target}'" \
        >"${artifacts}/kernel-verify-update.log" 2>&1 || verify_rc=$?
    run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" 'sudo dkms status' \
        >"${artifacts}/kernel-dkms-status.log"
    dkms_ok=false
    if awk -F', ' -v target="${kernel_target}" -v pinned="amneziawg/${awg_version}+nook." \
        'index($1, pinned) == 1 && $2 == target && /: installed$/ { found = 1 } END { exit found ? 0 : 1 }' \
        "${artifacts}/kernel-dkms-status.log"; then
        dkms_ok=true
    fi
    transaction_class="$(python3 - "${ROOT_DIR}" "${install_rc}" "${verify_rc}" "${dkms_ok}" <<'PY'
import importlib.util, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location(
    "kernel_upgrade_plan", Path(sys.argv[1], "tests/e2e/kernel_upgrade_plan.py"))
plan = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = plan
spec.loader.exec_module(plan)
print(plan.classify_transaction(install_rc=int(sys.argv[2]), verify_rc=int(sys.argv[3]),
                                dkms_installed=sys.argv[4] == "true"))
PY
)"
    echo "predicate.kernel_transaction=${transaction_class}" | tee -a "${predicates}"
    [[ "${transaction_class}" == "OK" ]] || \
        fail "AWG forward kernel transaction failed: ${transaction_class}"
    run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "dpkg-query -W 'linux-image-${kernel_target}' 'linux-headers-${kernel_target}'" \
        >"${artifacts}/kernel-package-versions.log"
    # shellcheck disable=SC2016  # expanded by the guest shell, not locally
    run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'for hook in /etc/kernel/postinst.d/zz-vps-nook-awg /etc/kernel/header_postinst.d/zz-vps-nook-awg; do
             sudo test -f "$hook" && sudo test -x "$hook" && sudo grep -q verify-update "$hook" || exit 1
         done' || fail "automatic AWG kernel verification hooks are missing or not executable"
    echo 'predicate.kernel_hook_files=PASS' | tee -a "${predicates}"
    echo 'predicate.kernel_hook_evidence=PASS' | tee -a "${predicates}"

    echo "[E2E] Rebooting onto the target kernel..."
    reboot_and_await_guest

    booted="$(run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" 'uname -r')"
    [[ "${booted}" == "${kernel_target}" ]] || fail "guest booted ${booted}, expected ${kernel_target}"
    module_version="$(run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'cat /sys/module/amneziawg/version')"
    module_srcversion="$(run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'cat /sys/module/amneziawg/srcversion')"
    [[ "${module_version}" == "${awg_version}" ]] || fail "loaded AWG module version mismatch: ${module_version}"
    module_loaded=false
    if [[ -n "${module_version}" && -n "${module_srcversion}" ]]; then
        module_loaded=true
    fi
    receipt_record="$(run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "sudo /usr/bin/python3 -I -c \"import json;d=json.load(open('/var/lib/vps-nook/amneziawg/receipt.json'));r=d['kernels']['${kernel_target}'];print(r['phase'], r.get('srcversion',''))\"")" || \
        fail "could not read the target AWG receipt after reboot"
    receipt_phase="${receipt_record%% *}"
    receipt_srcversion="${receipt_record#* }"
    hook_ok="$(python3 - "${ROOT_DIR}" "${booted}" "${kernel_target}" "${receipt_phase}" "${module_loaded}" <<'PY'
import importlib.util, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location(
    "kernel_upgrade_plan", Path(sys.argv[1], "tests/e2e/kernel_upgrade_plan.py"))
plan = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = plan
spec.loader.exec_module(plan)
print(plan.hook_evidence_ok(booted=sys.argv[2], target=sys.argv[3],
                            module_loaded=sys.argv[5] == "true",
                            receipt_phase=sys.argv[4]))
PY
)"
    [[ "${hook_ok}" == "True" ]] || \
        fail "target receipt phase '${receipt_phase}' does not prove the postinst hook for ${kernel_target}"
    [[ "${receipt_srcversion}" == "${module_srcversion}" ]] || \
        fail "loaded AWG identity ${module_srcversion} differs from the target receipt ${receipt_srcversion}"
    echo "predicate.kernel_receipt=${receipt_phase}" | tee -a "${predicates}"
    run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "sudo docker exec wg-easy $(vpn_executable) show wg0" >/dev/null || \
        fail "AWG interface is not usable on the target kernel"
    sshd_after="$(run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'sudo sha256sum /etc/ssh/sshd_config' | awk '{print $1}')"
    [[ "${sshd_after}" == "${sshd_before}" ]] || fail "administrator SSH identity changed across the kernel update"
    [[ "${DO_CLIENT_TEST}" != true ]] || run_guest_client check

    # The first controller pass after a forward update may legitimately stamp the
    # receipt from installed to ready. The no-change proof belongs to the second
    # pass, so run the first one here and require a ready receipt afterwards.
    echo "[E2E] Running the first controller pass after the kernel update..."
    copy_repo_to_guest "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
    run_repository_installer "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" existing || \
        fail "first controller pass after the kernel update failed"
    verify_deployment "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
    receipt_phase_after="$(run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "sudo /usr/bin/python3 -I -c \"import json;d=json.load(open('/var/lib/vps-nook/amneziawg/receipt.json'));print(d['kernels']['${kernel_target}']['phase'])\"")"
    [[ "${receipt_phase_after}" == "ready" ]] || \
        fail "receipt did not reach ready after the first controller pass: ${receipt_phase_after}"
    receipt_ready_record="$(run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "sudo /usr/bin/python3 -I -c \"import json;d=json.load(open('/var/lib/vps-nook/amneziawg/receipt.json'));r=d['kernels']['${kernel_target}'];print(r['phase'], r.get('module_sha256',''), r.get('srcversion',''), r.get('vermagic',''))\"")"
    echo "predicate.kernel_receipt_after_first_pass=${receipt_ready_record}" | tee -a "${predicates}"

    echo "predicate.kernel_after=${booted}" | tee -a "${predicates}"
    echo "predicate.kernel_module_version=${module_version}" | tee -a "${predicates}"
    echo "predicate.kernel_module_srcversion=${module_srcversion}" | tee -a "${predicates}"
    echo 'predicate.kernel_forward_update=PASS' | tee -a "${predicates}"
fi

if [[ "${DO_IDEMPOTENCY}" == "true" ]]; then
    mark_step() {
        [[ -n "${E2E_ARTIFACT_DIR:-}" ]] || return 0
        install -d -m 0700 "${E2E_ARTIFACT_DIR}"
        printf '%s\n' "$1" >>"${E2E_ARTIFACT_DIR}/steps.log"
    }
    mark_step idempotency:start
    install_reload_audit \
        "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
    E2E_DOCKER_PATH="/tmp/e2e-docker-bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    wg_container_id_before="$(run_remote "sysadmin@127.0.0.1" \
        "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'sudo docker inspect wg-easy --format "{{.Id}}"')"
    adguard_container_id_before="$(run_remote "sysadmin@127.0.0.1" \
        "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'sudo docker inspect adguard --format "{{.Id}}"')"
    caddy_container_id_before="$(run_remote "sysadmin@127.0.0.1" \
        "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'sudo docker inspect caddy --format "{{.Id}}"')"
    caddy_admin_hash_before="$(remote_caddy_admin_hash \
        "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519")"
    mark_step idempotency:container-ids
    echo "[E2E] Re-copying the repository into the guest (the reboot clears /tmp)..."
    copy_repo_to_guest \
        "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
    echo "[E2E] Re-running the installer to verify idempotency..."
    [[ "${DO_CLIENT_TEST}" != true ]] || run_guest_client check
    mark_step idempotency:pre-rerun-client
    idempotency_log="${TMP_DIR}/idempotency.log"
    if ! run_repository_installer \
        "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" existing | \
        tee "${idempotency_log}"; then
        if [[ -n "${E2E_ARTIFACT_DIR:-}" ]]; then
            install -d -m 0700 "${E2E_ARTIFACT_DIR}"
            grep -E '^(TASK|PLAY RECAP|fatal|failed=|changed=|ok=|\[ERROR\])' "${idempotency_log}" |
                tail -40 >"${E2E_ARTIFACT_DIR}/installer-rerun-tail.log"
        fi
        fail "installer rerun failed after the forward kernel update"
    fi
    mark_step idempotency:rerun-done
    echo "[E2E] Verifying the stack after the second installer run..."
    verify_deployment "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
    [[ "${DO_CLIENT_TEST}" != true ]] || run_guest_client check
    wg_container_id_after="$(run_remote "sysadmin@127.0.0.1" \
        "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'sudo docker inspect wg-easy --format "{{.Id}}"')"
    adguard_container_id_after="$(run_remote "sysadmin@127.0.0.1" \
        "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'sudo docker inspect adguard --format "{{.Id}}"')"
    caddy_container_id_after="$(run_remote "sysadmin@127.0.0.1" \
        "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'sudo docker inspect caddy --format "{{.Id}}"')"
    caddy_admin_hash_after="$(remote_caddy_admin_hash \
        "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519")"
    [[ "${wg_container_id_after}" == "${wg_container_id_before}" ]] || \
        fail "completed wg-easy setup was recreated"
    [[ "${adguard_container_id_after}" == "${adguard_container_id_before}" ]] || \
        fail "AdGuard was recreated on a no-change rerun"
    [[ "${caddy_container_id_after}" == "${caddy_container_id_before}" ]] || \
        fail "Caddy was recreated on a no-change rerun"
    [[ "${caddy_admin_hash_after}" == "${caddy_admin_hash_before}" ]] || \
        fail "Caddy active config changed on a no-change rerun"
    verify_task_skipped "${idempotency_log}" "Compose | Activate | Reload running Caddy" || \
        fail "Caddy reload was not skipped on a no-change rerun"
    if [[ "${DO_KERNEL_UPGRADE}" == "true" ]]; then
        # The prepare task re-verifies on every run, so compare the managed
        # identity instead of the task's changed flag.
        receipt_after_rerun="$(run_remote "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" \
            "${TMP_DIR}/id_ed25519" \
            "sudo /usr/bin/python3 -I -c \"import json;d=json.load(open('/var/lib/vps-nook/amneziawg/receipt.json'));r=d['kernels']['${kernel_target}'];print(r['phase'], r.get('module_sha256',''), r.get('srcversion',''), r.get('vermagic',''))\"")"
        [[ "${receipt_after_rerun}" == "${receipt_ready_record}" ]] || \
            fail "AWG receipt identity changed on the no-change rerun"
        module_srcversion_after="$(run_remote "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" \
            "${TMP_DIR}/id_ed25519" 'cat /sys/module/amneziawg/srcversion')"
        [[ "${module_srcversion_after}" == "${module_srcversion}" ]] || \
            fail "loaded AWG identity changed on the no-change rerun"
        verify_task_unchanged "${idempotency_log}" \
            "AmneziaWG | Prepare | Build install and verify running-kernel module" || \
            fail "AWG module preparation reported a change on the no-change rerun"
        verify_task_unchanged "${idempotency_log}" \
            "Netfilter | Runtime | Confirm persistent AmneziaWG readiness" || \
            fail "AWG readiness reported a change on the no-change rerun"
        echo "predicate.kernel_receipt_after_rerun=${receipt_after_rerun}" | tee -a "${predicates}"
        echo 'predicate.kernel_gate=PASS' | tee -a "${predicates}"
    fi
    [[ "$(remote_reload_count "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519")" == 0 ]] || \
        fail "Caddy reload was invoked on a no-change rerun"
    verify_wg_login "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
    verify_bootstrap_secret_free \
        "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
    if [[ "${DO_VAULTWARDEN}" == "true" ]]; then
        run_vaultwarden_manager \
            "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" install --resume
        run_vaultwarden_manager \
            "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" verify
    fi
    echo "[E2E] Completed rerun preserved wg-easy identity and credentials"

    caddy_managed_hash_before="$(run_remote "sysadmin@127.0.0.1" \
        "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "sudo sha256sum /opt/vps-nook/Caddyfile | cut -d' ' -f1")"
    if [[ "${DO_INVALID_CADDY}" == "true" || "${DO_IDEMPOTENCY}" == "true" ]]; then
    echo "[E2E] Rejecting an invalid Caddyfile.d candidate without changing the live site..."
    run_remote "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "printf '%s\\n' 'caddy-transaction.invalid {' | sudo tee /opt/vps-nook/Caddyfile.d/e2e-invalid.conf >/dev/null"
    invalid_caddy_log="${TMP_DIR}/invalid-caddy.log"
    if run_compose_deployment \
        "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" | \
        tee "${invalid_caddy_log}"; then
        fail "invalid Caddyfile.d candidate unexpectedly deployed"
    fi
    grep -Fq "Caddy candidate validation failed" "${invalid_caddy_log}" || \
        fail "invalid Caddy candidate did not report validation failure"
    caddy_managed_hash_after="$(run_remote "sysadmin@127.0.0.1" \
        "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "sudo sha256sum /opt/vps-nook/Caddyfile | cut -d' ' -f1")"
    [[ "${caddy_managed_hash_after}" == "${caddy_managed_hash_before}" ]] || \
        fail "invalid Caddy candidate replaced the managed Caddyfile"
    [[ "$(remote_caddy_admin_hash "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519")" == "${caddy_admin_hash_before}" ]] || \
        fail "invalid Caddy candidate changed the active admin config"
    [[ "$(run_remote "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" 'sudo docker inspect caddy --format "{{.Id}}"')" == "${caddy_container_id_before}" ]] || \
        fail "invalid Caddy candidate recreated Caddy"
    verify_caddy_site_reachable "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" \
        "${TMP_DIR}/id_ed25519" "${WG_INTERNAL_DOMAIN:-wg.internal}"
    fi

    echo "[E2E] Rolling back the managed file and active config after an injected reload failure..."
    run_remote "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "sudo rm -f /opt/vps-nook/Caddyfile.d/e2e-invalid.conf && sudo touch /tmp/e2e-caddy-fail-next-reload"
    reload_failure_log="${TMP_DIR}/reload-failure.log"
    if run_compose_deployment \
        "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "${INTERNAL_DOMAIN_SUFFIX}" "wg-rollback.${INTERNAL_DOMAIN_SUFFIX}" \
        "${ADGUARD_INTERNAL_DOMAIN}" | \
        tee "${reload_failure_log}"; then
        fail "injected Caddy reload failure unexpectedly deployed"
    fi
    grep -Fq "prior managed and active configuration were restored" \
        "${reload_failure_log}" || fail "Caddy reload failure did not report rollback"
    [[ "$(run_remote "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" "sudo sha256sum /opt/vps-nook/Caddyfile | cut -d' ' -f1")" == "${caddy_managed_hash_before}" ]] || \
        fail "reload failure did not restore the prior managed Caddyfile"
    [[ "$(remote_caddy_admin_hash "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519")" == "${caddy_admin_hash_before}" ]] || \
        fail "reload failure did not restore the prior active config"
    [[ "$(run_remote "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" 'sudo docker inspect caddy --format "{{.Id}}"')" == "${caddy_container_id_before}" ]] || \
        fail "reload failure recreated Caddy"
    [[ "$(remote_reload_count "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519")" == 2 ]] || \
        fail "reload failure did not attempt exactly one changed reload and one rollback reload"
    verify_caddy_site_reachable "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" \
        "${TMP_DIR}/id_ed25519" "${WG_INTERNAL_DOMAIN}"
    echo "[E2E] Recovering with a valid Caddyfile.d change and live reload..."
    caddy_probe_domain="caddy-probe.${INTERNAL_DOMAIN_SUFFIX:-internal}"
    run_remote "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "sudo rm -f /opt/vps-nook/Caddyfile.d/e2e-invalid.conf && printf '%s\\n' '${caddy_probe_domain} {' '    tls internal' '    respond caddy-probe-live 200' '}' | sudo tee /opt/vps-nook/Caddyfile.d/e2e-valid.conf >/dev/null"
    recovery_caddy_log="${TMP_DIR}/recovery-caddy.log"
    run_compose_deployment \
        "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" | \
        tee "${recovery_caddy_log}"
    caddy_admin_hash_recovered="$(remote_caddy_admin_hash \
        "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519")"
    [[ "${caddy_admin_hash_recovered}" != "${caddy_admin_hash_before}" ]] || \
        fail "valid Caddyfile.d change did not update active admin config"
    [[ "$(run_remote "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" 'sudo docker inspect caddy --format "{{.Id}}"')" == "${caddy_container_id_before}" ]] || \
        fail "valid Caddyfile.d change recreated Caddy"
    [[ "$(remote_reload_count "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519")" == 3 ]] || \
        fail "valid Caddyfile.d change did not invoke exactly one additional reload"
    verify_caddy_site "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" \
        "${TMP_DIR}/id_ed25519" "${caddy_probe_domain}" caddy-probe-live
    run_remote "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "sudo rm -f /opt/vps-nook/Caddyfile.d/e2e-valid.conf"
    run_compose_deployment \
        "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" >/dev/null
    [[ "$(remote_reload_count "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519")" == 4 ]] || \
        fail "Caddy fixture cleanup did not invoke exactly one additional reload"
    run_remote "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "sudo rm -rf /tmp/e2e-docker-bin /tmp/e2e-caddy-reload-count /tmp/e2e-caddy-fail-next-reload"
    unset E2E_DOCKER_PATH
    echo "[E2E] Invalid candidate preserved live state; valid recovery reloaded without recreation"
fi

if [[ "${DO_KERNEL_REFUSAL}" == "true" ]]; then
    echo "[E2E] Qualifying forward kernel-update refusals..."
    admin="sysadmin@127.0.0.1"
    artifacts="${E2E_ARTIFACT_DIR:-${ROOT_DIR}/tests/e2e/artifacts/kernel-refusal-${QEMU_USER}}"
    install -d -m 0700 "${artifacts}"
    predicates="${artifacts}/refusal.log"
    : >"${predicates}"
    kernel_before="$(run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" 'uname -r')"
    boot_before="$(run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'cat /proc/sys/kernel/random/boot_id')"
    echo "refusal.kernel_before=${kernel_before}" | tee -a "${predicates}"

    repair_dpkg() {
        local target="$1" audit
        # Purge the refused target explicitly: a successful DKMS build still
        # cannot configure it, because the Nook hook requires an installed
        # receipt that only the role creates.
        run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
            "sudo dpkg --configure -a >/dev/null 2>&1 || true
             sudo dpkg --purge --force-all 'linux-image-${target}' 'linux-headers-${target}' >/dev/null 2>&1 || true
             sudo apt-get -f install -y >/dev/null 2>&1 || true" 2>/dev/null || true
        audit="$(run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
            'sudo dpkg --audit' 2>/dev/null || true)"
        if printf '%s\n' "${audit}" | grep -qF "${target}"; then
            fail "dpkg remained inconsistent for the refused target ${target}: ${audit}"
        fi
    }

    if ! run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'sudo apt-get update -qq' >"${artifacts}/apt-update.log" 2>&1; then
        fail "refusal fixtures could not refresh the signed distro archive index"
    fi
    run_remote_stdin "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" 'sudo bash -s' \
        >"${artifacts}/available.txt" <<'REMOTE'
set -euo pipefail
. /etc/os-release
case "${ID}" in
  debian) image_pattern='^linux-image-6\.1\.0-[0-9]+-(cloud-)?amd64$'; header_pattern='^linux-headers-6\.1\.0-[0-9]+-(cloud-)?amd64$' ;;
  ubuntu) image_pattern='^linux-image-6\.8\.0-[0-9]+-generic$'; header_pattern='^linux-headers-6\.8\.0-[0-9]+-generic$' ;;
  *) exit 3 ;;
esac
echo '[available]'
apt-cache search --names-only "${image_pattern}" | awk '{print $1}' | sed 's/^linux-image-//' | sort -u
echo '[headers]'
apt-cache search --names-only "${header_pattern}" | awk '{print $1}' | sort -u
REMOTE
    decision="$(python3 - "${ROOT_DIR}" "${QEMU_USER}" "${kernel_before}" "${artifacts}/available.txt" <<'PY'
import importlib.util, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location(
    "kernel_upgrade_plan", Path(sys.argv[1], "tests/e2e/kernel_upgrade_plan.py"))
plan = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = plan
spec.loader.exec_module(plan)
available, headers, section = [], [], None
for line in Path(sys.argv[4]).read_text().splitlines():
    line = line.strip()
    if line == "[available]":
        section = available
    elif line == "[headers]":
        section = headers
    elif line and section is not None:
        section.append(line)
result = plan.decide(distro=sys.argv[2], installed=sys.argv[3], available=available,
                     headers=headers, apt_ok=True)
print(f"outcome={result['outcome']}")
print(f"target={result.get('target') or ''}")
PY
)"
    refusal_outcome="$(printf '%s\n' "${decision}" | sed -n 's/^outcome=//p')"
    refusal_target="$(printf '%s\n' "${decision}" | sed -n 's/^target=//p')"
    [[ "${refusal_outcome}" == "TARGET" ]] || \
        fail "refusal fixtures need an available target kernel, got ${refusal_outcome}"
    echo "refusal.target=${refusal_target}" | tee -a "${predicates}"

    assert_no_reboot() {
        local booted id
        booted="$(run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" 'uname -r')"
        id="$(run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
            'cat /proc/sys/kernel/random/boot_id')"
        [[ "${booted}" == "${kernel_before}" ]] || fail "refusal rebooted onto ${booted}"
        [[ "${id}" == "${boot_before}" ]] || fail "refusal changed the boot identity"
        verify_deployment "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
    }

    # Refusal 1: the real DKMS build fails while the postinst attempts it.
    echo "[E2E] Refusal fixture: DKMS build fails..."
    # shellcheck disable=SC2016  # expanded by the guest shell, not locally
    run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'for tool in gcc cc; do sudo test ! -e "/usr/bin/${tool}" || sudo mv "/usr/bin/${tool}" "/usr/bin/${tool}.nook-disabled"; done' || \
        fail "could not disable the compiler for the DKMS refusal fixture"
    dkms_rc=0
    run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
         'linux-image-${refusal_target}' 'linux-headers-${refusal_target}'" \
        >"${artifacts}/failed-dkms.log" 2>&1 || dkms_rc=$?
    # shellcheck disable=SC2016  # expanded by the guest shell, not locally
    run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'for tool in gcc cc; do sudo test ! -e "/usr/bin/${tool}.nook-disabled" || sudo mv "/usr/bin/${tool}.nook-disabled" "/usr/bin/${tool}"; done' || true
    [[ ${dkms_rc} -ne 0 ]] || fail "a failed DKMS build was accepted"
    grep -q "Bad return status for module build" "${artifacts}/failed-dkms.log" || \
        fail "the DKMS refusal transaction did not fail for the module build"
    assert_no_reboot
    refusal_receipt="$(run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "sudo /usr/bin/python3 -I -c \"import json;d=json.load(open('/var/lib/vps-nook/amneziawg/receipt.json'));r=d['kernels'].get('${refusal_target}');print(r['phase'] if r else 'absent')\"")"
    case "${refusal_receipt}" in
        absent|built) ;;
        *) fail "refused DKMS target left a false ready receipt: ${refusal_receipt}" ;;
    esac
    echo 'refusal.failed_dkms=PASS' | tee -a "${predicates}"
    run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "sudo dpkg --remove --force-remove-reinstreq --force-depends \
         'linux-image-${refusal_target}' 'linux-headers-${refusal_target}'" \
        >"${artifacts}/failed-dkms-cleanup.log" 2>&1 || true
    repair_dpkg "${refusal_target}"

    # Refusal 2: the image is available but its matching headers are not installed.
    echo "[E2E] Refusal fixture: matching headers absent..."
    missing_rc=0
    run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
         'linux-image-${refusal_target}'" >"${artifacts}/missing-headers.log" 2>&1 || missing_rc=$?
    [[ ${missing_rc} -ne 0 ]] || fail "a target kernel without matching headers was accepted"
    grep -q "zz-vps-nook-awg" "${artifacts}/missing-headers.log" || \
        fail "the headers refusal transaction did not reach the AWG verification hook"
    grep -q "AWG refused" "${artifacts}/missing-headers.log" || \
        fail "the headers refusal was not attributed to the AWG hook"
    assert_no_reboot
    refusal_receipt="$(run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "sudo /usr/bin/python3 -I -c \"import json;d=json.load(open('/var/lib/vps-nook/amneziawg/receipt.json'));r=d['kernels'].get('${refusal_target}');print(r['phase'] if r else 'absent')\"")"
    case "${refusal_receipt}" in
        absent|built) ;;
        *) fail "refused headers target left a false ready receipt: ${refusal_receipt}" ;;
    esac
    echo 'refusal.missing_headers=PASS' | tee -a "${predicates}"
    run_remote "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "sudo dpkg --remove --force-remove-reinstreq --force-depends 'linux-image-${refusal_target}'" \
        >"${artifacts}/missing-headers-cleanup.log" 2>&1 || true
    repair_dpkg "${refusal_target}"
    verify_deployment "${admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
    echo 'refusal.gate=PASS' | tee -a "${predicates}"
fi

if [[ "${QEMU_HOLD_FOR_EXTERNAL_CLIENT:-0}" == 1 ]]; then
    : "${QEMU_READY_FILE:?QEMU_READY_FILE is required for external-client hold mode}"
    : "${QEMU_RELEASE_FILE:?QEMU_RELEASE_FILE is required for external-client hold mode}"
    ready_tmp="$(mktemp "${TMP_DIR}/ready.tmp.XXXXXX")"
    printf 'vps_fixture=ready\n' >"${ready_tmp}"
    chmod 0600 "${ready_tmp}"
    mv -f -- "${ready_tmp}" "${QEMU_READY_FILE}"
    echo "[E2E] disposable VPS fixture ready for external-client lifecycle"
    hold_deadline=$((SECONDS + ${QEMU_HOLD_TIMEOUT:-1800}))
    while [[ ! -e "${QEMU_RELEASE_FILE}" ]]; do
        kill -0 "${QEMU_PID}" >/dev/null 2>&1 || fail "VPS fixture VM exited while held"
        ((SECONDS < hold_deadline)) || fail "timed out waiting for external-client cleanup"
        sleep 2
    done
fi

echo "[E2E] PASS: repository installer E2E succeeded in qemu/KVM"
