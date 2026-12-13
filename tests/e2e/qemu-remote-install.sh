#!/usr/bin/env bash
# Remote-mode E2E of the playbook inside a plain qemu/KVM VM.
# The VM plays the role of a fresh VPS; this host plays the Ansible controller
# and deploys with the documented remote mode (inventory + group_vars + vault,
# ansible-playbook over SSH) - not with the public installer.
#
# Usage:
#   tests/e2e/qemu-remote-install.sh [--reboot-test] [--ssh-cutover-test]
#       [--ssh-rollback-test] [--ufw-backend-failure-test]
#
# Env:
#   QEMU_IMAGE          cloud image URL or local path (default Ubuntu 24.04)
#   INSTALL_REF         ignored (uses the working tree); kept for symmetry
#   E2E_SSH_PORT        hardened SSH port configured by the playbook (2222)
#   E2E_WG_PORT         WireGuard UDP port configured by the playbook (51820)
#   QEMU_SSH_PORT       host tcp -> guest:22   (2223)
#   QEMU_ADMIN_PORT     host tcp -> guest:<E2E_SSH_PORT> (2222)
#   QEMU_CLEANUP_PORT   second host tcp -> guest:<E2E_SSH_PORT> (2224)
#   QEMU_WG_PORT        host udp -> guest:<E2E_WG_PORT> (51822)
set -euo pipefail
umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${ROOT_DIR}"
E2E_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
# shellcheck source=tests/e2e/common.sh
source "${E2E_DIR}/common.sh"

NOOK_VPN_BACKEND="${NOOK_VPN_BACKEND:-wg}"
WG_AMNEZIA_ENABLED=false
case "${NOOK_VPN_BACKEND}" in
    wg) ;;
    awg) WG_AMNEZIA_ENABLED=true ;;
    *) fail "NOOK_VPN_BACKEND must be wg or awg" ;;
esac
export NOOK_VPN_BACKEND

DEFAULT_IMAGE="https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
QEMU_IMAGE="${QEMU_IMAGE:-${DEFAULT_IMAGE}}"
INSTALL_REF="${INSTALL_REF:-feat/public-installer-v1}"
E2E_SSH_PORT="${E2E_SSH_PORT:-2222}"
E2E_WG_PORT="${E2E_WG_PORT:-51820}"
QEMU_SSH_PORT="${QEMU_SSH_PORT:-2223}"
QEMU_ADMIN_PORT="${QEMU_ADMIN_PORT:-2222}"
QEMU_CLEANUP_PORT="${QEMU_CLEANUP_PORT:-2224}"
QEMU_WG_PORT="${QEMU_WG_PORT:-51822}"
QEMU_ROLLBACK_PROBE_PORT="${QEMU_ROLLBACK_PROBE_PORT:-2299}"

DO_REBOOT=false
DO_KERNEL_UPGRADE=false
DO_SSH_CUTOVER=false
DO_SSH_ROLLBACK=false
DO_UFW_BACKEND_FAILURE=false
for arg in "$@"; do
    case "${arg}" in
        --reboot-test) DO_REBOOT=true ;;
        --kernel-upgrade-test) DO_KERNEL_UPGRADE=true ;;
        --ssh-cutover-test) DO_SSH_CUTOVER=true ;;
        --ssh-rollback-test) DO_SSH_ROLLBACK=true ;;
        --ufw-backend-failure-test) DO_UFW_BACKEND_FAILURE=true ;;
        *) fail "Unknown argument: ${arg}" ;;
    esac
done

for tool in qemu-system-x86_64 qemu-img genisoimage curl ssh-keygen openssl ansible-playbook ansible-vault nc ss; do
    command -v "${tool}" >/dev/null || fail "required tool not found: ${tool}"
