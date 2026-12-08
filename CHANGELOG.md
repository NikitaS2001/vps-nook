# Changelog

Notable changes are recorded here. The project follows Semantic Versioning.

## Unreleased

- Name the VPN backend owner, commit conventions and the ownership of `AGENTS.md` itself in `AGENTS.md`.
- Gate pull requests that change owned surfaces without `AGENTS.md`, and verify the instruction-file size ceiling and every repository path it names.
- Refresh the Debian test image pin to the December 11, 2026 daily build `20261211-2689` and keep the dependency epoch at or before the image build.
- Fix the AmneziaWG dependency resolver: the custom walk refused satisfiable closures because it read a depcache candidate that marking mutates. Apt now resolves the plan and the role authenticates the exact versions.
- Resolve every dependency from the declared image epoch on both distributions (`snapshot.debian.org` and `snapshot.ubuntu.com`); the live archives stay pinned negative and authenticate only exact installed versions. Build dependencies receive no security revision between image refreshes.
- Qualify forward AWG kernel updates: a registered `kernel_upgrade` gate proves the signed distro update, the pinned DKMS hook, the loaded module, a fresh handshake, an unchanged rerun, and two real refusals on both supported distributions.
- Add optional AmneziaWG support through `wg_amnezia_enabled`. Check the host kernel module. Persist it. Select it in wg-easy without a `/lib/modules` mount. Use `awg` for live interface checks.
- Add installer backend choice and edit field 8. The `NOOK_VPN_BACKEND=wg|awg` input defaults to WG, independently of `services`/`full` routing.
- Persist the canonical encrypted backend value. Legacy vaults remain WG. Reruns preserve saved vault/password bytes, accept matching backend input, and reject switches.
- Prepare pinned AWG source through distro DKMS and exact running-kernel headers. Share preflight between the installer and the controller. Preserve rerun state. Reject unsupported kernels and unattended reboot. Reject enabled or unknown Secure Boot, module signature enforcement, or lockdown. Matching clients remain required.
- Save verified AWG installed identity before promoting interrupted DKMS receipts to `loaded` or `ready`.
- Run the early AWG guard from checkout paths containing spaces, preserving tagged execution and failure propagation.
- Continue cleanup of independently verified VM processes after another registry entry fails. Retain the aggregate failure and unverified state.
- Prevent SIGPIPE failures in the synthetic health check when many peers report handshake timestamps.
- Execute the guest sudo/PTY wrapper by script path while preserving piped installer input and hidden password checks.
- Run interrupted-first-setup checks before creating peers, preserving the initial administrator identity during bootstrap recovery.
- Isolate client probe routes from host routes so direct controls work with strict reverse-path filtering.
- Stop cancelled AWG build services before releasing the module lock. Preserve a recovery barrier when termination is uncertain.
- Preserve existing main-table IPv6 routes during public client probes, including failed probes.
- Reject occupied probe routing tables even when iproute2 reports a configured table name.
- Preserve retained-client ownership metadata after peer deletion fails so cleanup can retry.
- Cancel the reboot observer through an owned pipe instead of signalling a numeric PID that Bash may already have reaped.
- Separate core QEMU checks from the Vaultwarden extension scenario, with independent CI results and an explicit release gate.
- Recopy private installer source as the hardened administrator before bootstrap retry after SSH cutover.
- Preserve the active guest resolver during WG and AWG client preparation, preventing Debian package setup from removing `systemd-resolved`.
- Refresh the pinned Debian stock test image to `20261026-2643`, whose `libssl3` version remains available in signed distro archives. Preserve exact-version authentication without upgrading the guest.
- Organize operator-owned service recipes under `examples/<service>/`, with a complete Vaultwarden installation and lifecycle guide.
- Pin the Vaultwarden image by tag and OCI index digest, close registration by default, and validate the recipe in the quick gate.
- Clarify shared Compose override merging and the extension backup allowlist.
- Standardize executable recipe commands; add Vaultwarden preflight, exact install/resume, supervised registration closure and runtime verification.

## [v2.0.0] - 2026-09-13

- Rename the project to VPS Nook, with NOOK_* inputs and new server paths.
- Reject legacy installations before deployment; automatic v1 migration is not supported.
- Add a terminal setup wizard, inline input validation, and first-client guidance.
- Repair SSH validation, socket activation ordering, and local/remote cutover recovery.
- Enforce the AdGuard bcrypt limit in UTF-8 bytes before accepting a password.
- Separate quick installation from optional pre-execution release verification.
- Unify native fixtures, Bash contracts and QEMU scenarios under pytest with private diagnostics and bounded cleanup.
- Keep quick checks unprivileged; run real installer sudo/PTY coverage only inside the disposable QEMU guest.
- Run QEMU and lifecycle/restore weekly on Mondays at 02:17 UTC, with manual dispatch for pre-release checks.

## [v1.3.2] - 2026-08-31

- Derive the SPDX source checksum from deterministic Git tree data so independently built release assets match byte-for-byte.

## [v1.3.1] - 2026-08-31

- Permit `full` routing with IPv4 egress; add IPv6 routes only when the host has IPv6 egress.
- Rename traffic modes from `services_only`/`full_tunnel` to `services`/`full`.

## [v1.3.0] - 2026-08-30

- Verify the official installer through an SSH-signed release tag and exact commit.
- Pin automation, Ansible, collection, and OCI dependencies.
- Add deterministic checksums, an SPDX SBOM, GitHub attestations, and immutable releases.
- Harden secret persistence, firewall validation, recovery, and supported traffic modes.

## [v1.2.1] - 2026-08-20

- Preserve the Caddy bind-mount inode during configuration updates.
- Upgrade wg-easy to 15.4.0 and update its authentication check.

## [v1.2.0] - 2026-08-19

- Add production hardening, backup and restore, release contracts, and QEMU validation.
- Add configurable internal domains and a documented service extension path.

## [v1.1.0] - 2026-08-08

- Fix the installer release reference, required collection, and wg-easy password policy.

## [v1.0.0] - 2026-08-06

- Publish the first tagged release with the public installer.

[v2.0.0]: https://github.com/NikitaS2001/vps-nook/compare/v1.3.2...v2.0.0
[v1.3.2]: https://github.com/NikitaS2001/ansible-zero-trust-vps/compare/v1.3.1...v1.3.2

[v1.3.1]: https://github.com/NikitaS2001/ansible-zero-trust-vps/compare/v1.3.0...v1.3.1

[v1.3.0]: https://github.com/NikitaS2001/ansible-zero-trust-vps/compare/v1.2.1...v1.3.0
[v1.2.1]: https://github.com/NikitaS2001/ansible-zero-trust-vps/compare/v1.2.0...v1.2.1
[v1.2.0]: https://github.com/NikitaS2001/ansible-zero-trust-vps/compare/v1.1.0...v1.2.0
[v1.1.0]: https://github.com/NikitaS2001/ansible-zero-trust-vps/compare/v1.0.0...v1.1.0
[v1.0.0]: https://github.com/NikitaS2001/ansible-zero-trust-vps/releases/tag/v1.0.0
