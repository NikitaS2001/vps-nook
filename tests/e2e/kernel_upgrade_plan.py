"""Forward kernel-update decisions for the disposable AWG kernel-upgrade gate.

The supported kernel boundary is owned by the role helper
(``roles/vps_orchestration/files/awg_module.py``): Debian 12 ``6.1.0-<abi>``
with ``amd64``/``cloud-amd64`` flavours and Ubuntu 24.04 GA ``6.8.0-<abi>``
with the ``generic`` flavour. HWE, unsigned, or flavour changes are out of
scope, and a package revision without a new ABI is not a target.

This module keeps the decision pure so the failure classes (APT error, missing
headers, no newer ABI, unsupported installed kernel) are testable without a
guest.
"""

from __future__ import annotations

from dataclasses import dataclass
import re

SUPPORTED = {
    "debian": (re.compile(r"^6\.1\.0-(?P<abi>\d+)-(?P<flavour>cloud-amd64|amd64)$"), ("cloud-amd64", "amd64")),
    "ubuntu": (re.compile(r"^6\.8\.0-(?P<abi>\d+)-(?P<flavour>generic)$"), ("generic",)),
}

OUTCOME_TARGET = "TARGET"
OUTCOME_NO_NEWER = "NO_NEWER_ABI"
OUTCOME_HEADERS_MISSING = "HEADERS_MISSING"
OUTCOME_APT_ERROR = "APT_ERROR"
OUTCOME_UNSUPPORTED = "UNSUPPORTED_INSTALLED"


@dataclass(frozen=True)
class Kernel:
    release: str
    abi: int
    flavour: str


def parse_release(distro: str, release: str) -> Kernel | None:
    """Return the supported kernel identity, or None when out of scope."""
    entry = SUPPORTED.get(distro)
    if entry is None:
        return None
    pattern, _flavours = entry
    match = pattern.match(release)
    if match is None:
        return None
    return Kernel(release=release, abi=int(match.group("abi")), flavour=match.group("flavour"))


def headers_package(distro: str, kernel: Kernel) -> str:
    if distro not in SUPPORTED:
        raise ValueError(f"unsupported distro: {distro}")
    return f"linux-headers-{kernel.release}"


def decide(
    *,
    distro: str,
    installed: str,
    available: list[str],
    headers: list[str],
    apt_ok: bool,
) -> dict:
    """Classify the forward-update decision for one disposable guest."""
    if not apt_ok:
        return {"outcome": OUTCOME_APT_ERROR, "target": None}
    installed_kernel = parse_release(distro, installed)
    if installed_kernel is None:
        return {"outcome": OUTCOME_UNSUPPORTED, "target": None, "installed": installed}
    allowed_flavours = SUPPORTED[distro][1]
    candidates = []
    for release in available:
        kernel = parse_release(distro, release)
        if kernel is None:
            continue
        if kernel.flavour not in allowed_flavours:
            continue
        if kernel.flavour != installed_kernel.flavour:
            continue
        if kernel.abi <= installed_kernel.abi:
            continue
        candidates.append(kernel)
    if not candidates:
        return {"outcome": OUTCOME_NO_NEWER, "target": None, "installed": installed}
    target = max(candidates, key=lambda kernel: kernel.abi)
    if headers_package(distro, target) not in headers:
        return {"outcome": OUTCOME_HEADERS_MISSING, "target": target.release, "installed": installed}
    return {"outcome": OUTCOME_TARGET, "target": target.release, "installed": installed}


def hook_evidence_ok(*, booted: str, target: str, module_loaded: bool, receipt_phase: str) -> bool:
    """A forward update is only accepted when the guest booted the target ABI,
    the pinned module is loaded, and the receipt reports installed/ready."""
    return booted == target and module_loaded and receipt_phase in {"installed", "loaded", "ready"}


TRANSACTION_OK = "OK"
TRANSACTION_INSTALL_FAILED = "INSTALL_FAILED"
TRANSACTION_VERIFY_FAILED = "VERIFY_FAILED"
TRANSACTION_DKMS_MISSING = "DKMS_MISSING"


def classify_transaction(*, install_rc: int, verify_rc: int, dkms_installed: bool) -> str:
    """Classify the forward package transaction before any reboot is allowed."""
    if install_rc != 0:
        return TRANSACTION_INSTALL_FAILED
    if verify_rc != 0:
        return TRANSACTION_VERIFY_FAILED
    if not dkms_installed:
        return TRANSACTION_DKMS_MISSING
    return TRANSACTION_OK