done

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ztvps-remote.XXXXXX")"
init_owned_qemu "${TMP_DIR}"
UFW_GUARD_PID=""
cleanup() {
    local cleanup_ok=true
    if [[ -n "${UFW_GUARD_PID}" ]] && kill -0 "${UFW_GUARD_PID}" >/dev/null 2>&1; then
        run_remote_authenticated "sysadmin@127.0.0.1" "${QEMU_CLEANUP_PORT}" \
            "${TMP_DIR}/id_ed25519" "${TMP_DIR}/known_hosts" \
            'sudo touch /var/tmp/task-5-ufw-release' >/dev/null 2>&1 || true
        for _ in {1..10}; do
            kill -0 "${UFW_GUARD_PID}" >/dev/null 2>&1 || break
            sleep 1
        done
        if kill -0 "${UFW_GUARD_PID}" >/dev/null 2>&1; then
            kill "${UFW_GUARD_PID}" >/dev/null 2>&1 || true
            cleanup_ok=false
        fi
        wait "${UFW_GUARD_PID}" >/dev/null 2>&1 || true
    fi
    local owner_args=("${TMP_DIR}")
    [[ "${cleanup_ok}" == true ]] || owner_args+=(--keep-state)
    cleanup_owned_qemu "${owner_args[@]}" || cleanup_ok=false
    if [[ "${cleanup_ok}" == "true" && ! -e "${TMP_DIR}" ]]; then
        echo "[CLEANUP] qemu=stopped temp_keys=removed known_hosts=removed state=removed cleanup=complete"
    else
        echo "[CLEANUP] cleanup=incomplete" >&2
        return 1
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Direct Bash invocations get the same isolation as the pytest adapter. Never
# write or delete operator inventory/vaults in the source checkout.
python3 - "${ROOT_DIR}" "${TMP_DIR}/controller" <<'PYSNAPSHOT'
from pathlib import Path
import sys
source, destination = map(Path, sys.argv[1:])
sys.path.insert(0, str(source))
from tests.support import snapshot
snapshot(source, destination)
PYSNAPSHOT
ROOT_DIR="${TMP_DIR}/controller"
cd "${ROOT_DIR}"

# --- test fixtures ----------------------------------------------------------
ssh-keygen -q -t ed25519 -N "" -f "${TMP_DIR}/id_ed25519" -C "e2e-ztvps-remote"
PUBKEY="$(cat "${TMP_DIR}/id_ed25519.pub")"
ADGUARD_PASS="$(openssl rand -hex 12)"
ADMIN_PASS="$(openssl rand -hex 12)"
WG_PASS="${NOOK_WG_PASSWORD:-Twelve\$COMPOSE_PROBE}"
ADMIN_HASH="$(openssl passwd -6 -stdin <<<"${ADMIN_PASS}")"
ADGUARD_HASH="$(python3 - <<PY
from passlib.hash import bcrypt
print(bcrypt.using(ident='2y', rounds=10).hash('${ADGUARD_PASS}'))
PY
)"

# --- guest image + seed (root SSH for the controller) -------------------------
# The controller needs passwordless root SSH, so the seed defines a root user
# explicitly instead of relying on the generated default user.
cat > "${TMP_DIR}/user-data" <<SEEDEOF
#cloud-config
disable_root: false
ssh_pwauth: false
users:
  - name: root
    ssh_authorized_keys:
      - ${PUBKEY}
    lock_passwd: true
SEEDEOF
boot_vm "${TMP_DIR}" "${QEMU_IMAGE}" 20 2048 2 ztvps-remote-e2e ztvps-remote "${TMP_DIR}/user-data" \
    "hostfwd=tcp:127.0.0.1:${QEMU_SSH_PORT}-:22" \
    "hostfwd=tcp:127.0.0.1:${QEMU_ADMIN_PORT}-:${E2E_SSH_PORT}" \
    "hostfwd=tcp:127.0.0.1:${QEMU_CLEANUP_PORT}-:${E2E_SSH_PORT}" \
    "hostfwd=udp:127.0.0.1:${QEMU_WG_PORT}-:${E2E_WG_PORT}"

echo "[E2E] Waiting for root SSH on guest:22 (host port ${QEMU_SSH_PORT})..."
require_ssh_ready "root@127.0.0.1" "${QEMU_SSH_PORT}" "${TMP_DIR}/id_ed25519" 60
touch "${TMP_DIR}/known_hosts"
chmod 0600 "${TMP_DIR}/known_hosts"
record_ssh_host_key "127.0.0.1" "${QEMU_SSH_PORT}" "${TMP_DIR}/known_hosts"
run_remote_authenticated "root@127.0.0.1" "${QEMU_SSH_PORT}" \
    "${TMP_DIR}/id_ed25519" "${TMP_DIR}/known_hosts" 'true'
E2E_KNOWN_HOSTS="${TMP_DIR}/known_hosts"
export E2E_KNOWN_HOSTS
require_wrong_host_key_rejected "root@127.0.0.1" "${QEMU_SSH_PORT}" \
    "${TMP_DIR}/id_ed25519"
require_wrong_scp_host_key_rejected "root@127.0.0.1" "${QEMU_SSH_PORT}" \
    "${TMP_DIR}/id_ed25519"
pass "pre-cutover authenticated root SSH"

# --- controller side: inventory + group_vars + vault --------------------------
# These paths are gitignored in the repo, exactly like a real remote deploy.
record_authenticated_guest_host_key() {
    local destination_host="$1" destination_port="$2"
    local destination guest_key
    destination="[${destination_host}]:${destination_port}"
    guest_key="$(run_remote_authenticated "root@127.0.0.1" "${QEMU_SSH_PORT}" \
        "${TMP_DIR}/id_ed25519" "${TMP_DIR}/known_hosts" \
        'cat /etc/ssh/ssh_host_ed25519_key.pub')"
    [[ "${guest_key}" == ssh-ed25519\ * && "${guest_key}" != *$'\n'* ]] || \
        fail "authenticated guest returned a malformed ED25519 host key"
    printf '%s %s\n' "${destination}" "${guest_key}" >>"${TMP_DIR}/known_hosts"
    chmod 0600 "${TMP_DIR}/known_hosts"
}

