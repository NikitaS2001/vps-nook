"""Single registry of retained executable contracts; collection never executes commands."""
import ast
from dataclasses import dataclass
from pathlib import Path

@dataclass(frozen=True)
class Case:
    id: str
    marks: tuple[str, ...]
    argv: tuple[str, ...]
    timeout: int = 900
    env: tuple[tuple[str, str], ...] = ()

CONTRACTS = (
    Case('ansible-runtime', ('quick',), ("bash", "tests/validation/ansible-runtime.sh")),
    Case('backup-sandbox', ('quick',), ("bash", "tests/validation/backup-sandbox.sh")),
    Case('installer-contract', ('quick',), ("bash", "tests/validation/installer-contract.sh")),
    Case('secret-installer-contract', ('quick',), ("bash", "tests/validation/secret-installer-contract.sh")),
    Case('restore-sandbox', ('quick',), ("bash", "tests/validation/restore-sandbox.sh")),
    Case('compose-render', ('quick',), ("bash", "tests/validation/compose-render.sh")),
    Case('examples-contract', ('quick',), ("bash", "tests/validation/examples-contract.sh")),
    Case('traffic-mode-contract', ('quick',), ("bash", "tests/validation/traffic-mode-contract.sh")),
    Case('hardening-contract', ('quick',), ("bash", "tests/validation/hardening-contract.sh")),
    Case('orchestration-core', ('quick',), ("bash", "tests/validation/orchestration-core.sh")),
    Case('ufw-docker-idempotency', ('quick',), ("bash", "tests/validation/ufw-docker-idempotency.sh")),
    Case('workflow-contract', ('quick',), ("bash", "tests/validation/workflow-contract.sh")),
    Case('qemu-source-contract', ('quick',), ("bash", "tests/validation/qemu-source-contract.sh")),
    Case('qemu-packet-contract', ('quick',), ("bash", "tests/validation/qemu-packet-contract.sh")),
    Case('sbom-contract', ('quick', 'release'), ("bash", "tests/validation/sbom-contract.sh")),
    Case('fixture-git-signing-contract', ('quick',), ("bash", "tests/validation/fixture-git-signing-contract.sh")),
    Case('release-artifacts-contract', ("release",), ("bash", "tests/validation/release-artifacts-contract.sh")),
    Case('release-workflow-contract', ("release",), ("bash", "tests/validation/release-workflow-contract.sh")),
    Case('release-publish-contract', ("release",), ("bash", "tests/validation/release-publish-contract.sh")),
    Case('release-contract', ("release",), ("bash", "tests/validation/release-contract.sh")),
    Case("release-pr", ("release",), ("bash", "scripts/release-contract.sh", "--pr")),
)
VMS = (
    Case("qemu-services", ("qemu",), ("bash", "tests/e2e/qemu-install.sh",
         "--client-test", "--idempotency-test", "--reboot-test", "--bootstrap-timeout-test",
         "--stopped-container-test", "--invalid-caddy-test"), 4200),
    Case("extension-vaultwarden", ("extension",), ("bash", "tests/e2e/qemu-install.sh",
         "--client-test", "--idempotency-test", "--reboot-test", "--vaultwarden-test"), 4200,
         (("NOOK_VPN_BACKEND", "wg"), ("NOOK_WG_TRAFFIC_MODE", "services"))),
    Case("lifecycle-upgrade-restore", ("lifecycle",), ("bash", "tests/e2e/lifecycle-qemu.sh"), 4800),
    Case("remote-ssh", ("remote",), ("bash", "tests/e2e/qemu-remote-install.sh",
         "--ssh-rollback-test", "--ssh-cutover-test", "--reboot-test", "--ufw-backend-failure-test"), 4200),
)

# Fresh stock images; hashes verified before the guest starts.
FRESH_IMAGES = {
    "debian": ("https://cloud.debian.org/images/cloud/bookworm/daily/20261026-2643/debian-12-genericcloud-amd64-daily-20261026-2643.qcow2",
               "24036a8b79cbb11d809752c60f2f885b1a3b02b1d663faa0b648eb87bd7a256e", "debian", "952"),
    "ubuntu": ("https://cloud-images.ubuntu.com/noble/20260926/noble-server-cloudimg-amd64.img",
               "6a81c37564db9b1ee84e141922625e1d7c5b389b99bb3c572e0243607d5bb4d2", "ubuntu", "963"),
}
VMS += tuple(
    Case(f"fresh-{os_id}-{backend}-{policy}", ("qemu",),
         ("bash", "tests/e2e/qemu-install.sh", "--client-test", "--idempotency-test", "--reboot-test"), 4200,
         (("QEMU_IMAGE", image), ("QEMU_IMAGE_SHA256", checksum), ("QEMU_USER", user),
          ("QEMU_RAM_MIB", ram if backend == "awg" else "2048"),
          ("NOOK_VPN_BACKEND", backend), ("NOOK_WG_TRAFFIC_MODE", policy)))
    for os_id, (image, checksum, user, ram) in FRESH_IMAGES.items()
    for backend in ("wg", "awg") for policy in ("services", "full")
)

