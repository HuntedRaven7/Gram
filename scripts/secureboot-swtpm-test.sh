#!/usr/bin/env bash
# Prove the signed-UKI unlock and the unknown-key PCR policy failure with OVMF
# and swtpm. Fixtures come from the Mjolnir image repo; see docs/secureboot-swtpm.md.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
disk="${DISK:-/tmp/gram-install-test.qcow2}"
work="${WORK:-/tmp/gram-secureboot-work}"
fixture_dir="${FIXTURE_DIR:-$root/tests/fixtures/secureboot}"
vars_enrolled="${OVMF_VARS_ENROLLED:-$fixture_dir/OVMF_VARS.enrolled.fd}"
uki_signed="${UKI_SIGNED:-$fixture_dir/uki-signed.efi}"
uki_unknown="${UKI_UNKNOWN:-$fixture_dir/uki-unknown.efi}"
log_signed="${LOG_SIGNED:-/tmp/gram-secureboot-signed.log}"
log_unknown="${LOG_UNKNOWN:-/tmp/gram-secureboot-unknown.log}"
log_signed_enroll="${LOG_SIGNED_ENROLL:-/tmp/gram-secureboot-signed-enroll.log}"
log_unknown_enroll="${LOG_UNKNOWN_ENROLL:-/tmp/gram-secureboot-unknown-enroll.log}"
boot_timeout="${BOOT_TIMEOUT:-600}"
swtpm_bin="${SWTPM:-swtpm}"
unlock_needle="${UNLOCK_NEEDLE:-MjolnirState: unlocked}"
pcr_needle="${PCR_NEEDLE:-PCR policy}"
unseal_fail_needle="${UNSEAL_FAIL_NEEDLE:-Failed to unseal}"
enroll_needle="${ENROLL_NEEDLE:-MjolnirState: PCR policy enrolled}"

blocked() {
  echo "SKIP: $*" >&2
  echo "Full contract: docs/secureboot-swtpm.md"
  exit 0
}

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

for tool in qemu-system-x86_64 qemu-img "$swtpm_bin" sudo losetup blkid mount find grep podman python3 systemd-repart; do
  command -v "$tool" >/dev/null 2>&1 || fail "missing tool: $tool"
done
sudo -n true 2>/dev/null || fail "passwordless sudo is required to mount the case ESP"

ovmf="${OVMF_CODE:-}"
if [ -z "$ovmf" ]; then
  for candidate in /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/OVMF/OVMF_CODE.fd \
    /usr/share/OVMF/OVMF_CODE.secboot.fd \
    /usr/share/edk2/ovmf/OVMF_CODE_4M.fd /usr/share/qemu/OVMF.fd; do
    [ -f "$candidate" ] && {
      ovmf="$candidate"
      break
    }
  done
fi
# Firmware is a harness prerequisite, not a missing image-side fixture: a
# missing OVMF must fail the job instead of silently skipping both cases.
[ -n "$ovmf" ] || fail "no OVMF_CODE firmware found on this host"
[ -s "$disk" ] || fail "missing installed disk: $disk (run scripts/vm-install-test.sh first)"
for fixture in "$vars_enrolled" "$uki_signed" "$uki_unknown"; do
  [ -s "$fixture" ] || blocked "missing image-side fixture: $fixture"
done

mkdir -p "$work"
kvm=()
if [ -w /dev/kvm ]; then
  kvm=(-enable-kvm)
fi