write_direct_inventory() {
    cat >"${ROOT_DIR}/inventory/hosts.yml" <<EOF
---
all:
  children:
    vps:
      hosts:
        vps01:
          ansible_host: 127.0.0.1
          ansible_port: ${QEMU_SSH_PORT}
          ansible_user: root
          ansible_ssh_private_key_file: ${TMP_DIR}/id_ed25519
          ansible_ssh_common_args: "-F none -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=${TMP_DIR}/known_hosts -o GlobalKnownHostsFile=/dev/null"
          ansible_python_interpreter: /usr/bin/python3
EOF
}

write_rollback_inventory() {
    cat >"${ROOT_DIR}/inventory/hosts.yml" <<EOF
---
all:
  children:
    vps:
      hosts:
        vps01:
          ansible_host: 192.0.2.1
          ansible_port: 22
          ansible_user: root
          ansible_ssh_private_key_file: ${TMP_DIR}/id_ed25519
          ansible_ssh_common_args: "-F none -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=${TMP_DIR}/known_hosts -o GlobalKnownHostsFile=/dev/null -o HostKeyAlias='[127.0.0.1]:${QEMU_SSH_PORT}' -o ProxyCommand='nc 127.0.0.1 ${QEMU_SSH_PORT}'"
          ansible_python_interpreter: /usr/bin/python3
EOF
}
write_direct_inventory
write_group_vars() {
    local configured_ssh_port="$1"
    cat >"${ROOT_DIR}/group_vars/all/vars.yml" <<EOF
---
# Network
wg_traffic_mode: "${NOOK_WG_TRAFFIC_MODE:-services}"
wg_amnezia_enabled: ${WG_AMNEZIA_ENABLED}
ssh_port: ${configured_ssh_port}
vps_hardening_controller_ssh_port: ${QEMU_ADMIN_PORT}
wg_port: ${E2E_WG_PORT}
wg_container_port: ${E2E_WG_PORT}
wg_vpn_subnet: "10.8.0.0/24"
wg_server_ip: "10.8.0.1"
wg_client_dns: "10.66.0.2"

# wg-easy initial setup (INIT_*)
wg_easy_admin_user: "admin"
admin_password_hash: "{{ vault_admin_password_hash }}"
wg_easy_bootstrap_secret: "{{ vault_wg_easy_bootstrap_secret }}"
wg_public_host: "127.0.0.1"
wg_allowed_ips:
  - "10.8.0.0/24"
  - "10.66.0.2/32"
  - "10.66.0.3/32"

# Docker network
docker_network_subnet: "10.66.0.0/24"
adguard_container_ip: "10.66.0.2"
caddy_container_ip: "10.66.0.3"
wg_easy_container_ip: "10.66.0.4"

# Internal domains and UI ports
internal_domain_suffix: "${INTERNAL_DOMAIN_SUFFIX:-internal}"
wg_internal_domain: "${WG_INTERNAL_DOMAIN:-wg.internal}"
adguard_internal_domain: "${ADGUARD_INTERNAL_DOMAIN:-adguard.internal}"
wg_easy_bootstrap_ui_port: 51821
adguard_bootstrap_ui_port: 3000

# Remote host paths
project_root: "/opt/vps-nook"

# Admin user
admin_user: "sysadmin"
admin_shell: "/bin/bash"
ssh_service_name: "ssh"
ssh_allow_tcp_forwarding: "yes"
EOF
}
write_group_vars "${E2E_SSH_PORT}"
cat >"${ROOT_DIR}/group_vars/all/vault_ssh.yml" <<EOF
---
vault_admin_ssh_pubkey: "${PUBKEY}"
EOF
cat >"${ROOT_DIR}/group_vars/all/vault_services.yml" <<EOF
---
vault_admin_password_hash: "${ADMIN_HASH}"
vault_adguard_password_hash: "${ADGUARD_HASH}"
vault_wg_easy_bootstrap_secret: "${WG_PASS}"
EOF
echo 'test-vault-password' >"${TMP_DIR}/vault_pass"
chmod 0600 "${TMP_DIR}/vault_pass"
ansible-vault encrypt --vault-password-file "${TMP_DIR}/vault_pass" \
    "${ROOT_DIR}/group_vars/all/vault_ssh.yml" \
    "${ROOT_DIR}/group_vars/all/vault_services.yml"

echo "[E2E] Installing controller collections from requirements.yml..."
ansible-galaxy collection install -r "${ROOT_DIR}/requirements.yml" >/dev/null

# Sanitized failure retention: hosted runs otherwise lose the only diagnostic
# with the private scratch root. Only fixed error markers and the recap are
# copied, and anything that looks like a credential is dropped.
retain_failure_tail() {
    local log="$1" destination="${E2E_ARTIFACT_DIR:-}" filtered
    [[ -n ${destination} && -f ${log} ]] || return 0
    install -d -m 0700 "${destination}"
    filtered="$(grep -aE '^(TASK \[|PLAY RECAP|fatal:|failed=|changed=|ok=|unreachable=|localhost +:|ERROR!|\[ERROR\]|\[WARN\]|\[FAIL\]|E: |Err:|error:|Installing |Downloading |Cannot |Could not |Timeout|timeout|AWG refused|infeasible|Feasibility|feasibility)' "${log}" 2>/dev/null |
        grep -aviE 'password|secret|token|vault_[a-z]|private_key' | tail -60 || true)"
    # The module reports its refusal on stderr, which can carry a line prefix.
    refused="$(grep -a 'AWG refused' "${log}" 2>/dev/null |
        grep -aviE 'password|secret|token|vault_[a-z]|private_key' | tail -5 || true)"
    if [[ -n ${refused} ]]; then
        filtered="${filtered}${filtered:+$'\n'}${refused}"
    fi
    printf '%s\n' "${filtered}" >"${destination}/failure-tail.log"
}

