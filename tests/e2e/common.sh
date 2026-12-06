#!/usr/bin/env bash
# Shared helpers for tests/e2e/*.sh
set -euo pipefail

# Internal domain names, overridable via the environment for deployments that
# use a custom internal_domain_suffix.
WG_INTERNAL_DOMAIN="${WG_INTERNAL_DOMAIN:-wg.internal}"
ADGUARD_INTERNAL_DOMAIN="${ADGUARD_INTERNAL_DOMAIN:-adguard.internal}"

fail() {
    echo "[FAIL] $*" >&2
    # Keep a sanitized failure signature for hosted runs whose private log is
    # removed; the artifact directory is optional and never created here.
    if [[ -n ${E2E_ARTIFACT_DIR:-} && -d ${E2E_ARTIFACT_DIR} ]]; then
        printf '[FAIL] %s\n' "$*" >>"${E2E_ARTIFACT_DIR}/failure.log" 2>/dev/null || true
    fi
    exit 1
}

pass() {
    echo "[PASS] $*"
}

vpn_executable() {
    case "${NOOK_VPN_BACKEND:-wg}" in
        wg) printf 'wg\n' ;;
        awg) printf 'awg\n' ;;
        *) fail "NOOK_VPN_BACKEND must be wg or awg" ;;
    esac
}

