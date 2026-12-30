#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Lukáš Ježek <https://github.com/jezeklu>
# In a VM: server role, then a real install with the systemd unit.
set -eux
sudo loginctl enable-linger "$(id -un)"
# The seed server of tests/vm.sh on the host of QEMU stays up during the test. The same host answers
# on 20222 too, through the SSH forward, which must stay blocked.
PODS_ALLOW="allowed.internal.example:20280"
export PODS_ALLOW
tests/server.sh
# install takes Orca from the releases tests/vm.sh sent, like tests/server.sh did.
XDG_CACHE_HOME=$HOME/.cache/orca-pods-test
export XDG_CACHE_HOME
cfg=$PWD/.local/vm-server.env
sec=$PWD/.local/vm-secrets
mkdir -p "$sec"
cat >"$cfg" <<CFG
PODS_INSTANCE=server-test
PODS_STORE="$PWD/.local"
PODS_PORT=16769
PODS_PULL=0
PODS_SECRETS_DIR="$sec"
PODS_ALLOW="$PODS_ALLOW"
CFG
# The unit reads only the settings file.
[ -z "${PODS_CONTAINERS:-}" ] || echo "PODS_CONTAINERS=$PODS_CONTAINERS" >>"$cfg"
export PODS_CONFIG="$cfg"
./op-server.sh install
[ "$(systemctl --user is-enabled orca-pods-server-test.service)" = enabled ]
for kind in github git env ca; do [ -d "$sec/$kind" ]; done
[ "$(systemctl --user is-active orca-pods-server-test.service)" = active ]
grep -qx 'KillMode=mixed' "$HOME/.config/systemd/user/orca-pods-server-test.service"
# The pull service ran successfully before the server. Not from its journal: journald does not
# always file the one line of a process that exits right away under the unit.
[ "$(systemctl --user is-active pull-orca-pods.service)" = active ]
[ "$(systemctl --user show -p Result --value pull-orca-pods.service)" = success ]
pulled=$(systemctl --user show -p ActiveEnterTimestampMonotonic --value pull-orca-pods.service)
started=$(systemctl --user show -p InactiveExitTimestampMonotonic --value orca-pods-server-test.service)
[ "$pulled" -gt 0 ]
[ "$pulled" -le "$started" ]
# PODS_PULL=0 keeps the image, the same run by hand.
[ "$(./op-server.sh pull-all)" = "=== server-test
PODS_PULL=0, skipped." ]
systemctl --user stop orca-pods-server-test.service
PODS_SOURCED=1 sh -c '. ./op-server.sh; prepare_store; ! running'
systemctl --user start orca-pods-server-test.service
systemctl --user is-active orca-pods-server-test.service
st=$(./op-server.sh status 2>&1)
printf '%s\n' "$st"
# A warning of the start under systemd must show in status.
[ ! -s .local/proc-warning ] || printf '%s\n' "$st" | grep -q '^WARNING: this kernel'
# What a CI log needs to tell why Orca does not answer. Pairing codes and tokens stay out.
server_diag() {
  set +e
  systemctl --user status --no-pager -n 0 orca-pods-server-test.service
  journalctl --user -u orca-pods-server-test.service --no-pager | tail -n 60
  PODS_SOURCED=1 sh -c '. ./op-server.sh; prepare_store; pod logs --tail 60 orca-pods-server' 2>&1
  ./op-server.sh shell -- sh -c 'ss -ltnp
    curl -sS -m 5 -o /dev/null -w "port in the container: %{http_code}\n" http://127.0.0.1:6768/
    ps -eo pid,ppid,stat,etime,args
    ls -la ~/.config/orca
    cat ~/.config/orca/orcad.lock
    tail -n 80 /tmp/orca-serve/serve.log' </dev/null 2>&1 | grep -v -i -e 'orca://' -e pairing -e token
  set -e
}
# Orca takes a moment after the unit reports active.
for _ in $(seq 60); do
  curl -sS -m 3 -o /dev/null http://127.0.0.1:16769/ 2>/dev/null && break
  sleep 2
done
if ! curl -sS -m 10 -o /dev/null -w 'port from the host: %{http_code}\n' http://127.0.0.1:16769/; then
  server_diag
  echo "FAIL  Orca does not answer on the port after a restart through the unit"
  exit 1
fi
printf '%s\n' "$st" | grep -qx '  Allowed   allowed.internal.example:20280 at 10.0.2.2'
./op-server.sh shell -- curl -sS -m 6 -o /dev/null http://allowed.internal.example:20280/ </dev/null
echo "OK    the allowed target by name"
if ./op-server.sh shell -- timeout 8 bash -c 'exec 3<>/dev/tcp/10.0.2.2/20222' </dev/null 2>/dev/null; then
  echo "FAIL  another port of the allowed address is open"; exit 1
fi
echo "OK    another port of the allowed address blocked"
# The service follows the network of the host: an address event stands for a VPN, /etc/hosts for its DNS.
watch=refresh-orca-pods-server-test.service
[ "$(systemctl --user is-enabled "$watch")" = enabled ]
[ "$(systemctl --user is-active "$watch")" = active ]
[ "$(PODS_SOURCED=1 sh -c '. ./op-server.sh; installed_instances | wc -l')" = 1 ]
server_id() { PODS_SOURCED=1 sh -c '. ./op-server.sh; pod container inspect --format "{{.Id}} {{.State.StartedAt}}" orca-pods-server'; }
wait_status() { # line of status
  for _ in $(seq 45); do
    ! ./op-server.sh status 2>&1 | grep -q "^  $1" || return 0
    sleep 1
  done
  journalctl --user -u "$watch" | tail -n 40
  echo "FAIL  no '$1' after a network change"; return 1
}
before=$(server_id)
# Past the tries after the start, so only the event can be the reason.
sleep 40
sudo sed -i '/allowed.internal.example/d' /etc/hosts
sudo ip addr add 203.0.113.8/32 dev pods-public
wait_status 'Blocked   allowed.internal.example:20280'
if ./op-server.sh shell -- curl -sS -m 6 -o /dev/null http://10.0.2.2:20280/ </dev/null; then
  echo "FAIL  the target is open after its name is gone"; exit 1
fi
# DNS that comes after the address.
sudo ip addr del 203.0.113.8/32 dev pods-public
sleep 8
echo "10.0.2.2 allowed.internal.example" | sudo tee -a /etc/hosts >/dev/null
wait_status 'Allowed   allowed.internal.example:20280 at 10.0.2.2'
./op-server.sh shell -- curl -sS -m 6 -o /dev/null http://allowed.internal.example:20280/ </dev/null
[ "$(server_id)" = "$before" ]
echo "OK    the service closes and opens the target after network changes, the server kept running"
systemctl --user stop orca-pods-server-test.service
[ "$(systemctl --user is-active "$watch")" = inactive ]
./op-server.sh uninstall
[ ! -e "$HOME/.config/systemd/user/$watch" ]
[ ! -e "$HOME/.config/systemd/user/orca-pods-server-test.service" ]
[ ! -e "$HOME/.config/systemd/user/pull-orca-pods.service" ]
echo "RESULT systemd: all OK"