run_playbook() {
    local output_file="$1"
    local playbook="$2"
    shift 2
    ANSIBLE_HOST_KEY_CHECKING=True \
        ansible-playbook -i "${ROOT_DIR}/inventory/hosts.yml" \
        --vault-password-file "${TMP_DIR}/vault_pass" "${playbook}" \
        "$@" >"${output_file}" 2>&1
}

run_successful_cutover() {
    local playbook_log="${TMP_DIR}/cutover-ansible.log"
    write_direct_inventory
    write_group_vars "${E2E_SSH_PORT}"
    record_authenticated_guest_host_key "127.0.0.1" "${QEMU_ADMIN_PORT}"
    record_authenticated_guest_host_key "127.0.0.1" "${QEMU_CLEANUP_PORT}"
    echo "[E2E] Running SSH/UFW hardening cutover..."
    if ! run_playbook "${playbook_log}" "${TMP_DIR}/hardening.yml" \
        --tags packages,user,ufw,ssh; then
        sed -n '/SSH | Verify | Wait for sshd on new port/,/SSH | Rescue | Restore previous/p' \
            "${playbook_log}" >&2
        fail "SSH/UFW hardening cutover failed"
    fi
    local sshd_effective
    sshd_effective="$(run_remote_authenticated "sysadmin@127.0.0.1" \
        "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" "${TMP_DIR}/known_hosts" \
        'sudo sshd -T')"
    grep -qx "port ${E2E_SSH_PORT}" <<<"${sshd_effective}" || \
        fail "sshd -T did not report the hardened port"
    pass "BatchMode admin-key login and sudo sshd -T on hardened port"
    require_authenticated_ssh_closed "root@127.0.0.1" "${QEMU_SSH_PORT}" \
        "${TMP_DIR}/id_ed25519" "${TMP_DIR}/known_hosts"
    pass "old SSH port closed after successful cutover"
}

run_rollback_probe() {
    echo "[E2E] Running authenticated SSH rollback probe..."
    local playbook_log="${TMP_DIR}/rollback-ansible.log"
    local control_socket="${TMP_DIR}/rollback-control"
    local before_hash after_hash session_output
    if ss -ltn "sport = :${QEMU_ROLLBACK_PROBE_PORT}" | tail -n +2 | grep -q .; then
        fail "rollback probe port ${QEMU_ROLLBACK_PROBE_PORT} is already in use"
    fi
    write_rollback_inventory
    write_group_vars "${QEMU_ROLLBACK_PROBE_PORT}"
    before_hash="$(run_remote_authenticated "root@127.0.0.1" "${QEMU_SSH_PORT}" \
        "${TMP_DIR}/id_ed25519" "${TMP_DIR}/known_hosts" \
        'sha256sum /etc/ssh/sshd_config | cut -d" " -f1')"
    open_authenticated_ssh_control "root@127.0.0.1" "${QEMU_SSH_PORT}" \
        "${TMP_DIR}/id_ed25519" "${TMP_DIR}/known_hosts" "${control_socket}"
    if run_playbook "${playbook_log}" "${TMP_DIR}/hardening.yml" \
        --tags packages,user,ufw,ssh; then
        fail "injected unreachable SSH cutover unexpectedly succeeded"
    fi
    if ! grep -q 'SSH | Rescue | Report failed cutover' \
        "${playbook_log}"; then
        sed -n '/SSH | Verify | Wait for sshd on new port/,$p' "${playbook_log}" >&2
        run_remote_over_control "root@127.0.0.1" "${QEMU_SSH_PORT}" \
            "${TMP_DIR}/id_ed25519" "${TMP_DIR}/known_hosts" "${control_socket}" \
            'sudo /usr/sbin/sshd -t -f /etc/ssh/sshd_config 2>&1; sudo systemctl status ssh --no-pager -l 2>&1 | tail -12' \
            >&2 || true
        fail "play failed before the intended SSH rollback"
    fi
    session_output="$(run_remote_over_control "root@127.0.0.1" "${QEMU_SSH_PORT}" \
        "${TMP_DIR}/id_ed25519" "${TMP_DIR}/known_hosts" "${control_socket}" \
        'printf rollback-session-ok')"
    [[ "${session_output}" == "rollback-session-ok" ]] || \
        fail "pre-cutover authenticated SSH session was unusable after rollback"
    close_authenticated_ssh_control "root@127.0.0.1" "${QEMU_SSH_PORT}" \
        "${TMP_DIR}/id_ed25519" "${TMP_DIR}/known_hosts" "${control_socket}"
    run_remote_authenticated "root@127.0.0.1" "${QEMU_SSH_PORT}" \
        "${TMP_DIR}/id_ed25519" "${TMP_DIR}/known_hosts" 'true'
    after_hash="$(run_remote_authenticated "root@127.0.0.1" "${QEMU_SSH_PORT}" \
        "${TMP_DIR}/id_ed25519" "${TMP_DIR}/known_hosts" \
        'sha256sum /etc/ssh/sshd_config | cut -d" " -f1')"
    [[ "${after_hash}" == "${before_hash}" ]] || \
        fail "rollback did not restore the original sshd_config"
    pass "authenticated old SSH session and fresh login survived rollback"
}