VMS += tuple(
    Case(f"controller-{os_id}-awg", ("remote",), ("bash", "tests/e2e/qemu-remote-install.sh"), 4200,
         (("QEMU_IMAGE", image), ("QEMU_IMAGE_SHA256", checksum), ("NOOK_VPN_BACKEND", "awg")))
    for os_id, (image, checksum, _, _) in FRESH_IMAGES.items()
)

VMS += tuple(
    Case(f"awg-kernel-{mode}-{os_id}", ("kernel_upgrade",),
         ("bash", "tests/e2e/awg-kernel-upgrade.sh", *extra), 5400,
         (("QEMU_IMAGE", image), ("QEMU_IMAGE_SHA256", checksum), ("QEMU_USER", user),
          ("QEMU_RAM_MIB", ram), ("NOOK_VPN_BACKEND", "awg")))
    for os_id, (image, checksum, user, ram) in FRESH_IMAGES.items()
    for mode, extra in (("upgrade", ()), ("refusal-dkms", ("--refusal=dkms",)),
                        ("refusal-headers", ("--refusal=headers",)))
)

VMS += tuple(
    Case(f"awg-kernel-controller-{os_id}", ("kernel_upgrade",),
         ("bash", "tests/e2e/qemu-remote-install.sh", "--kernel-upgrade-test"), 5400,
         (("QEMU_IMAGE", image), ("QEMU_IMAGE_SHA256", checksum), ("QEMU_USER", user),
          ("QEMU_RAM_MIB", ram), ("NOOK_VPN_BACKEND", "awg")))
    for os_id, (image, checksum, user, ram) in FRESH_IMAGES.items()
)

# Historical boundaries are independent of registration so deleting a script
# together with its entry still fails validation.
HISTORICAL_CONTRACTS = frozenset({
    "ansible-runtime.sh",
    "backup-sandbox.sh",
    "installer-contract.sh",
    "secret-installer-contract.sh",
    "restore-sandbox.sh",
    "compose-render.sh",
    "examples-contract.sh",
    "traffic-mode-contract.sh",
    "hardening-contract.sh",
    "orchestration-core.sh",
    "ufw-docker-idempotency.sh",
    "workflow-contract.sh",
    "check-tooling.sh",
    "qemu-source-contract.sh",
    "qemu-packet-contract.sh",
    "sbom-contract.sh",
    "fixture-git-signing-contract.sh",
    "installer-ux.sh",
    "ssh-recovery.sh",
    "release-artifacts-contract.sh",
    "release-workflow-contract.sh",
    "release-publish-contract.sh",
    "release-contract.sh",
})

# Required native boundaries. Real SSH and privileged installer PTY remain in VMS.
NATIVE = {
    "installer-ux.sh": ("tests/installer/test_ux.py", tuple("test_installer_" + name for name in (
        "defaults", "colors", "cancel", "edit_invalid_port", "ctrl_c", "eof", "password_length",
        "utf8", "password_confirmation", "legacy_variable", "legacy_path", "no_tty", "saved_state",
        "noninteractive", "noninteractive_utf8", "truncated", "backend_choice", "backend_invalid",
        "backend_edit", "saved_backend_immutable", "secret_readiness_failure"))),
    "ssh-recovery.sh": ("tests/contracts/test_ssh_recovery.py", ("test_ssh_recovery_mocked_systemd",)),
    "check-tooling.sh": ("tests/runner/test_runner.py", (
        "test_wrapper_selection", "test_wrapper_failure", "test_wrapper_arguments", "test_bootstrap_help",
        "test_registry_rejects_loss", "test_command_stdin_exit_and_private_log", "test_gitleaks_hook_no_recursion")),
}


