# Gram task routing

Read `AGENTS.md` first. This file points to the right document and check for the task in front of you. Do not load everything at once.

| Task | Load | Gate |
| --- | --- | --- |
| Change Zig code | `AGENTS.md` module boundaries | `zig build`, `zig build test`, `zig fmt --check src build.zig`, dry-run goldens |
| Add or change an install action | `src/plan.zig`, `src/execute.zig` | Dry-run golden and a behavior test in `src/tests.zig` |
| Add a profile field | `src/profile.zig`, `README.md` | Both goldens; state that image behavior is unchanged |
| Change config schema | `src/config.zig`, `tests/*.json` | Fuzz test and secret-redaction test |
| Change WiFi or persistence | `src/execute.zig` | Full-install test if state partition behavior changes |
| Change the ISO | `scripts/build-iso.sh`, `iso/gram-installer.service` | `scripts/vm-test.sh` in QEMU with OVMF |
| Run a VM test | `scripts/vm-test.sh` | Serial log contains the installer service start |
| Build an ISO in the pinned toolchain | `just build-iso` | `dist/gram-installer-amd64.iso` exists; uses `.devcontainer/Dockerfile` |
| Run a full install | `scripts/vm-install-test.sh`, `scripts/check-boot-log.sh` | Install log and target boot log both pass; `tests/check-boot-log-fixtures.sh` proves the assertions catch bad logs |
| Debug CI | `.github/workflows/ci.yml` | `zizmor .github/workflows`, then `gh run list --repo HuntedRaven7/Gram --limit 5` |
| Lint shell | `scripts/*.sh` | `shellcheck` and `shfmt -i 2 -d` |
| Review secrets handling | `SECURITY.md`, `src/tests.zig` | `gitleaks git . --config .gitleaks.toml`, secret-redaction test |
| Cut a release | `.github/workflows/iso.yml` | Tag run uploads ISO, checksums, and provenance |

Mjolnir's firstboot wizard waits for input on the harness serial console, so `multi-user.target` is not reached and the enabled `mjolnir-boot-report.service` never prints bootc status JSON. Assert the pinned digest from the install log instead. `scripts/check-boot-log.sh` allows four named failed units as harness, shell-free-image, or composefs-root artifacts, including Grow Root File System (composefs root is not backed by a block device; repart already sized the partitions), and warns for each; every other failed unit still fails the run.

The Secure Boot harness needs a 56G install disk (repart needs 49.9G) and provisions `MjolnirState` on the host from the pinned image's `repart.d` definition before booting; guest repart is too late for initramfs cryptsetup. Each case first boots with the signed fixture and `mjolnir.enroll` to bind the TPM slot, then boots with its own UKI to assert unlock or failure. `guestfish` is not used: convert the qcow2 to raw, mount the ESP through a loop device with passwordless sudo, and overwrite every Linux UKI. Full contract: `docs/secureboot-swtpm.md`.

## Checklist for every PR

1. State SCOPE, GOAL, and OUT OF SCOPE in the PR body.
2. Run the local checks from the task row.
3. If a check cannot run locally, say so in the PR body and name the missing artifact.
4. Never claim a full install or Secure Boot result from a stubbed harness.
5. Push to `origin`. Read back CI state before reporting done.