write_cleanup_inventory() {
    cat >"${ROOT_DIR}/inventory/hosts.yml" <<EOF
---
all:
  children:
    vps:
      hosts:
        vps01:
          ansible_host: 127.0.0.1
          ansible_port: ${QEMU_CLEANUP_PORT}
          ansible_user: sysadmin
          ansible_ssh_private_key_file: ${TMP_DIR}/id_ed25519
          ansible_ssh_common_args: "-F none -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=${TMP_DIR}/known_hosts -o GlobalKnownHostsFile=/dev/null"
          ansible_python_interpreter: /usr/bin/python3
EOF
}

write_admin_inventory() {
    cat >"${ROOT_DIR}/inventory/hosts.yml" <<EOF
---
all:
  children:
    vps:
      hosts:
        vps01:
          ansible_host: 127.0.0.1
          ansible_port: ${QEMU_ADMIN_PORT}
          ansible_user: sysadmin
          ansible_ssh_private_key_file: ${TMP_DIR}/id_ed25519
          ansible_ssh_common_args: "-F none -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=${TMP_DIR}/known_hosts -o GlobalKnownHostsFile=/dev/null"
          ansible_python_interpreter: /usr/bin/python3
EOF
}

run_tagged_cleanup() {
    local output_file="$1"
    ANSIBLE_HOST_KEY_CHECKING=True \
        ansible-playbook -i "${ROOT_DIR}/inventory/hosts.yml" \
        --vault-password-file "${TMP_DIR}/vault_pass" \
        "${TMP_DIR}/ssh-cleanup.yml" --tags ssh_ufw_cleanup -v \
        >"${output_file}" 2>&1
}

run_ufw_backend_probes() {
    echo "[E2E] Exercising UFW backend failure..."
    local absent_log="${TMP_DIR}/ufw-absent.log"
    local failure_log="${TMP_DIR}/ufw-failure.log"
    local ready=false
    write_cleanup_inventory
    cat >"${TMP_DIR}/ssh-cleanup.yml" <<EOF
---
- name: Test the real SSH UFW cleanup task
  hosts: vps
  gather_facts: false
  become: true
  vars_files:
    - ${ROOT_DIR}/group_vars/all/vars.yml
    - ${ROOT_DIR}/group_vars/all/vault_ssh.yml
    - ${ROOT_DIR}/group_vars/all/vault_services.yml
  tasks:
    - name: Include the production SSH tasks
      include_tasks: ${ROOT_DIR}/roles/vps_hardening/tasks/ssh.yml
      tags: [always]
EOF
    if run_remote_authenticated "sysadmin@127.0.0.1" "${QEMU_CLEANUP_PORT}" \
        "${TMP_DIR}/id_ed25519" "${TMP_DIR}/known_hosts" \
        "sudo ufw status | grep -Eq '^${QEMU_CLEANUP_PORT}/tcp[[:space:]]'"; then
        fail "cleanup probe rule was not absent before the tagged play"
    fi
    if ! run_tagged_cleanup "${absent_log}"; then
        sed -n '/SSH | Cleanup/,$p' "${absent_log}" >&2
        fail "deleting an absent UFW rule failed"
    fi
    grep -q 'SSH | Cleanup | Remove temporary old-port UFW allow after cutover' \
        "${absent_log}" || fail "dedicated cleanup tag did not execute the production task"
    grep -Eq 'changed=0[[:space:]]+unreachable=0[[:space:]]+failed=0' \
        "${absent_log}" || fail "absent UFW rule was not unchanged rc0"
    pass "absent old-port UFW rule returned rc=0 changed=0"

    run_remote_authenticated "sysadmin@127.0.0.1" "${QEMU_CLEANUP_PORT}" \
        "${TMP_DIR}/id_ed25519" "${TMP_DIR}/known_hosts" 'sudo bash -s' <<'GUARD' &
set -euo pipefail
backup="$(mktemp /var/tmp/task-5-ufw.XXXXXX)"
restore_ufw() {
    cp -a "${backup}" /usr/sbin/ufw
    rm -f "${backup}" /var/tmp/task-5-ufw-ready /var/tmp/task-5-ufw-release
}
trap restore_ufw EXIT HUP INT TERM
cp -a /usr/sbin/ufw "${backup}"
printf '%s\n' '#!/bin/sh' 'echo "injected UFW backend failure" >&2' 'exit 1' >/usr/sbin/ufw
chmod 0755 /usr/sbin/ufw
touch /var/tmp/task-5-ufw-ready
while [[ ! -e /var/tmp/task-5-ufw-release ]]; do sleep 1; done
GUARD
    UFW_GUARD_PID="$!"
    for _ in {1..30}; do
        if run_remote_authenticated "sysadmin@127.0.0.1" "${QEMU_CLEANUP_PORT}" \
            "${TMP_DIR}/id_ed25519" "${TMP_DIR}/known_hosts" \
            'sudo test -e /var/tmp/task-5-ufw-ready'; then
            ready=true
            break
        fi
        sleep 1
    done
    [[ "${ready}" == "true" ]] || fail "UFW failure stub did not become ready"
    if run_tagged_cleanup "${failure_log}"; then
        fail "injected UFW backend failure was suppressed"
    fi
    grep -q 'injected UFW backend failure' "${failure_log}" || \
        fail "tagged play failed without surfacing the injected backend error"
    run_remote_authenticated "sysadmin@127.0.0.1" "${QEMU_CLEANUP_PORT}" \
        "${TMP_DIR}/id_ed25519" "${TMP_DIR}/known_hosts" \
        'sudo touch /var/tmp/task-5-ufw-release'
    wait "${UFW_GUARD_PID}"
    UFW_GUARD_PID=""
    run_remote_authenticated "sysadmin@127.0.0.1" "${QEMU_CLEANUP_PORT}" \
        "${TMP_DIR}/id_ed25519" "${TMP_DIR}/known_hosts" \
        'sudo ufw version >/dev/null'
    pass "injected UFW backend failure returned nonzero and trap restored ufw"
}

