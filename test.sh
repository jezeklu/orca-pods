#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Lukáš Ježek <https://github.com/jezeklu>
# All local tests, no GitHub Actions needed. Run only code you have reviewed.
#   ./test.sh            unit tests, distributions in containers, isolation tests on this machine
#   ./test.sh unit       unit tests only, also run in a container without Podman
#   ./test.sh vm [distro…]  isolation tests in a VM, Fedora without an argument; needs QEMU
#   ./test.sh server     server role on this machine: builds the image and runs isolation tests
#   ./test.sh vm-server [distro…]  the same in a VM, including the server role; takes longer
#   ./test.sh clean      remove test images, VMs and Orca releases, leave other images alone
# Downloaded images and Orca releases stay for the next run. Fresh ones come after ./test.sh clean.
set -eu
cd "$(dirname "$(readlink -f "$0")")"
case "${1:-}" in
  unit) tests/unit.sh ;;
  vm) shift; tests/vm.sh "$@" ;;
  vm-server) shift; PODS_VM_SERVER=1 tests/vm.sh "$@" ;;
  server) shift; tests/server.sh "$@" ;;
  clean) tests/distro.sh clean; tests/vm.sh clean; ./dev.sh clean; tests/server.sh clean ;;
  "") tests/unit.sh; tests/distro.sh; ./dev.sh build; ./dev.sh test ;;
  *) echo "Usage: $0 [unit|vm [distro…]|vm-server [distro…]|server|clean]" >&2; exit 1 ;;
esac
