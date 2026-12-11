# Issue 8 credential transport and join token freshness

This document closes the decision gate in issue 8 before code lands. Gram carries Mjolnir provisioning credentials into the installed system. The open question is who supplies a join token that is still valid at first boot.

## Decision

Provisioning obtains a fresh token. Gram reads the supplied credentials and encrypts them as TPM2-sealed systemd-stub companion credentials on the installed ESP. Gram does not call Varlink and does not mint or refresh tokens.

The decision is resolved from available evidence. Reversing it requires a Mjolnir change, so that path stays out of scope for issue 8.

## Current change: Gram side only

This change writes each supplied credential to `<ESP>/loader/credentials/<name>.cred`. Gram runs `systemd-creds encrypt --name=<name> --with-key=tpm2 --tpm2-public-key=<pcrpkey>` for each name and reads `.pcrpkey` from the installed UKI under `EFI/Linux/bootc`. All six names are optional at install time. A missing name warns and continues. A supplied name must validate. Gram stages nothing for Muramasa. This change does not make a worker join on first boot, and it does not close issue 8.

systemd-stub loads `.cred` files from `loader/credentials/` on the ESP and decrypts them into system credentials when the PCR policy matches. Mjolnir units use `ImportCredential=<name>` with bare names. After decryption those imports find the staged values in `$CREDENTIALS_DIRECTORY`. This path replaces an earlier plan to write plaintext files into `MjolnirState`. Mjolnir has no reader for a persisted path, so a state-partition copy would stay a recovery file for an operator.

The image-side gap is now the first-boot proof. Mjolnir owns its unit bindings and Gram adds none. Issue 8 stays open until a signed first boot imports a staged credential.

## Evidence

Mjolnir `docs/PROVISIONING.md` lists the required credentials and says join credentials are required on workers and ignored on the control plane. Its first boot sequence has `mjolnir-join.service` run `kubeadm join` with the token.

Mjolnir `src/mjolnir.c` lines 123 to 146 implement `cmd_join`. It reads `role`, `join-token`, `ca-cert-hash` and `control-plane-endpoint` from `$CREDENTIALS_DIRECTORY` or `/run/credentials/mjolnir/`, falls back to `/run/credentials/@system/`, and execs `/usr/bin/kubeadm join`. It makes no Varlink call.

Mjolnir `plugins/console/src/fleet.c` implements `io.mjolnir.Fleet.RotateJoinToken`. It runs `/usr/bin/kubeadm token create --print-join-command`, accepts only `role=control-plane`, and returns a `joinCommand`. `plugins/console/README.md` marks `RotateJoinToken` as privileged.

Mjolnir `plugins/console/mission.json` step `step-07-token` tells the operator to call `varlinkctl call https://CONTROLPLANE:1031/ws/services/io.mjolnir.Fleet io.mjolnir.Fleet.RotateJoinToken '{}'`. Its description says to create a fresh bootstrap token and update the provisioning credential on new workers. The documented flow assigns minting to the operator and delivery to provisioning.

Mjolnir `scripts/make-credentials.py` builds the credential directory on the provisioning host. It writes files as 0600 in a 0700 directory and prints only credential names.

Mjolnir `docs/PROVISIONING.md` shows the same encryption command for sealed reset credentials. It extracts `.pcrpkey` from the signed UKI with `objcopy` and runs `systemd-creds encrypt --name=<name> --with-key=tpm2 --tpm2-public-key=<pcrpkey>` to produce a `.cred` file. The public key is not a secret.

Mjolnir `docs/IMPERMANENCE.md` says `/run` and `/etc` are volatile and only an allowlist is reattached from the `MjolnirState` partition. A credential in `/run/credentials/@system/` cannot survive into installed state on its own.

Kubernetes `kubeadm token` reference says `kubeadm init` creates an initial token with a 24 hour TTL, `kubeadm token create --ttl` defaults to `24h0m0s`, and a token has the form `[a-z0-9]{6}.[a-z0-9]{16}`. The token value carries no expiry. Expiry is managed by `kubeadm token create --ttl` in the cluster, so Gram cannot judge freshness from the string it reads. This is inferred from the reference, which describes expiry as a property of the created token and not of the token format.

Gram `src/cli.zig` reads provisioning credentials only from credential sources. `src/verify.zig` reads named PE sections from the installed UKI. `src/execute.zig` mounts the state partition at `/mnt/gram-state` for WiFi persistence.

## Options considered

### Refresh through Varlink at first boot

A worker would call the control plane Varlink API before `kubeadm join` and use the returned join command. This does not work with the documented surface.

The only token method creates a new token and is restricted to the control plane. Every worker that calls it would mint a new cluster token and could invalidate a token another worker is about to use. The method is privileged, and `plugins/console/README.md` tells operators to protect the client CA and audit calls.

The worker has no Varlink client credential. `varlink-httpd.tls.trust` is the CA the server uses to verify clients. `fleet-kubeconfig` is a Kubernetes service account kubeconfig used by `mjolnir-fleet publish`, not a TLS client certificate. No method exists that returns a token without creating one.

Gram runs from the live ISO at install time. The installed node has no Varlink endpoint until after its own boot. Gram cannot be the first boot Varlink caller even if a suitable method existed.