cat >"${TMP_DIR}/hardening.yml" <<EOF
---
- name: Exercise SSH and UFW hardening
  hosts: vps
  gather_facts: true
  become: true
  vars_files:
    - ${ROOT_DIR}/group_vars/all/vars.yml
    - ${ROOT_DIR}/group_vars/all/vault_ssh.yml
    - ${ROOT_DIR}/group_vars/all/vault_services.yml
  roles:
    - role: ${ROOT_DIR}/roles/vps_hardening
EOF

if [[ "${DO_SSH_ROLLBACK}" == "true" ]]; then
    run_rollback_probe
    if [[ "${DO_UFW_BACKEND_FAILURE}" == "true" ]]; then
        rollback_boot_id="$(run_remote_authenticated "root@127.0.0.1" \
            "${QEMU_SSH_PORT}" "${TMP_DIR}/id_ed25519" \
            "${TMP_DIR}/known_hosts" 'cat /proc/sys/kernel/random/boot_id')"
        run_remote_authenticated "root@127.0.0.1" "${QEMU_SSH_PORT}" \
            "${TMP_DIR}/id_ed25519" "${TMP_DIR}/known_hosts" \
            'systemctl reboot' >/dev/null 2>&1 || true
        require_rebooted "root@127.0.0.1" "${QEMU_SSH_PORT}" \
            "${TMP_DIR}/id_ed25519" "${rollback_boot_id}" 60
        pass "rollback state rebooted with original authenticated SSH reachable"
    fi
    write_direct_inventory
    write_group_vars "${E2E_SSH_PORT}"
fi

if [[ "${DO_SSH_CUTOVER}" == "true" || "${DO_UFW_BACKEND_FAILURE}" == "true" ]]; then
    run_successful_cutover
elif [[ "${DO_SSH_ROLLBACK}" != "true" ]]; then
    record_authenticated_guest_host_key "127.0.0.1" "${QEMU_ADMIN_PORT}"
    record_authenticated_guest_host_key "127.0.0.1" "${QEMU_CLEANUP_PORT}"
    echo "[E2E] Running the complete playbook in remote mode..."
    if ! run_playbook "${TMP_DIR}/full-ansible.log" "${ROOT_DIR}/site.yml"; then
        retain_failure_tail "${TMP_DIR}/full-ansible.log"
        tail -n 80 "${TMP_DIR}/full-ansible.log" >&2
        fail "remote-mode playbook failed"
    fi
fi

if [[ "${DO_SSH_CUTOVER}" == "true" ]]; then
    echo "[E2E] Running full playbook after SSH cutover..."
    write_cleanup_inventory
    if ! run_playbook "${TMP_DIR}/full-after-cutover.log" "${ROOT_DIR}/site.yml"; then
        retain_failure_tail "${TMP_DIR}/full-after-cutover.log"
        tail -n 80 "${TMP_DIR}/full-after-cutover.log" >&2
        fail "remote-mode playbook failed after authenticated SSH cutover"
    fi
fi

if [[ "${DO_UFW_BACKEND_FAILURE}" == "true" ]]; then
    run_ufw_backend_probes
fi

