dev_image := "localhost/gram-devtool:local"

# Build the UEFI live ISO with the pinned toolchain from .devcontainer.
build-iso:
    #!/usr/bin/env bash
    set -euo pipefail
    podman build -t {{dev_image}} -f .devcontainer/Dockerfile .
    sock="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/podman/podman.sock"
    if [[ ! -S "$sock" ]]; then
      echo "start the user socket: systemctl --user enable --now podman.socket" >&2
      exit 1
    fi
    podman run --rm --security-opt label=disable \
      -v "$sock:/run/podman/podman.sock:z" \
      -v "{{justfile_directory()}}:/work:z" \
      -w /work \
      {{dev_image}} ./scripts/build-iso.sh