def validate_registry(root: Path, contracts=CONTRACTS, vms=VMS):
    cases = (*contracts, *vms)
    required_vms = {'qemu-services', 'extension-vaultwarden', 'remote-ssh', 'lifecycle-upgrade-restore',
                    'controller-debian-awg', 'controller-ubuntu-awg',
                    'awg-kernel-upgrade-debian', 'awg-kernel-upgrade-ubuntu',
                    'awg-kernel-refusal-dkms-debian', 'awg-kernel-refusal-dkms-ubuntu',
                    'awg-kernel-refusal-headers-debian', 'awg-kernel-refusal-headers-ubuntu',
                    'awg-kernel-controller-debian', 'awg-kernel-controller-ubuntu'} | {
        f'fresh-{os_id}-{backend}-{policy}'
        for os_id in ('debian', 'ubuntu') for backend in ('wg', 'awg') for policy in ('services', 'full')
    }
    if not required_vms <= {case.id for case in vms}:
        raise ValueError("required stock VM matrix is incomplete")
    ids = [case.id for case in cases]
    if len(ids) != len(set(ids)):
        raise ValueError("duplicate scenario ID")
    extension = next(case for case in vms if case.id == "extension-vaultwarden")
    if extension.marks != ("extension",) or "--vaultwarden-test" not in extension.argv:
        raise ValueError("Vaultwarden requires an independent extension scenario")
    if any("--vaultwarden-test" in case.argv for case in vms if "qemu" in case.marks):
        raise ValueError("Core QEMU scenarios must not install optional recipes")
    registered = [case.argv[1] for case in contracts if case.argv[1].startswith("tests/validation/")]
    present = {str(path.relative_to(root)) for path in (root / "tests/validation").glob("*.sh")}
    if set(registered) != present or len(registered) != len(set(registered)):
        raise ValueError("Bash contract registration is incomplete or duplicated")
    allowed_vm_marks = {("qemu",), ("extension",), ("lifecycle",), ("remote",), ("kernel_upgrade",)}
    marks = {case.marks for case in vms}
    if not marks <= allowed_vm_marks:
        raise ValueError("unexpected VM scenario marks: " + repr(sorted(marks - allowed_vm_marks)))
    if not allowed_vm_marks <= marks:
        raise ValueError("required VM scenario marks are missing: " + repr(sorted(allowed_vm_marks - marks)))
    for case in vms:
        if not case.id.startswith("awg-kernel-"):
            continue
        if case.marks != ("kernel_upgrade",):
            raise ValueError("kernel upgrade case must use only the kernel_upgrade mark: " + case.id)
        if "--probe-only" in case.argv:
            raise ValueError("registered kernel upgrade case must run the full scenario: " + case.id)
        refusal_args = [arg for arg in case.argv if arg.startswith("--refusal")]
        if case.id.startswith("awg-kernel-refusal-") and not refusal_args:
            raise ValueError("refusal case must pass --refusal=<mode>: " + case.id)
        if case.id.startswith("awg-kernel-upgrade-") and refusal_args:
            raise ValueError("upgrade case must not pass --refusal: " + case.id)
        if not any(name == "NOOK_VPN_BACKEND" and value == "awg" for name, value in case.env):
            raise ValueError("kernel upgrade case must select the awg backend: " + case.id)
    for case in cases:
        if not (root / case.argv[1]).is_file():
            raise ValueError("registered script is missing: " + case.id)
    historical = HISTORICAL_CONTRACTS
    if historical - set(NATIVE) - {Path(path).name for path in registered}:
        raise ValueError("required historical contract is missing")
    for filename, (path, required) in NATIVE.items():
        if filename not in historical or not (root / path).is_file():
            raise ValueError("required native fixture is missing")
        functions = {node.name for node in ast.parse((root / path).read_text()).body
                     if isinstance(node, ast.FunctionDef)}
        if not set(required) <= functions:
            raise ValueError("required native scenario is missing")
        if filename == "ssh-recovery.sh":
            function = next(node for node in ast.parse((root / path).read_text()).body
                            if isinstance(node, ast.FunctionDef) and node.name == required[0])
            axes = {}
            for decorator in function.decorator_list:
                if isinstance(decorator, ast.Call) and isinstance(decorator.func, ast.Attribute) \
                        and decorator.func.attr == "parametrize":
                    axes[ast.literal_eval(decorator.args[0])] = ast.literal_eval(decorator.args[1])
            if axes != {"active": [False, True], "socket_active": [False, True]}:
                raise ValueError("required four-case SSH recovery matrix is missing")