if [[ ( "${DO_SSH_ROLLBACK}" != "true" || "${DO_SSH_CUTOVER}" == "true" ) && "${DO_UFW_BACKEND_FAILURE}" != "true" ]]; then
    echo "[E2E] Verifying the deployed stack on the hardened SSH port ${QEMU_ADMIN_PORT}"
    require_wrong_host_key_rejected "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" \
        "${TMP_DIR}/id_ed25519"
    export E2E_SSH_PORT E2E_WG_PORT
    verify_deployment "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
fi

if [[ "${DO_REBOOT}" == "true" ]]; then
    echo "[E2E] Rebooting the VM and re-verifying..."
    boot_id_before="$(run_remote "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" \
        "${TMP_DIR}/id_ed25519" 'cat /proc/sys/kernel/random/boot_id')"
    run_remote "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'sudo systemctl reboot' || true
    require_rebooted "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" \
        "${TMP_DIR}/id_ed25519" "${boot_id_before}" 60
    sleep 20
    verify_deployment "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"
    echo "[E2E] Reboot survival verified"
fi

if [[ "${NOOK_VPN_BACKEND}" == awg ]]; then
    run_remote_stdin "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'sudo bash -s -- awg' < "${ROOT_DIR}/tests/e2e/prepare-vpn-client.sh"
    {
        printf 'set -euo pipefail\numask 077\n'
        printf 'export WG_PASSWORD=%q WG_PORT=%q WG_TRAFFIC_MODE=%q NOOK_VPN_BACKEND=awg ROOT_CA=%q\n' \
            "${WG_PASS}" "${E2E_WG_PORT}" "${NOOK_WG_TRAFFIC_MODE:-services}" \
            /opt/vps-nook/volumes/caddy/data/caddy/pki/authorities/local/root.crt
        cat "${ROOT_DIR}/tests/e2e/client-in-guest.sh"
    } | run_remote_stdin "sysadmin@127.0.0.1" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" 'sudo bash -s'
fi