case_loops=()
case_mounts=()
# shellcheck disable=SC2329 # invoked by the EXIT trap
cleanup() {
  local pidfile mount loop
  for mount in "${case_mounts[@]:-}"; do
    [ -n "$mount" ] && sudo umount "$mount" 2>/dev/null || true
  done
  for loop in "${case_loops[@]:-}"; do
    [ -n "$loop" ] && sudo losetup -d "$loop" 2>/dev/null || true
  done
  for pidfile in "$work"/*/tpm/swtpm.pid; do
    [ -f "$pidfile" ] || continue
    kill "$(cat "$pidfile")" 2>/dev/null || true
  done
}
trap 'cleanup' EXIT

assert_present() {
  local log="$1" needle="$2" label="$3"
  if grep -aqF "$needle" "$log"; then
    echo "PASS: $label: '$needle'"
  else
    echo "FAIL: $label: missing '$needle'" >&2
    return 1
  fi
}

assert_absent() {
  local log="$1" needle="$2" label="$3"
  if grep -aqF "$needle" "$log"; then
    echo "FAIL: $label: unexpected '$needle'" >&2
    return 1
  fi
  echo "PASS: $label: absent '$needle'"
}

# Put the fixture UKI where systemd-boot will actually load it: bootc installs
# under EFI/Linux/bootc/, so overwrite every Linux UKI recursively and leave
# one loader entry pointing at the first one.
install_uki() {
  local case_work="$1" uki="$2"
  local raw="$case_work/disk.raw"
  local loop part mount first="" count
  loop=$(sudo losetup -f --show -P "$raw") || fail "cannot attach $raw"
  case_loops+=("$loop")
  part=""
  for p in "${loop}"p*; do
    [ -b "$p" ] || continue
    [ "$(sudo blkid -o value -s TYPE "$p" 2>/dev/null || true)" = "vfat" ] && {
      part="$p"
      break
    }
  done
  [ -n "$part" ] || fail "no ESP partition on $raw"
  mount="$case_work/esp"
  mkdir -p "$mount"
  sudo mount "$part" "$mount" || fail "cannot mount the case ESP"
  case_mounts+=("$mount")

  while IFS= read -r efi; do
    [ -n "$efi" ] || continue
    sudo install -Dm644 "$uki" "$efi" || fail "cannot install $uki on the case ESP"
    [ -n "$first" ] || first="${efi#"$mount"}"
  done < <(sudo find "$mount/EFI/Linux" -type f -name '*.efi' | sort)
  [ -n "$first" ] || fail "case ESP has no Linux UKI to replace"

  sudo rm -f "$mount/loader/entries"/*.conf
  printf 'title Gram fixture\nefi %s\n' "$first" |
    sudo tee "$mount/loader/entries/99-gram-fixture.conf" >/dev/null
  count=$(sudo find "$mount/EFI/Linux" -type f -name '*.efi' | wc -l)
  [ "$count" -ge 1 ] || fail "case ESP has no UKIs after installing $uki"

  sudo umount "$mount" || fail "cannot unmount the case ESP"
  sudo losetup -d "$loop" || fail "cannot detach $loop"
  case_mounts=("${case_mounts[@]/$mount/}")
  case_loops=("${case_loops[@]/$loop/}")
}

# Guest repart runs after switch-root, too late for the initramfs cryptsetup
# that needs MjolnirState. Create the empty-key LUKS2 partition on the host
# from the image's own repart.d definition, as Mjolnir's boot harness does.
provision_state() {
  local case_work="$1"
  local raw="$case_work/disk.raw" defs="$case_work/repart-state"
  local image cid loop
  image=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["image"])' \
    "$root/tests/ci-install.json") || fail "cannot read image from tests/ci-install.json"
  mkdir -p "$defs"
  podman pull "$image" >/dev/null || fail "cannot pull $image"
  cid=$(podman create --name "gram-sb-src-${case_work##*/}" "$image" true) ||
    fail "cannot create a container from $image"
  if ! podman cp "$cid:/usr/lib/repart.d/20-mjolnir-state.conf" "$defs/"; then
    podman rm -f "$cid" >/dev/null || true
    fail "cannot copy the image's MjolnirState definition"
  fi
  podman rm -f "$cid" >/dev/null || true

  # bootc grows the root across the whole install disk, so there is no free
  # space for repart. Grow the throwaway raw copy by 8G to make room; the
  # original installed disk is untouched.
  qemu-img resize -f raw "$raw" +8G >/dev/null || fail "cannot grow $raw for repart"
  loop=$(sudo losetup -f --show -P "$raw") || fail "cannot attach $raw for repart"
  if ! sudo systemd-repart --definitions="$defs" --dry-run=no --discard=no "$loop"; then
    sudo losetup -d "$loop" 2>/dev/null || true
    fail "systemd-repart could not provision MjolnirState"
  fi
  sudo losetup -d "$loop" || fail "cannot detach $loop after repart"
}

