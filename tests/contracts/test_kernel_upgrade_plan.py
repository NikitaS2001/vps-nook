"""Focused contracts for the forward kernel-update decision."""

from __future__ import annotations

import pytest

from tests.e2e.kernel_upgrade_plan import (
    TRANSACTION_DKMS_MISSING,
    TRANSACTION_INSTALL_FAILED,
    TRANSACTION_OK,
    TRANSACTION_VERIFY_FAILED,
    classify_transaction,
    OUTCOME_APT_ERROR,
    OUTCOME_HEADERS_MISSING,
    OUTCOME_NO_NEWER,
    OUTCOME_TARGET,
    OUTCOME_UNSUPPORTED,
    decide,
    headers_package,
    hook_evidence_ok,
    parse_release,
)

pytestmark = pytest.mark.quick


@pytest.mark.parametrize(
    ("distro", "release", "expected"),
    [
        ("debian", "6.1.0-54-cloud-amd64", (54, "cloud-amd64")),
        ("debian", "6.1.0-57-amd64", (57, "amd64")),
        ("ubuntu", "6.8.0-142-generic", (142, "generic")),
        ("debian", "6.8.0-142-generic", None),
        ("ubuntu", "6.11.0-101-generic", None),
        ("ubuntu", "6.8.0-101-lowlatency", None),
        ("debian", "6.1.0-54-rt-amd64", None),
    ],
)
def test_supported_boundary(distro, release, expected):
    parsed = parse_release(distro, release)
    if expected is None:
        assert parsed is None
    else:
        assert (parsed.abi, parsed.flavour) == expected


def test_newer_same_flavour_is_a_target():
    target = "6.1.0-57-cloud-amd64"
    result = decide(
        distro="debian",
        installed="6.1.0-54-cloud-amd64",
        available=["6.1.0-54-cloud-amd64", target],
        headers=["linux-headers-6.1.0-57-cloud-amd64", "linux-headers-6.1.0-57-common"],
        apt_ok=True,
    )
    assert result == {"outcome": OUTCOME_TARGET, "target": target, "installed": "6.1.0-54-cloud-amd64"}


def test_flavour_change_is_not_a_target():
    result = decide(
        distro="debian",
        installed="6.1.0-54-cloud-amd64",
        available=["6.1.0-57-amd64"],
        headers=["linux-headers-6.1.0-57-amd64"],
        apt_ok=True,
    )
    assert result["outcome"] == OUTCOME_NO_NEWER


def test_package_revision_without_new_abi_is_not_a_target():
    result = decide(
        distro="ubuntu",
        installed="6.8.0-142-generic",
        available=["6.8.0-142-generic"],
        headers=["linux-headers-6.8.0-142-generic"],
        apt_ok=True,
    )
    assert result["outcome"] == OUTCOME_NO_NEWER


def test_missing_headers_blocks_the_upgrade():
    result = decide(
        distro="ubuntu",
        installed="6.8.0-142-generic",
        available=["6.8.0-155-generic"],
        headers=["linux-headers-6.8.0-155"],
        apt_ok=True,
    )
    assert result["outcome"] == OUTCOME_HEADERS_MISSING
    assert result["target"] == "6.8.0-155-generic"


def test_apt_failure_is_distinct_from_availability():
    result = decide(
        distro="ubuntu",
        installed="6.8.0-142-generic",
        available=[],
        headers=[],
        apt_ok=False,
    )
    assert result["outcome"] == OUTCOME_APT_ERROR


def test_unsupported_installed_kernel_is_reported():
    result = decide(
        distro="ubuntu",
        installed="6.11.0-101-generic",
        available=["6.11.0-102-generic"],
        headers=["linux-headers-6.11.0-102-generic"],
        apt_ok=True,
    )
    assert result["outcome"] == OUTCOME_UNSUPPORTED


def test_headers_package_names_match_the_distro_scheme():
    debian = parse_release("debian", "6.1.0-57-cloud-amd64")
    ubuntu = parse_release("ubuntu", "6.8.0-155-generic")
    assert headers_package("debian", debian) == "linux-headers-6.1.0-57-cloud-amd64"
    assert headers_package("ubuntu", ubuntu) == "linux-headers-6.8.0-155-generic"


@pytest.mark.parametrize(
    ("booted", "loaded", "phase", "expected"),
    [
        ("6.8.0-155-generic", True, "installed", True),
        ("6.8.0-155-generic", True, "ready", True),
        ("6.8.0-142-generic", True, "installed", False),
        ("6.8.0-155-generic", False, "installed", False),
        ("6.8.0-155-generic", True, "built", False),
    ],
)
def test_hook_evidence_requires_target_boot_and_installed_receipt(booted, loaded, phase, expected):
    assert hook_evidence_ok(
        booted=booted,
        target="6.8.0-155-generic",
        module_loaded=loaded,
        receipt_phase=phase,
    ) is expected


@pytest.mark.parametrize(
    ("install_rc", "verify_rc", "dkms", "expected"),
    [
        (0, 0, True, TRANSACTION_OK),
        (100, 0, True, TRANSACTION_INSTALL_FAILED),
        (0, 1, True, TRANSACTION_VERIFY_FAILED),
        (0, 0, False, TRANSACTION_DKMS_MISSING),
        (100, 1, False, TRANSACTION_INSTALL_FAILED),
    ],
)
def test_transaction_failures_are_distinct_and_refuse_the_reboot(install_rc, verify_rc, dkms, expected):
    assert classify_transaction(install_rc=install_rc, verify_rc=verify_rc, dkms_installed=dkms) is expected
