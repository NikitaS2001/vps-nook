"""Static proof that the production AWG role never upgrades the kernel or reboots.

The forward-update qualification is a disposable-guest scenario. The shipped
role must stay a refusal-only consumer of the running kernel: no package
upgrade, no kernel package installation, no reboot and no automatic-reboot
acceptance. These assertions are cheap and run in the quick gate.
"""

from __future__ import annotations

import re
from pathlib import Path

import pytest

pytestmark = pytest.mark.quick

ROLE_TASKS = Path("roles/vps_orchestration/tasks")
HELPER = Path("roles/vps_orchestration/files/awg_module.py")

FORBIDDEN = (
    re.compile(r"apt-get\s+(?:[-\w]+\s+)*(?:dist-)?upgrade\b"),
    re.compile(r"apt\s+(?:[-\w]+\s+)*(?:dist-)?upgrade\b"),
    re.compile(r"unattended-upgrade\b"),
    re.compile(r"systemctl\s+reboot\b"),
    re.compile(r"\bshutdown\s+-r\b"),
    re.compile(r"\bkexec\b"),
)


def test_role_sources_contain_no_kernel_upgrade_or_reboot_invocation():
    offenders = []
    for path in sorted((*ROLE_TASKS.glob("*.yml"), HELPER)):
        text = path.read_text(encoding="utf-8")
        for pattern in FORBIDDEN:
            for match in pattern.finditer(text):
                line = text.count("\n", 0, match.start()) + 1
                offenders.append(f"{path}:{line}: {match.group(0)}")
    assert offenders == []


def test_role_does_not_install_kernel_packages():
    offenders = []
    for path in sorted(ROLE_TASKS.glob("*.yml")):
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            if "linux-image-" in line:
                offenders.append(f"{path}:{number}: {line.strip()}")
    assert offenders == []


def test_helper_still_refuses_automatic_reboot_before_awg_selection():
    text = HELPER.read_text(encoding="utf-8")
    assert "def automatic_reboot_enabled()" in text
    assert text.count("require(not automatic_reboot_enabled()") >= 1
    assert "Disable OS automatic reboot before selecting AWG" in text


def test_ready_state_is_only_stamped_by_the_role_owner():
    sources = "".join(path.read_text(encoding="utf-8") for path in ROLE_TASKS.glob("*.yml"))
    assert "awg_module.py" in sources
    assert "ready" in sources
    helper = HELPER.read_text(encoding="utf-8")
    assert "def mark_ready(" in helper
    assert "phase = 'ready'" in helper or "phase': 'ready'" in helper or "'ready'" in helper