start_swtpm() {
  local tpm_dir="$1" old
  mkdir -p "$tpm_dir"
  if [ -f "$tpm_dir/swtpm.pid" ]; then
    old=$(cat "$tpm_dir/swtpm.pid")
    if kill -0 "$old" 2>/dev/null; then
      cmd=$(tr '\0' ' ' <"/proc/$old/cmdline" 2>/dev/null || true)
      case "$cmd" in
      *swtpm*) kill "$old" 2>/dev/null || true ;;
      esac
    fi
  fi
  rm -f "$tpm_dir/swtpm.pid" "$tpm_dir/swtpm-sock"
  "$swtpm_bin" socket \
    --tpmstate "dir=$tpm_dir" \
    --ctrl "type=unixio,path=$tpm_dir/swtpm-sock" \
    --pid "file=$tpm_dir/swtpm.pid" \
    --tpm2 --daemon
  local ready=0
  for _ in $(seq 1 50); do
    [ -S "$tpm_dir/swtpm-sock" ] && {
      ready=1
      break
    }
    sleep 0.1
  done
  [ "$ready" -eq 1 ] || fail "swtpm socket did not appear in $tpm_dir"
}

# Boot until the terminal needle appears, then stop the guest. The swtpm and
# the disk stay alive across both boots of a case so enrollment can be proved
# and the same TPM slot can then succeed or fail.
boot_until() {
  local case_work="$1" log="$2" needle="$3" enroll="$4"
  local tpm_dir="$case_work/tpm" pid ok=0
  local smbios=()
  start_swtpm "$tpm_dir"
  if [ "$enroll" -eq 1 ]; then
    smbios=(-smbios "type=11,value=io.systemd.credential:mjolnir.enroll=1")
  fi

  : >"$log"
  qemu-system-x86_64 "${kvm[@]}" \
    -m 4096 -smp 2 -nographic \
    -drive "if=pflash,format=raw,unit=0,file=$ovmf,readonly=on" \
    -drive "if=pflash,format=raw,unit=1,file=$case_work/vars.fd" \
    -chardev "socket,id=chrtpm,path=$tpm_dir/swtpm-sock" \
    -tpmdev emulator,id=tpm0,chardev=chrtpm \
    -device tpm-tis,tpmdev=tpm0 \
    -drive "file=$case_work/disk.raw,if=virtio,format=raw" \
    -netdev user,id=net0 -device virtio-net-pci,netdev=net0 \
    "${smbios[@]}" \
    -serial mon:stdio >"$log" 2>&1 &
  pid=$!

  for _ in $(seq 1 $((boot_timeout * 2))); do
    grep -aqF "$needle" "$log" && {
      ok=1
      break
    }
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.5
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  [ "$ok" -eq 1 ] || fail "timed out waiting for '$needle' in $log"
}

run_case() {
  local case="$1" target_uki="$2" log="$3" enroll_log="$4"
  local case_work="$work/$case"

  rm -rf "$case_work"
  mkdir -p "$case_work"
  qemu-img convert -f qcow2 -O raw "$disk" "$case_work/disk.raw" ||
    fail "cannot convert $disk for $case"
  provision_state "$case_work"
  cp "$vars_enrolled" "$case_work/vars.fd"

  # Enrollment boot binds the TPM slot and wipes the empty passphrase slot.
  install_uki "$case_work" "$uki_signed"
  boot_until "$case_work" "$enroll_log" "$enroll_needle" 1
  assert_present "$enroll_log" "$enroll_needle" "$case-enroll"

  # Verification boot uses the case's UKI against the now bound slot.
  install_uki "$case_work" "$target_uki"
  if [ "$case" = signed ]; then
    boot_until "$case_work" "$log" "$unlock_needle" 0
    assert_present "$log" "$unlock_needle" "$case" || status=1
    assert_absent "$log" "$unseal_fail_needle" "$case" || status=1
  else
    boot_until "$case_work" "$log" "$unseal_fail_needle" 0
    assert_present "$log" "$pcr_needle" "$case" || status=1
    assert_present "$log" "$unseal_fail_needle" "$case" || status=1
    assert_absent "$log" "$unlock_needle" "$case" || status=1
  fi
  echo "serial log: $log"
}

status=0
run_case signed "$uki_signed" "$log_signed" "$log_signed_enroll" || status=1
run_case unknown "$uki_unknown" "$log_unknown" "$log_unknown_enroll" || status=1
exit "$status"