# Docker flushes headers before registration, but encodes replayed events only
# after SubscribeToEvents. A replayed container event is the subscription barrier;
# it is not readiness evidence. This fixture has already started/stopped containers.
await_container_health() (
    local event_pid event_fd line
    coproc HEALTH_EVENTS {
        curl -fsSN --max-time 180 --include --unix-socket /var/run/docker.sock \
            'http://localhost/events?since=0&filters=%7B%22type%22:%5B%22container%22%5D%7D'
    }
    event_pid="${HEALTH_EVENTS_PID}"
    event_fd="${HEALTH_EVENTS[0]}"
    trap 'kill "${event_pid}" 2>/dev/null || :; wait "${event_pid}" 2>/dev/null || :' EXIT
    IFS= read -r -t 10 -u "${event_fd}" line
    [[ "${line}" == HTTP/*' 200 '* ]] || exit 1
    while IFS= read -r -t 10 -u "${event_fd}" line; do
        [[ "${line}" != $'\r' ]] || break
    done
    [[ "${line}" == $'\r' ]] || exit 1
    IFS= read -r -t 10 -u "${event_fd}" line || exit 1
    jq -e '.Type == "container"' <<<"${line}" >/dev/null || exit 1
    "$@" >/dev/null || exit
    while true; do
        if docker inspect wg-easy adguard caddy | jq -e '
            length == 3 and all(.[];
                .State.Running == true and
                ((.Name == "/wg-easy" and (.State.Health == null or .State.Health.Status == "healthy"))
                 or (.Name != "/wg-easy" and .State.Health.Status == "healthy")))
        ' >/dev/null; then
            exit 0
        fi
        IFS= read -r -t 180 -u "${event_fd}" line || exit 1
        jq -e '.Type == "container" or .Action == "health_status: healthy"' <<<"${line}" >/dev/null || exit 1
    done
)

validate_recent_matching_handshake_epochs() {
    local now="$1" client_epoch="$2" server_epoch="$3"

    [[ "${now}" =~ ^[1-9][0-9]*$ \
        && "${client_epoch}" =~ ^[1-9][0-9]*$ \
        && "${server_epoch}" =~ ^[1-9][0-9]*$ ]] || return 1
    ((client_epoch <= now && server_epoch <= now)) || return 1
    ((now - client_epoch < 180 && now - server_epoch < 180)) || return 1
    [[ "${client_epoch}" == "${server_epoch}" ]]
}

validate_restored_handshake_epochs() {
    local now="$1" boundary="$2" pre_client="$3" pre_server="$4"
    local client_epoch="$5" server_epoch="$6"

    [[ "${boundary}" =~ ^[1-9][0-9]*$ \
        && "${pre_client}" =~ ^[1-9][0-9]*$ \
        && "${pre_server}" =~ ^[1-9][0-9]*$ ]] || return 1
    validate_recent_matching_handshake_epochs \
        "${now}" "${client_epoch}" "${server_epoch}" || return 1
    ((client_epoch > pre_client && server_epoch > pre_server)) || return 1
    ((client_epoch >= boundary && server_epoch >= boundary))
}

run_remote() {
    local target="$1"; shift
    local port="$1"; shift
    local key="$1"; shift
    if [[ -n "${E2E_KNOWN_HOSTS:-}" ]]; then
        run_remote_authenticated "${target}" "${port}" "${key}" \
            "${E2E_KNOWN_HOSTS}" "$@"
        return
    fi
    ssh -p "${port}" -i "${key}" \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o ConnectTimeout=10 -o BatchMode=yes \
        "${target}" "$@"
}

run_remote_stdin() {
    local target="$1"; shift
    local port="$1"; shift
    local key="$1"; shift
    if [[ -n "${E2E_KNOWN_HOSTS:-}" ]]; then
        run_remote_authenticated "${target}" "${port}" "${key}" \
            "${E2E_KNOWN_HOSTS}" "$@"
        return
    fi
    ssh -p "${port}" -i "${key}" \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o ConnectTimeout=10 -o BatchMode=yes \
        "${target}" "$@"
}

record_ssh_host_key() {
    local host="$1" port="$2" known_hosts="$3"
    local scan_file
    scan_file="$(mktemp "${known_hosts}.scan.XXXXXX")"
    chmod 0600 "${scan_file}"
    if ! ssh-keyscan -T 5 -p "${port}" -t ed25519 "${host}" \
        >"${scan_file}" 2>/dev/null; then
        rm -f "${scan_file}"
        fail "could not record SSH host key for ${host}:${port}"
    fi
    if [[ "$(sed '/^[[:space:]]*#/d;/^[[:space:]]*$/d' "${scan_file}" | wc -l)" -ne 1 ]]; then
        rm -f "${scan_file}"
        fail "expected exactly one ED25519 host key for ${host}:${port}"
    fi
    cat "${scan_file}" >>"${known_hosts}"
    rm -f "${scan_file}"
    chmod 0600 "${known_hosts}"
}

# Authenticated SSH used by cutover/rollback probes. Keep this option vector in
# lock-step with the production verification contract.
run_remote_authenticated() {
    local target="$1" port="$2" key="$3" known_hosts="$4"
    shift 4
    ssh -F none -i "${key}" -p "${port}" \
        -o BatchMode=yes -o IdentitiesOnly=yes \
        -o StrictHostKeyChecking=yes \
        -o UserKnownHostsFile="${known_hosts}" \
        -o GlobalKnownHostsFile=/dev/null \
        "${target}" "$@"
}

copy_remote_authenticated() {
    local host="$1" port="$2" key="$3" known_hosts="$4" source="$5" destination="$6"
    scp -F none -i "${key}" -P "${port}" \
        -o BatchMode=yes -o IdentitiesOnly=yes \
        -o StrictHostKeyChecking=yes \
        -o UserKnownHostsFile="${known_hosts}" \
        -o GlobalKnownHostsFile=/dev/null \
        "${source}" "${host}:${destination}"
}

require_wrong_host_key_rejected() {
    local target="$1" port="$2" key="$3"
    local probe_dir bad_hosts host
    probe_dir="$(mktemp -d "${TMPDIR:-/tmp}/ztvps-hostkey.XXXXXX")"
    bad_hosts="${probe_dir}/known_hosts"
    host="${target#*@}"
    ssh-keygen -q -t ed25519 -N '' -f "${probe_dir}/host" -C host-key-negative
    printf '[%s]:%s %s\n' "${host}" "${port}" \
        "$(cut -d' ' -f1,2 "${probe_dir}/host.pub")" >"${bad_hosts}"
    chmod 0600 "${bad_hosts}"
    if run_remote_authenticated "${target}" "${port}" "${key}" "${bad_hosts}" \
        true >/dev/null 2>&1; then
        rm -rf -- "${probe_dir}"
        fail "SSH accepted a mismatched pinned host key"
    fi
    rm -rf -- "${probe_dir}"
    pass "SSH rejected a mismatched pinned host key"
}

require_wrong_scp_host_key_rejected() {
    local target="$1" port="$2" key="$3"
    local probe_dir bad_hosts host
    probe_dir="$(mktemp -d "${TMPDIR:-/tmp}/ztvps-scp-hostkey.XXXXXX")"
    bad_hosts="${probe_dir}/known_hosts"
    host="${target#*@}"
    ssh-keygen -q -t ed25519 -N '' -f "${probe_dir}/host" -C scp-host-key-negative
    printf '[%s]:%s %s\n' "${host}" "${port}" \
        "$(cut -d' ' -f1,2 "${probe_dir}/host.pub")" >"${bad_hosts}"
    printf 'host-key-negative\n' >"${probe_dir}/payload"
    chmod 0600 "${bad_hosts}" "${probe_dir}/payload"
    if copy_remote_authenticated "${target}" "${port}" "${key}" "${bad_hosts}" \
        "${probe_dir}/payload" /tmp/ztvps-scp-host-key-negative; then
        rm -rf -- "${probe_dir}"
        fail "SCP accepted a mismatched pinned host key"
    fi
    rm -rf -- "${probe_dir}"
    pass "SCP rejected a mismatched pinned host key"
}

open_authenticated_ssh_control() {
    local target="$1" port="$2" key="$3" known_hosts="$4" control_socket="$5"
    ssh -F none -i "${key}" -p "${port}" \
        -o BatchMode=yes -o IdentitiesOnly=yes \
        -o StrictHostKeyChecking=yes \
        -o UserKnownHostsFile="${known_hosts}" \
        -o GlobalKnownHostsFile=/dev/null \
        -o ConnectTimeout=10 \
        -o ControlMaster=yes -o ControlPath="${control_socket}" \
        -o ControlPersist=600 -fN "${target}"
}

run_remote_over_control() {
    local target="$1" port="$2" key="$3" known_hosts="$4" control_socket="$5"
    shift 5
    ssh -F none -i "${key}" -p "${port}" \
        -o BatchMode=yes -o IdentitiesOnly=yes \
        -o StrictHostKeyChecking=yes \
        -o UserKnownHostsFile="${known_hosts}" \
        -o GlobalKnownHostsFile=/dev/null \
        -o ControlPath="${control_socket}" \
        "${target}" "$@"
}

close_authenticated_ssh_control() {
    local target="$1" port="$2" key="$3" known_hosts="$4" control_socket="$5"
    ssh -F none -i "${key}" -p "${port}" \
        -o BatchMode=yes -o IdentitiesOnly=yes \
        -o StrictHostKeyChecking=yes \
        -o UserKnownHostsFile="${known_hosts}" \
        -o GlobalKnownHostsFile=/dev/null \
        -o ControlPath="${control_socket}" -O exit "${target}" >/dev/null
}

require_authenticated_ssh_closed() {
    local target="$1" port="$2" key="$3" known_hosts="$4"
    if run_remote_authenticated "${target}" "${port}" "${key}" "${known_hosts}" \
        'true' >/dev/null 2>&1; then
        fail "authenticated SSH unexpectedly remained open on ${target}:${port}"
    fi
}

require_ssh_down() {
    local target="$1"; local port="$2"; local key="$3"; local retries="${4:-30}"
    local i=0
    while if [[ -n "${E2E_KNOWN_HOSTS:-}" ]]; then
        run_remote_authenticated "${target}" "${port}" "${key}" \
            "${E2E_KNOWN_HOSTS}" true >/dev/null 2>&1
    else
        ssh -p "${port}" -i "${key}" \
            -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
            -o ConnectTimeout=3 -o BatchMode=yes \
            "${target}" true >/dev/null 2>&1
    fi; do
        i=$((i + 1))
        if [[ "${i}" -ge "${retries}" ]]; then
            fail "SSH on ${target}:${port} did not go down (expected after reboot)"
        fi
        sleep 3
    done
}

require_ssh_ready() {
    local target="$1"; local port="$2"; local key="$3"; local retries="${4:-30}"
    local i=0
    while ! if [[ -n "${E2E_KNOWN_HOSTS:-}" ]]; then
        run_remote_authenticated "${target}" "${port}" "${key}" \
            "${E2E_KNOWN_HOSTS}" true >/dev/null 2>&1
    else
        # IdentitiesOnly keeps an operator ssh-agent from exhausting MaxAuthTries
        # before the fixture key is offered; every other helper already sets it.
        ssh -p "${port}" -i "${key}" \
            -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
            -o ConnectTimeout=5 -o BatchMode=yes -o IdentitiesOnly=yes \
            "${target}" true >/dev/null 2>&1
    fi; do
        i=$((i + 1))
        if [[ "${i}" -ge "${retries}" ]]; then
            fail "SSH did not become ready on ${target}:${port}"
        fi
        sleep 5
    done
}

require_rebooted() {
    local target="$1" port="$2" key="$3" previous_boot_id="$4" retries="${5:-60}"
    local current_boot_id i=0
    while true; do
        current_boot_id="$(run_remote "${target}" "${port}" "${key}" \
            'cat /proc/sys/kernel/random/boot_id' 2>/dev/null || true)"
        if [[ "${current_boot_id}" =~ ^[0-9a-f-]{36}$ && \
              "${current_boot_id}" != "${previous_boot_id}" ]]; then
            return 0
        fi
        i=$((i + 1))
        [[ "${i}" -lt "${retries}" ]] || \
            fail "guest did not return with a new boot identity"
        sleep 5
    done
}

# verify_deployment target port key
verify_deployment() {
    local target="$1"; local port="$2"; local key="$3"
    local ssh_port="${E2E_SSH_PORT:-2222}"
    local wg_port="${E2E_WG_PORT:-51820}"
    local out executable
    executable="$(vpn_executable)" || return

    echo "[check] SSH on hardened port ${port} works with the admin key"
    run_remote "${target}" "${port}" "${key}" 'echo ssh-ok' >/dev/null
    pass "SSH ${target}:${port}"

    echo "[check] UFW is active"
    out="$(run_remote "${target}" "${port}" "${key}" 'sudo ufw status verbose')"
    grep -q 'Status: active' <<<"${out}" || fail "UFW is not active"

    echo "[check] UFW allows SSH ${ssh_port}/tcp and WireGuard ${wg_port}/udp"
    out="$(run_remote "${target}" "${port}" "${key}" 'sudo ufw status')"
    grep -q "${ssh_port}/tcp" <<<"${out}" || fail "SSH port ${ssh_port}/tcp missing from UFW"
    grep -q "${wg_port}/udp" <<<"${out}" || fail "WireGuard port ${wg_port}/udp missing from UFW"
    pass "UFW rules"

    echo "[check] container running state and optional health are ready"
    out="$(run_remote "${target}" "${port}" "${key}" \
        'sudo docker inspect --format "{{.Name}} {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}" wg-easy adguard caddy')"
    grep -Eq '^/wg-easy running (none|healthy)$' <<<"${out}" || \
        fail "wg-easy is not running and ready: ${out}"
    for c in adguard caddy; do
        grep -q "^/${c} running healthy$" <<<"${out}" || \
            fail "container ${c} is not running and healthy: ${out}"
    done
    pass "container state and health"

    echo "[check] WireGuard interface is up inside wg-easy"
    run_remote "${target}" "${port}" "${key}" \
        "sudo docker exec wg-easy ${executable} show wg0" >/dev/null || \
        fail "selected backend has no ready wg0"
    pass "WireGuard interface"

    echo "[check] wg-easy admin API enforces authentication (expect 401)"
    out="$(run_remote "${target}" "${port}" "${key}" \
        'curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1:51821/api/session')"
    [[ "${out}" == "401" ]] || fail "wg-easy /api/session returned ${out}, expected 401"
    pass "wg-easy auth enforced"

    echo "[check] AdGuard admin UI responds (200 or 401)"
    out="$(run_remote "${target}" "${port}" "${key}" \
        'curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1:3000/control/status')"
    [[ "${out}" == "200" || "${out}" == "401" ]] || fail "AdGuard status returned ${out}"
    pass "AdGuard UI"

    echo "[check] no container publishes a TCP port on 0.0.0.0"
    out="$(run_remote "${target}" "${port}" "${key}" \
        'sudo docker ps --format "{{.Names}} {{.Ports}}"')"
    if grep -qE '0\.0\.0\.0:[0-9]+->[0-9]+/tcp' <<<"${out}"; then
        fail "a container publishes a TCP port on 0.0.0.0: ${out}"
    fi
    pass "no public TCP exposure"

    echo "[check] the deployed Compose file contains no panel password"
    out="$(run_remote "${target}" "${port}" "${key}" \
        'sudo grep -q INIT_PASSWORD /opt/vps-nook/docker-compose.yml 2>/dev/null && echo PRESENT || echo CLEAN')"
    [[ "${out}" == "CLEAN" ]] || fail "docker-compose.yml still contains INIT_PASSWORD"
    pass "compose file is free of the panel password"
}

# verify_traffic_mode target port key expected_mode
verify_traffic_mode() {
    local target="$1" port="$2" key="$3" expected_mode="$4"
    local actual_mode

    [[ "${expected_mode}" == services || "${expected_mode}" == full ]] \
        || fail "invalid expected traffic mode: ${expected_mode}"
    actual_mode="$(run_remote "${target}" "${port}" "${key}" \
        'sudo cat /opt/vps-nook/.wg-traffic-mode')" \
        || fail "could not read deployed traffic mode"
    [[ "${actual_mode}" == "${expected_mode}" ]] \
        || fail "deployed traffic mode does not match ${expected_mode}"

    if [[ "${expected_mode}" == services ]]; then
        # shellcheck disable=SC2016
        run_remote "${target}" "${port}" "${key}" \
            'sudo bash -eu -o pipefail -c '\''
                docker exec wg-easy iptables -C FORWARD -i wg0 -j WG_CLIENTS
                docker exec wg-easy ip6tables -C FORWARD -i wg0 -j WG_CLIENTS
                test "$(docker exec wg-easy iptables -S WG_CLIENTS | tail -n 1)" = "-A WG_CLIENTS -j DROP"
                test "$(docker exec wg-easy ip6tables -S WG_CLIENTS | tail -n 1)" = "-A WG_CLIENTS -j DROP"
            '\''' || fail "services firewall is not active for both address families"
    else
        # shellcheck disable=SC2016
        run_remote "${target}" "${port}" "${key}" \
            'sudo bash -eu -o pipefail -c '\''
                for family in iptables ip6tables; do
                    rules="$(timeout 10 docker exec wg-easy "${family}" -S FORWARD)" \
                        || exit "$?"
                    python3 - "${rules}" <<'\''PY'\''
import shlex
import sys

saw_forward_policy = False
for line in sys.argv[1].splitlines():
    tokens = shlex.split(line)
    if not saw_forward_policy:
        if tokens not in (["-P", "FORWARD", "ACCEPT"], ["-P", "FORWARD", "DROP"]):
            raise SystemExit(2)
        saw_forward_policy = True
        continue
    if tokens[:2] != ["-A", "FORWARD"]:
        raise SystemExit(2)
    # iptables -S prints base selectors before matches and a user-chain jump last.
    # Extension operands (including option-like comments) are not base options.
    if tokens[-2:] not in (["-j", "WG_CLIENTS"], ["--jump", "WG_CLIENTS"]):
        continue
    base = iter(tokens[2:-2])
    for option in base:
        inverted = option == "!"
        if inverted:
            option = next(base, "")
        if option in ("-m", "--match"):
            break
        if option in ("-i", "--in-interface"):
            if next(base, "") == "wg0" and not inverted:
                raise SystemExit(1)
        elif option in (
            "-s", "--source", "--src", "-d", "--destination", "--dst",
            "-o", "--out-interface", "-p", "--protocol",
        ):
            next(base, "")
if not saw_forward_policy:
    raise SystemExit(2)
PY
                done
            '\''' || fail "full firewall hooks could not be verified absent"
    fi
}

# boot_vm <tmp_dir> <image> <disk_gb> <mem_mb> <smp> <instance_id> <hostname> \
#         [user_data_file] [hostfwd ...]
# Boots a headless qemu/KVM VM with a NoCloud cloud-init seed. Requires an SSH
# keypair at <tmp_dir>/id_ed25519(.pub). When <user_data_file> is empty, a
# default user-data is generated granting that key; otherwise the file is used
# verbatim. Remaining args are hostfwd entries such as
#   hostfwd=tcp:127.0.0.1:2223-:22
qemu_owner_cli() {
    local owner_dir
    owner_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
    python3 "${owner_dir}/../qemu_owner.py" "$@"
}

init_owned_qemu() {
    qemu_owner_cli init "$@"
}

cleanup_owned_qemu() {
    qemu_owner_cli cleanup "$@"
}

# Sets QEMU_PID, QEMU_START_TICKS and QEMU_PIDFILE for the caller's cleanup trap.
# Writes the
# serial console to <tmp_dir>/serial.log.
boot_vm() {
    local tmp_dir="$1" image="$2" disk_gb="$3" mem_mb="$4" smp="$5"
    local instance_id="$6" hostname="$7" user_data_file="$8"
    shift 8
    local hostfwd netdev="user,id=n0"
    local runner_pidfile="${tmp_dir}/qemu.pid" owned_identity
    init_owned_qemu "${tmp_dir}"

    echo "[E2E] Preparing the cloud image..."
    local cache_status helper_dir registry_file
    if [[ "${image}" == https://* && -n "${QEMU_IMAGE_CACHE_DIR:-}" \
        && -n "${QEMU_IMAGE_SHA256:-}" ]]; then
        helper_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
        registry_file="${helper_dir}/../registry.py"
        if python3 "${helper_dir}/qemu_image_cache.py" \
            "${image}" "${QEMU_IMAGE_SHA256}" "${QEMU_IMAGE_CACHE_DIR}" \
            "${registry_file}" "${tmp_dir}/cloud.img"; then
            :
        else
            cache_status=$?
            if (( cache_status != 3 )); then
                fail "Registered stock-image cache refused or failed (status ${cache_status})"
            fi
            # Unregistered operator URLs are never cached; preserve the old path.
            curl -fL --retry 3 -o "${tmp_dir}/cloud.img" "${image}"
        fi
    elif [[ "${image}" == http* ]]; then
        curl -fL --retry 3 -o "${tmp_dir}/cloud.img" "${image}"
    else
        cp "${image}" "${tmp_dir}/cloud.img"
    fi
    if [[ -n "${QEMU_IMAGE_SHA256:-}" ]]; then
        [[ "${QEMU_IMAGE_SHA256}" =~ ^[0-9a-f]{64}$ ]] || fail "Invalid cloud image checksum"
        printf '%s  %s\n' "${QEMU_IMAGE_SHA256}" "${tmp_dir}/cloud.img" | sha256sum --check --status \
            || fail "Cloud image checksum mismatch; guest was not started"
    fi
    qemu-img create -f qcow2 -b "${tmp_dir}/cloud.img" -F qcow2 \
        "${tmp_dir}/disk.qcow2" "${disk_gb}G" >/dev/null

    echo "[E2E] Creating the cloud-init NoCloud seed..."
    mkdir -p "${tmp_dir}/seed"
    cat > "${tmp_dir}/seed/meta-data" <<SEEDEOF
instance-id: ${instance_id}
local-hostname: ${hostname}
SEEDEOF
    if [[ -n "${user_data_file}" ]]; then
        cp "${user_data_file}" "${tmp_dir}/seed/user-data"
    else
        cat > "${tmp_dir}/seed/user-data" <<SEEDEOF
#cloud-config
ssh_authorized_keys:
  - $(cat "${tmp_dir}/id_ed25519.pub")
ssh_pwauth: false
SEEDEOF
    fi
    genisoimage -quiet -output "${tmp_dir}/seed.iso" -volid cidata \
        -joliet -rock "${tmp_dir}/seed" >/dev/null

    for hostfwd in "$@"; do
        netdev+=",${hostfwd}"
    done

    echo "[E2E] Booting the VM (KVM)..."
    if [[ -n ${E2E_PROCESS_REGISTRY:-} ]]; then
        runner_pidfile="$(mktemp "${E2E_PROCESS_REGISTRY}/qemu.XXXXXX.pid")"
    fi
    # Capture selected pidfile/dir/exe before daemonization, including cancellation.
    # shellcheck disable=SC2034  # exposed to direct/manual cleanup callers
    QEMU_PIDFILE="${runner_pidfile}"
    qemu_owner_cli prepare "${tmp_dir}" --executable "$(command -v qemu-system-x86_64)" --pidfile "${QEMU_PIDFILE}"
    if [[ -n ${E2E_PROCESS_REGISTRY:-} ]]; then
        qemu_owner_cli intent "${tmp_dir}" --record "${runner_pidfile%.pid}.intent"
    fi
    qemu-system-x86_64 -enable-kvm -m "${mem_mb}" -smp "${smp}" \
        -drive file="${tmp_dir}/disk.qcow2",if=virtio,format=qcow2 \
        -drive file="${tmp_dir}/seed.iso",if=virtio,format=raw \
        -netdev "${netdev}" \
        -device virtio-net-pci,netdev=n0 \
        -display none -serial file:"${tmp_dir}/serial.log" \
        -daemonize -pidfile "${runner_pidfile}"
    if [[ ${runner_pidfile} != "${tmp_dir}/qemu.pid" ]]; then
        cp -- "${runner_pidfile}" "${tmp_dir}/qemu.pid"
    fi
    owned_identity="$(qemu_owner_cli publish "${tmp_dir}")" || fail "QEMU startup ownership was not captured"
    # shellcheck disable=SC2034  # consumed by caller cleanup/diagnostics
    read -r QEMU_PID QEMU_START_TICKS <<<"${owned_identity}"
    # Publish ownership outside VM state before any delay/cleanup can remove it.
    if [[ -n ${E2E_PROCESS_REGISTRY:-} && -s ${tmp_dir}/qemu.pid ]]; then
        qemu_owner_cli record "${tmp_dir}" --record "${runner_pidfile%.pid}.record" \
            --pid "${QEMU_PID}" --started "${QEMU_START_TICKS}"
    fi
    sleep 2
    if [[ ! -s "${tmp_dir}/qemu.pid" ]]; then
        echo "[FAIL] qemu did not start. Serial log:" >&2
        tail -30 "${tmp_dir}/serial.log" 2>/dev/null || true
        fail "qemu did not start"
    fi
    # Ownership globals were captured before any delay, not reread from a stale pidfile.
}
