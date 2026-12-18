#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Lukáš Ježek <https://github.com/jezeklu>
# Isolation tests in a full QEMU VM: systemd, SELinux, AppArmor and rootless runs on the given distribution.
# Needs only the QEMU package and /dev/kvm. Everything else stays in .local/vm, nothing is installed.
#   tests/vm.sh [fedora|debian|ubuntu|archlinux…]   Fedora without an argument, Ubuntu is LTS 26.04
#   tests/vm.sh clean                               remove VMs and downloaded images
#   PODS_VM_SERVER=1 tests/vm.sh …                  also the server role and its systemd unit
#   PODS_VM_SERVER=1 PODS_CONTAINERS=1 tests/vm.sh …  the server role with containers inside, the VM adds
#                                                    the range doctor prints
# Settings:
#   PODS_VM_DISK=20G, PODS_VM_MEMORY=4G, PODS_VM_CPUS=2  size of the VM
#   PODS_VM_DIR=/path                                    VMs and images elsewhere, default .local/vm
#   PODS_VM_KEEP=1                                       keep the VM running after the test for manual work
# The VM is deleted after the test, the downloaded image stays for the next run.
set -eu
cd "$(dirname "$(readlink -f "$0")")/.."
VM=${PODS_VM_DIR:-$PWD/.local/vm}
DISK=${PODS_VM_DISK:-20G}
MEMORY=${PODS_VM_MEMORY:-4G}
CPUS=${PODS_VM_CPUS:-2}
KEEP=${PODS_VM_KEEP:-0}
case "$DISK" in *[!0-9GM]*|[!1-9]*|*[0-9]) echo "PODS_VM_DISK is a size such as 40G." >&2; exit 1 ;; esac
case "$MEMORY" in *[!0-9GM]*|[!1-9]*|*[0-9]) echo "PODS_VM_MEMORY is a size such as 8G." >&2; exit 1 ;; esac
case "$CPUS" in *[!0-9]*|[!1-9]*) echo "PODS_VM_CPUS is a number such as 4." >&2; exit 1 ;; esac
case "$VM" in /*) ;; *) echo "PODS_VM_DIR must be an absolute path." >&2; exit 1 ;; esac
case "$KEEP" in 0|1) ;; *) echo "PODS_VM_KEEP is 0 or 1." >&2; exit 1 ;; esac
case "${PODS_CONTAINERS:-}" in
  "") ;;
  1) [ -n "${PODS_VM_SERVER:-}" ] || { echo "PODS_CONTAINERS=1 needs PODS_VM_SERVER=1." >&2; exit 1; } ;;
  *) echo "PODS_CONTAINERS is 1 or empty." >&2; exit 1 ;;
esac
SSH_PORT=20222
SEED_PORT=20280
# The Orca releases of tests/server.sh, shared with it and sent into every VM of the server role.
ORCA_TEST_CACHE=${XDG_CACHE_HOME:-$HOME/.cache}/orca-pods-test

if [ "${1:-}" = clean ]; then
  rm -rf "$VM"
  echo "VMs and their images removed."
  exit 0
fi
for tool in qemu-system-x86_64 qemu-img python3 ssh ssh-keygen; do
  command -v "$tool" >/dev/null || { echo "$tool is missing." >&2; exit 1; }
done
[ -w /dev/kvm ] || { echo "No access to /dev/kvm." >&2; exit 1; }

image_url() {
  case "$1" in
    fedora)
      dir=https://download.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/x86_64/images/
      file=$(curl -fsSL "$dir" | grep -o 'Fedora-Cloud-Base-Generic-[^"]*\.qcow2' | head -n 1)
      echo "$dir$file" ;;
    debian) echo https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2 ;;
    ubuntu) echo https://cloud-images.ubuntu.com/releases/26.04/release/ubuntu-26.04-server-cloudimg-amd64.img ;;
    archlinux) echo https://geo.mirror.pkgbuild.com/images/latest/Arch-Linux-x86_64-cloudimg.qcow2 ;;
    *) echo "Unknown distribution $1." >&2; return 1 ;;
  esac
}

inner='
set -eux
cd repo
# Both roles: the client adds gocryptfs, the server git and systemd, and not every image has git.
client=$(sh op-client.sh packages)
server=$(sh op-server.sh packages)
. /etc/os-release
echo "$PRETTY_NAME, kernel $(uname -r), SELinux: $(getenforce 2>/dev/null || echo no)"
echo "$(nproc) CPUs, $(free -g | awk '\''/^Mem:/ { print $2 }'\'')G memory, disk: $(df -h / | awk '\''NR == 2 { print $2 }'\'')"
case "$ID" in
  # A new kernel would drop the modules of the running one, the bridge needs them.
  arch)
    sudo pacman -Syu --noconfirm --ignore linux >/dev/null
    eval "$client --noconfirm python" >/dev/null
    eval "$server --noconfirm" >/dev/null ;;
  fedora) eval "$client python3 -y"; eval "$server -y" ;;
  *) sudo apt-get -qq update; eval "$client python3 -y"; eval "$server -y" ;;
esac
grep -q "^$(id -un):" /etc/subuid ||
  sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 "$(id -un)"
if [ "${PODS_CONTAINERS:-}" = 1 ]; then
  # The command doctor prints, run the way the maintainer runs it, then the running map grows.
  add=$(PODS_CONFIG=/dev/null sh op-server.sh doctor 2>&1 | sed -n "s/^ *sudo usermod /usermod /p")
  [ -n "$add" ] && eval "sudo $add"
  podman system migrate
  PODS_CONFIG=/dev/null sh op-server.sh doctor
fi
# A public address of the host, which the drop list of private ranges does not cover.
sudo ip link add pods-public type dummy
sudo ip addr add 203.0.113.7/32 dev pods-public
sudo ip link set pods-public up
sudo sh -c "python3 -m http.server 443 --bind 203.0.113.7 </dev/null >/dev/null 2>&1 &"
# The user manager started before the packages, it has to pick up the session bus.
sudo systemctl restart "user@$(id -u).service"
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
if [ -n "${PODS_VM_SERVER:-}" ]; then
  # An internal target for PODS_ALLOW: the host of QEMU, a private address the firewall otherwise drops.
  echo "10.0.2.2 allowed.internal.example" | sudo tee -a /etc/hosts >/dev/null
  df -h / | tail -n 1
  sh tests/vm-server.sh || {
    df -h / | tail -n 1
    sudo dmesg | grep -i "apparmor.*denied" | tail -n 12 || true
    sudo aa-status 2>/dev/null | grep -E "pasta|passt|podman|crun|runc" || true
    exit 1
  }
else
  ./dev.sh build
  ./dev.sh test
fi
'

vm_ssh() {
  ssh -i "$dir/key" -p "$SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o LogLevel=ERROR -o ConnectTimeout=5 pods@127.0.0.1 "$@"
}

stop_vm() {
  for pid in $qemu $seed; do kill "$pid" 2>/dev/null || true; done
  wait 2>/dev/null || true
  du -sh "$dir" "$VM/images" 2>/dev/null || true
  rm -rf "$dir"
}

run_vm() {
  distro=$1
  qemu=""; seed=""
  trap stop_vm EXIT
  trap 'exit 130' INT TERM
  dir=$VM/run-$distro
  base=$VM/images/$distro.qcow2
  mkdir -p "$VM/images"
  if [ ! -f "$base" ]; then
    url=$(image_url "$distro")
    curl -fL --retry 3 -o "$base.part" "$url"
    mv "$base.part" "$base"
  fi
  rm -rf "$dir"
  mkdir -p "$dir/seed"
  ssh-keygen -q -t ed25519 -N '' -f "$dir/key"
  echo "instance-id: pods-$distro" >"$dir/seed/meta-data"
  cat >"$dir/seed/user-data" <<CFG
#cloud-config
users:
  - name: pods
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    ssh_authorized_keys: ["$(cat "$dir/key.pub")"]
CFG
  python3 -m http.server --bind 127.0.0.1 --directory "$dir/seed" "$SEED_PORT" >/dev/null 2>&1 &
  seed=$!
  qemu-img create -q -f qcow2 -b "$base" -F qcow2 "$dir/disk.qcow2" "$DISK"
  qemu-system-x86_64 -enable-kvm -cpu host -smp "$CPUS" -m "$MEMORY" -display none \
    -serial "file:$dir/console.log" \
    -drive "file=$dir/disk.qcow2,if=virtio" \
    -netdev "user,id=n,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22" -device virtio-net-pci,netdev=n \
    -smbios "type=1,serial=ds=nocloud;s=http://10.0.2.2:$SEED_PORT/" &
  qemu=$!

  try=0
  until vm_ssh true 2>/dev/null; do
    try=$((try + 1))
    if [ "$try" -gt 60 ]; then
      echo "The VM did not boot, end of the console:"; tail -n 20 "$dir/console.log"
      return 1
    fi
    sleep 5
  done
  vm_ssh 'cloud-init status --wait >/dev/null 2>&1 || true'
  # Only files git knows, client.env and .local must not get into the VM.
  git ls-files -z --cached --others --exclude-standard \
    | tar c --null -T - \
    | vm_ssh 'mkdir -p repo && tar x -C repo'
  if [ -n "${PODS_VM_SERVER:-}" ] && [ -d "$ORCA_TEST_CACHE" ]; then
    tar c -C "$ORCA_TEST_CACHE" . | vm_ssh 'mkdir -p .cache/orca-pods-test && tar x -C .cache/orca-pods-test'
  fi
  rc=0
  { [ -z "${PODS_VM_SERVER:-}" ] || echo "export PODS_VM_SERVER=1"
    [ -z "${PODS_CONTAINERS:-}" ] || echo "export PODS_CONTAINERS=1"
    printf '%s' "$inner"; } | vm_ssh bash -s || rc=$?
  if [ "$KEEP" = 1 ]; then
    echo "The VM keeps running. Log in with: ssh -i $dir/key -p $SSH_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null pods@127.0.0.1"
    echo "It is deleted when it shuts down or on Ctrl-C."
    wait "$qemu" || true
  fi
  return "$rc"
}

# Downloaded and checked once here instead of in every VM. The host only hashes them, as op-server does.
if [ -n "${PODS_VM_SERVER:-}" ]; then
  for version in 1.4.241 ""; do
    PODS_CONFIG=/dev/null PODS_STORE=$PWD/.local PODS_INSTANCE=server-test XDG_CACHE_HOME=$ORCA_TEST_CACHE \
      PODS_SOURCED=1 sh -c '. ./op-server.sh; orca_cached "$1"' sh "$version" \
      || echo "WARNING: Orca ${version:-latest} is not in the cache, the VM downloads it itself."
  done
fi

fails=0
[ "$#" -gt 0 ] || set -- fedora
for distro in "$@"; do
  echo "=== $distro"
  rc=0
  (run_vm "$distro") || rc=$?
  if [ "$rc" -eq 0 ]; then echo "OK    $distro"; else echo "FAIL  $distro"; fails=$((fails + 1)); fi
done
if [ "$fails" -ne 0 ]; then echo "RESULT VM: $fails failed"; exit 1; fi
echo "RESULT VM: all OK"