### Provisioning obtains the token later

Provisioning mints a token on the control plane shortly before first boot and passes it as the `join-token` credential. This matches `docs/PROVISIONING.md` and the mission runbook. Gram only transports, validates and seals the value. We chose this option.

## Consequences

A worker joins only when provisioning supplies a token that is still valid at first boot. Mint it with `kubeadm token create --print-join-command` close to first boot. For installs that sit in staging, pass a longer `--ttl` when the token is created.

Gram validates token format. It cannot validate freshness, because the expiry is not in the token string. Gram records credential names and command lines in its log. It never records a credential value.

A stale token makes `mjolnir-join.service` restart and fail. Recovery is an operator token rotation through `RotateJoinToken` followed by a new provisioning credential.

The encrypted companion credentials are bound to the public key in the signed UKI. A UKI built with another key cannot decrypt them. Mjolnir owns the unit bindings that import them. Issue 8 stays open until first boot is proven.

## Implementation plan

### Credential registry

Use one table as the source of truth for name, consumer and validator. Do not scatter name checks across the config, plan and execute modules.

| Name | Consumer | Install-time rule | Destination file on the ESP |
| --- | --- | --- | --- |
| `role` | `mjolnir-init`, `mjolnir-join`, fleet units | Stage when supplied | `loader/credentials/role.cred` |
| `join-token` | `mjolnir-join` | Stage when supplied | `loader/credentials/join-token.cred` |
| `ca-cert-hash` | `mjolnir-join` | Stage when supplied | `loader/credentials/ca-cert-hash.cred` |
| `control-plane-endpoint` | `mjolnir-join` | Stage when supplied | `loader/credentials/control-plane-endpoint.cred` |
| `varlink-httpd.tls.trust` | `varlink-httpd` | Stage when supplied | `loader/credentials/varlink-httpd.tls.trust.cred` |
| `fleet-kubeconfig` | `mjolnir-fleet-publish` | Stage when supplied | `loader/credentials/fleet-kubeconfig.cred` |

Issue 8 names all six values as needed, but a normal install supplies none of them. Gram cannot enforce the worker join requirement at install time because the role comes from the installed image. Every name is therefore optional at install time. A missing name warns and stages nothing. A supplied name must pass validation or the install fails before the disk wipe. Muramasa keeps its own credential set. Read and write none of these names on the Muramasa profile path.

### Paths and modes

Read each name from the first existing file in this order: `$CREDENTIALS_DIRECTORY/<name>`, `/run/credentials/gram.service/<name>`, `/run/credentials/@system/<name>`. Trim trailing whitespace and the trailing newline. Accept no JSON keys and no CLI flags for these names, so a value cannot land in `install.json` inside the ISO.

The plan appends one `stage_credentials` action only when at least one value was staged, after bootc install and before verification. The action carries the values and the target disk.

Mount the partition labeled `EFI-SYSTEM` on the target disk read-write at `/mnt/gram-esp-credentials`. Create `/mnt/gram-esp-credentials/loader/credentials`. Read `.pcrpkey` from the installed UKI under `EFI/Linux/bootc` and write it to `/run/gram-pcrpkey.pem` with mode 0600.

For each credential, write the plaintext to `/run/gram-credential-<name>.plaintext` with mode 0600. Run `systemd-creds encrypt --name=<name> --with-key=tpm2 --tpm2-public-key=/run/gram-pcrpkey.pem <plaintext> <ESP>/loader/credentials/<name>.cred`. Delete each plaintext file after its command, even when the command fails. Unmount the ESP and remove the /run files when staging ends. No plaintext reaches the live root, the image, the ISO squashfs, process arguments, or logs.

A dry run prints the label and the six encryption commands. It creates no files and mounts no disk.

### Validation

Validate at credential ingestion and pass typed values to the plan. The plan then carries no validation branches.

- `role` is exactly `control-plane` or `worker`.
- `join-token` matches `[a-z0-9]{6}.[a-z0-9]{16}` as documented by `kubeadm token`.
- `ca-cert-hash` starts with `sha256:` followed by at least 32 hex characters, matching `make-credentials.py`. Warn when the hash is shorter than 64 hex characters, which is what kubeadm prints.
- `control-plane-endpoint` matches `^[^:\s]+:\d{1,5}$` and its port is in 1 through 65535, matching `make-credentials.py`.
- `varlink-httpd.tls.trust` contains a PEM BEGIN and END CERTIFICATE pair and is at most 65536 bytes.
- `fleet-kubeconfig` is at most 1048576 bytes, the read cap in `fleet.c`, and contains `apiVersion:`, `kind: Config`, `clusters:`, `contexts:` and `users:`.

Fail the install before the disk wipe when a supplied credential is invalid. Name the credential in the error. Never print its value. Any credential that is missing produces a warning and no file.

### Tests

Add a validator test for each row in the registry. Extend the dry run to print credential names and encryption commands only. Add assertions that all six names produce `systemd-creds encrypt` commands with `.cred` destinations, that no credential value appears in any argv or output, and that no `persist_credentials` action remains. Add a PE fixture that reads `.pcrpkey` from a signed UKI alongside `.cmdline`. In a full install, check that the six `.cred` files exist on the ESP.