if [[ "${DO_KERNEL_UPGRADE}" == "true" ]]; then
    echo "[E2E] Qualifying a forward kernel update through the controller..."
    controller_admin="sysadmin@127.0.0.1"
    kernel_artifacts="${E2E_ARTIFACT_DIR:-${TMP_DIR}}"
    install -d -m 0700 "${kernel_artifacts}"
    kernel_predicates="${kernel_artifacts}/controller-kernel-predicates.log"
    : >"${kernel_predicates}"
    kernel_before="$(run_remote "${controller_admin}" "${QEMU_ADMIN_PORT}" \
        "${TMP_DIR}/id_ed25519" 'uname -r')"
    sshd_before="$(run_remote "${controller_admin}" "${QEMU_ADMIN_PORT}" \
        "${TMP_DIR}/id_ed25519" 'sudo sha256sum /etc/ssh/sshd_config' | awk '{print $1}')"
    echo "controller.kernel_before=${kernel_before}" | tee -a "${kernel_predicates}"

    run_remote "${controller_admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'sudo apt-get update -qq' >"${kernel_artifacts}/controller-apt-update.log" 2>&1 || \
        fail "controller kernel upgrade could not refresh the archive index"
    run_remote_stdin "${controller_admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" 'sudo bash -s' \
        >"${kernel_artifacts}/controller-available.txt" <<'REMOTE'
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
    kernel_decision="$(python3 - "${ROOT_DIR}" "${QEMU_USER}" "${kernel_before}" \
        "${kernel_artifacts}/controller-available.txt" <<'PY'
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
    kernel_outcome="$(printf '%s\n' "${kernel_decision}" | sed -n 's/^outcome=//p')"
    kernel_target="$(printf '%s\n' "${kernel_decision}" | sed -n 's/^target=//p')"
    [[ "${kernel_outcome}" == "TARGET" ]] || \
        fail "controller kernel upgrade needs an available target, got ${kernel_outcome}"
    echo "controller.kernel_target=${kernel_target}" | tee -a "${kernel_predicates}"

    run_remote "${controller_admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
         'linux-image-${kernel_target}' 'linux-headers-${kernel_target}'" \
        >"${kernel_artifacts}/controller-install.log" 2>&1 || \
        fail "controller kernel package transaction failed"
    run_remote "${controller_admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        "sudo /usr/bin/python3 /usr/local/lib/vps-nook/awg_module.py verify-update --kernel '${kernel_target}'" \
        >"${kernel_artifacts}/controller-verify-update.log" 2>&1 || \
        fail "controller kernel receipt is not installed before reboot"
    awk -F', ' -v target="${kernel_target}" -v pinned="amneziawg/3.0.20260805+nook." \
        'index($1, pinned) == 1 && $2 == target && /: installed$/ { found = 1 } END { exit found ? 0 : 1 }' \
        <(run_remote "${controller_admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" 'sudo dkms status') || \
        fail "controller kernel upgrade did not install the pinned DKMS module"

    echo "[E2E] Rebooting the controller-managed guest onto ${kernel_target}..."
    boot_id_before_upgrade="$(run_remote "${controller_admin}" "${QEMU_ADMIN_PORT}" \
        "${TMP_DIR}/id_ed25519" 'cat /proc/sys/kernel/random/boot_id')" || \
        fail "could not read the boot identity before the kernel reboot"
    run_remote "${controller_admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519" \
        'sudo systemctl reboot' || true
    require_rebooted "${controller_admin}" "${QEMU_ADMIN_PORT}" \
        "${TMP_DIR}/id_ed25519" "${boot_id_before_upgrade}" 60
    # A changed boot id does not mean sshd already accepts new connections.
    require_ssh_ready "${controller_admin}" "${QEMU_ADMIN_PORT}" \
        "${TMP_DIR}/id_ed25519" 60 || fail "guest SSH did not become ready after the kernel reboot"
    controller_booted="$(run_remote "${controller_admin}" "${QEMU_ADMIN_PORT}" \
        "${TMP_DIR}/id_ed25519" 'uname -r')" || \
        fail "could not read the running kernel after the reboot"
    [[ "${controller_booted}" == "${kernel_target}" ]] || \
        fail "controller guest booted ${controller_booted}, expected ${kernel_target}"
    controller_module="$(run_remote "${controller_admin}" "${QEMU_ADMIN_PORT}" \
        "${TMP_DIR}/id_ed25519" 'cat /sys/module/amneziawg/version')" || \
        fail "could not read the loaded AWG module after the reboot"
    [[ "${controller_module}" == "3.0.20260805" ]] || \
        fail "controller guest loaded an unexpected AWG module: ${controller_module}"
    probe_ready=false
    for _ in {1..36}; do
        if { printf '%s\n' 'set -euo pipefail'
             declare -f await_container_health
             cat <<GUEST
for cmd in docker curl jq; do
    command -v "\$cmd" >/dev/null || { echo "Missing readiness tool: \$cmd" >&2; exit 1; }
done
until docker exec wg-easy $(vpn_executable) show wg0 >/dev/null 2>&1; do sleep 2; done
await_container_health true
GUEST
           } | run_remote_stdin "${controller_admin}" "${QEMU_ADMIN_PORT}" \
               "${TMP_DIR}/id_ed25519" 'sudo -n timeout --kill-after=5s 180s bash -se'; then
            probe_ready=true
            break
        fi
        sleep 5
    done
    [[ ${probe_ready} == true ]] || \
        fail "post-reboot AWG interface or container readiness probe failed"
    controller_sshd="$(run_remote "${controller_admin}" "${QEMU_ADMIN_PORT}" \
        "${TMP_DIR}/id_ed25519" 'sudo sha256sum /etc/ssh/sshd_config' | awk '{print $1}')" || \
        fail "could not read the administrator SSH configuration after the reboot"
    [[ "${controller_sshd}" == "${sshd_before}" ]] || \
        fail "controller administrator SSH identity changed across the kernel update"
    verify_deployment "${controller_admin}" "${QEMU_ADMIN_PORT}" "${TMP_DIR}/id_ed25519"

    # The first controller pass after the update may stamp the receipt; the
    # second pass must report no changes at all.
    controller_play_log() {
        local log="$1"
        grep -E '^(TASK|PLAY RECAP|fatal|failed=|changed=|ok=|unreachable=)|^localhost ' "${log}" |
            tail -40 >"${kernel_artifacts}/controller-play-tail.log"
        tail -40 "${log}" >&2
    }
    # The earlier full playbook already cut SSH over to the hardened port, so the
    # controller passes run against the administrator endpoint. The cleanup port
    # would make the role add and remove a temporary UFW rule on every pass.
    write_admin_inventory
    echo "[E2E] Running the first controller pass after the update..."
    if ! run_playbook "${kernel_artifacts}/${TMP_DIR}/controller-after-upgrade-1.log" "${ROOT_DIR}/site.yml"; then
        controller_play_log "${kernel_artifacts}/${TMP_DIR}/controller-after-upgrade-1.log"
        fail "first controller pass after the kernel update failed"
    fi
    grep -Eq '^vps01 +: ok=[0-9]+ +changed=[0-9]+ +unreachable=0 +failed=0' \
        "${kernel_artifacts}/${TMP_DIR}/controller-after-upgrade-1.log" || \
        fail "first controller pass recap is not clean"
    echo "[E2E] Running the no-change controller rerun..."
    if ! run_playbook "${kernel_artifacts}/${TMP_DIR}/controller-after-upgrade-2.log" "${ROOT_DIR}/site.yml"; then
        controller_play_log "${kernel_artifacts}/${TMP_DIR}/controller-after-upgrade-2.log"
        fail "no-change controller rerun failed"
    fi
    grep -Eq '^vps01 +: ok=[0-9]+ +changed=0 +unreachable=0 +failed=0' \
        "${kernel_artifacts}/${TMP_DIR}/controller-after-upgrade-2.log" || \
        fail "controller rerun after the kernel update was not a no-change run"
    echo 'controller.kernel_update=PASS' | tee -a "${kernel_predicates}"
    echo 'controller.no_change_rerun=PASS' | tee -a "${kernel_predicates}"
fi

echo "[E2E] PASS: remote-mode E2E succeeded in qemu/KVM"
