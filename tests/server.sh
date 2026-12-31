#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Lukáš Ježek <https://github.com/jezeklu>
# Server role on this machine: image, isolation tests and a real Orca in the container.
#   tests/server.sh        everything
#   tests/server.sh image  build the image only
#   tests/server.sh e2e    real Orca in the container only, two versions from the cache of the host
#   tests/server.sh clean  remove the image, the data and the Orca releases of the test server
# Stores into .local/server-test and never touches a regular server.
set -eu
cd "$(dirname "$(readlink -f "$0")")/.."
PODS_CONFIG=/dev/null
PODS_STORE="$PWD/.local"
PODS_INSTANCE=server-test
PODS_PORT=16769
PODS_PUBLISH=16780
PODS_PULL=0
# Orca releases of the tests stay apart from the cache of a regular server. They are shared by every
# checkout and stay for the next run, ./test.sh clean removes them.
XDG_CACHE_HOME="${XDG_CACHE_HOME:-$HOME/.cache}/orca-pods-test"
export PODS_CONFIG PODS_STORE PODS_INSTANCE PODS_PORT PODS_PUBLISH PODS_PULL XDG_CACHE_HOME
ROLE=server
. lib/common.sh

require_user
prepare_store
if [ "${1:-}" = clean ]; then
  pod rmi -af >/dev/null 2>&1 || true
  # Files of the container belong to mapped users.
  pod unshare rm -rf "$STORE/home" "$STORE/state" "$STORE/test" "$PWD/.local/server-test-secrets" "$PWD/.local/server-test-secrets-other" \
    "$PWD/.local/server-test-src" "$PWD/.local/server-test-copy" "$XDG_CACHE_HOME"
  echo "Test server removed."
  exit 0
fi
pod build --security-opt label=disable --target server -t orca-pods .
pod image prune -f >/dev/null
pod images orca-pods
[ "${1:-}" != image ] || exit 0
if [ "${1:-}" != e2e ]; then
pod run --rm --read-only --security-opt label=disable orca-pods sh -ec '
  test "$(id -u dev)" = 30100
  test "$(getent passwd dev | cut -d: -f7)" = /bin/bash || { echo "FAIL  login shell of dev"; exit 1; }
  test -r /usr/share/bash-completion/bash_completion || { echo "FAIL  bash-completion missing"; exit 1; }
  for tool in git gh mc vim htop curl jq rg gcc make python3 uv mise node npm pnpm docker-compose claude codex opencode \
    Xvfb xauth dbus-launch ps tailscale tailscaled glab orca-update orca-restart orca-pair orca-devices orca-runtimes orca-skills orca-release orca-ca orca-healthchecks git-credential-pods git-ssh-pods; do
    command -v "$tool" >/dev/null || { echo "FAIL  missing $tool"; exit 1; }
  done
  node --version; pnpm --version; uv --version; mise --version; docker-compose version
  su dev -s /bin/bash -lc "case :\$PATH: in *:/home/dev/.local/bin:*/home/dev/.local/share/mise/shims:*/opt/node/bin:*) ;; *) echo \"FAIL  login shell PATH: \$PATH\"; exit 1 ;; esac"
'
pod run --rm -i --read-only --security-opt label=disable orca-pods sh <tests/server-image.sh
# The start of a nested server, without the larger map: the runtime directory, the marker and the wrapper.
nested_init() {
  pod rm -f orca-pods-image-test >/dev/null 2>&1 || true
  pod run -d --name orca-pods-image-test --security-opt label=disable --tmpfs /run \
    --cap-drop=all --cap-add=NET_ADMIN,SETUID,SETGID --device /dev/net/tun "$@" orca-pods >/dev/null
  # orca-server-init starts tailscaled after its own steps.
  for _ in $(seq 20); do pod exec --user dev orca-pods-image-test pgrep -x tailscaled >/dev/null 2>&1 && return; sleep 1; done
  echo "FAIL  tailscaled did not start"; exit 1
}
nested_init --env PODS_NESTED=1
out=$(pod exec --user dev orca-pods-image-test sh -c '
  stat -c "%U %a" /run/user/30100 /run/orca-pods/nested /run/user
  podman --version >/dev/null && echo ran
  stat -c "%U %a" /run/user/30100/podman ~/.local/share/containers ~/.local/share/containers/storage ~/.local/share/containers/storage/tmp
' 2>&1 | tr '\n' ' ')
pod rm -f orca-pods-image-test >/dev/null
if [ "$out" = "dev 700 root 644 root 755 ran dev 755 dev 711 dev 711 dev 755 " ]; then
  echo "OK    nested start: runtime directory, marker and the store of dev"
else
  echo "FAIL  nested start: $out"; exit 1
fi
nested_init
out=$(pod exec --user dev orca-pods-image-test sh -c '[ ! -e /run/orca-pods ] || echo marker; ls -A /run/user; podman --version 2>&1' | tr '\n' ' ')
pod rm -f orca-pods-image-test >/dev/null
if [ "$out" = "Containers need PODS_CONTAINERS=1, see README. " ]; then
  echo "OK    default start: no marker, no runtime directory"
else
  echo "FAIL  default start: $out"; exit 1
fi
./op-server.sh test

echo "--- the image of another instance, the pull downloads only the manifest"
# A small public image stands in for the server image, two stores of the test for two instances.
copy_in() { # instance, shell code after loading op-server.sh
  PODS_SOURCED=1 PODS_INSTANCE=$1 PODS_IMAGE=docker.io/library/alpine:3.20 sh -c '. ./op-server.sh; set -e; prepare_store
    installed_instances() { echo "server-test-src /dev/null"; echo "server-test-copy /dev/null"; }
    instance_store() { echo "$PODS_STORE/$1"; }
    '"$2"
}
copy_in server-test-src 'PULL=1 update_image'
out=$(copy_in server-test-copy 'image_from_instance; pod --log-level=debug pull "$IMAGE" 2>&1; pod tag "$IMAGE" orca-pods' 2>&1)
case "$out" in *"Copying the image from instance server-test-src"*) ;; *) echo "FAIL  the image was not copied"; exit 1 ;; esac
case "$out" in *"Skipping blob"*"already present"*) ;; *) echo "FAIL  the pull downloaded the layers again"; exit 1 ;; esac
src=$(copy_in server-test-src 'pod image inspect -f "{{.Id}} {{.Digest}}" orca-pods')
dst=$(copy_in server-test-copy 'pod image inspect -f "{{.Id}} {{.Digest}}" orca-pods')
[ -n "$src" ] && [ "$src" = "$dst" ] || { echo "FAIL  the copy differs: $src vs $dst"; exit 1; }
[ ! -e "$PODS_STORE/server-test-copy/image-copy.tar" ] || { echo "FAIL  the archive of the copy stays"; exit 1; }
echo "OK    the copied layers are reused, the image has the ID and digest of the registry"
for i in server-test-src server-test-copy; do copy_in "$i" 'pod rmi -af >/dev/null 2>&1 || true'; done
pod unshare rm -rf "$PODS_STORE/server-test-src" "$PODS_STORE/server-test-copy"
fi

# Real Orca: install, update with a live terminal, pairing, tools, crash and return.
sec=$PWD/.local/server-test-secrets
mkdir -p "$sec/github"
printf 'token-user\n' >"$sec/github/example-user.token"
printf 'token-org\n' >"$sec/github/example-org.token"
printf 'token-default\n' >"$sec/github/default.token"
# Another git host, one with its own user name and port, variables and an own CA.
mkdir -p "$sec/git" "$sec/env" "$sec/ca"
printf 'token-internal\n' >"$sec/git/git.internal.example.token"
printf 'token-port\n' >"$sec/git/git.internal.example:8443.token"
printf 'example-user\n' >"$sec/git/git.internal.example:8443.user"
printf 'token-env\n' >"$sec/env/EXAMPLE_TOKEN"
printf '/nowhere\n' >"$sec/env/PATH"
printf 'x\n' >"$sec/env/lower_case"
pod run --rm --network none --security-opt label=disable orca-pods sh -c \
  'openssl req -x509 -newkey rsa:2048 -nodes -keyout /dev/null -subj /CN=example-ca -days 2 2>/dev/null' >"$sec/ca/example.pem"
# The secrets of another instance next to them: only the own folder is mounted.
other=$PWD/.local/server-test-secrets-other
mkdir -p "$other/github"
printf 'token-other\n' >"$other/github/example-other.token"
PODS_SECRETS_DIR=$sec PODS_RUNTIMES=node@24
export PODS_SECRETS_DIR PODS_RUNTIMES
trap 'pod rm -f -t 0 orca-pods-target >/dev/null 2>&1 || true; ./op-server.sh stop >/dev/null 2>&1 || true' EXIT
# A first start, the checks of a fresh home must not see what an earlier run left.
pod unshare rm -rf "$STORE/home" "$STORE/state"
./op-server.sh start
test "$(pod exec --user dev orca-pods-server ls /secrets/github | tr '\n' ' ')" = "default.token example-org.token example-user.token " \
  || { echo "FAIL  the server sees other tokens than its own"; exit 1; }
if pod exec --user dev orca-pods-server grep -q server-test-secrets-other /proc/self/mountinfo; then
  echo "FAIL  the secrets of another instance are mounted"; exit 1
fi
# Git settings as install copies them, from a host config that dev could not read: user and alias
# yes, pull no. Credentials, the rewrite and the include are never offered.
hostgit=$STORE/host.gitconfig
cat >"$hostgit" <<'GITCONFIG'
[user]
	name = Example User
	email = example-user@example.com
[alias]
	co = checkout
[credential]
	helper = store
[url "git@github.com:"]
	insteadOf = https://github.com/
[include]
	path = /nonexistent/example.gitconfig
[pull]
	rebase = true
GITCONFIG
chmod 600 "$hostgit"
printf 'y\ny\nn\n' | GIT_CONFIG_GLOBAL=$hostgit PODS_SOURCED=1 sh -c '. ./op-server.sh; git_offer "$1"; git_write "$1"' sh "$STORE/git-keys"
# Both releases come from the cache of the host. The latest one is only extracted, not switched to:
# orca-update in server-inside.sh switches to it and checks that the terminals survive.
./op-server.sh orca-update 1.4.241 >/dev/null
PODS_SOURCED=1 sh -c '. ./op-server.sh; orca_cached "" >/dev/null || exit 1
  pod exec -i --user dev orca-pods-server orca-release install /home/dev/.local/share/orca-server "$ORCA_VERSION" --stdin <"$ORCA_FILE"' >/dev/null
pod exec -i --user dev orca-pods-server bash < tests/server-inside.sh
./op-server.sh pair | awk 'NR==1{print "pair: " $0} NR==2{print "pair: code " substr($0,1,17) "..."}'
# The rewritten code has to work, and a forged one must not.
pod exec -i --user dev orca-pods-server bash <<'SH'
code=$(orca-pair ws://127.0.0.1:6768 | tail -n 1)
for _ in $(seq 30); do orca-ide status --json 2>/dev/null | grep -q '"state": "ready"' && break; sleep 2; done
# Right after the restarts of the update Orca can still refuse a while, the error says why.
ok=""
for _ in $(seq 10); do
  out=$(ORCA_PAIRING_CODE=$code orca-ide status --json 2>&1) || true
  printf '%s' "$out" | jq -e '.ok and .result.target.kind == "environment"' >/dev/null 2>&1 && { ok=1; break; }
  sleep 3
done
[ -n "$ok" ] || { echo "FAIL  rewritten code: $(printf '%s' "$out" | jq -c '.error // .result.target.kind' 2>/dev/null || echo 'no JSON')"; exit 1; }
echo "OK    rewritten pairing code works"
bad=$(printf '%s' "${code#*=}" | tr '_-' '/+' | base64 -d 2>/dev/null | jq -c '.deviceToken = "AAAA"' | base64 -w0 | tr '/+' '_-' | tr -d '=')
if ORCA_PAIRING_CODE="${code%%=*}=$bad" orca-ide status --json 2>/dev/null | jq -e .ok >/dev/null; then echo "FAIL  forged token accepted"; exit 1; fi
echo "OK    forged token rejected"
# Revoking the newest device ends that code, the list shows it before and not after.
id=$(jq -r 'max_by(.pairedAt) | .deviceId' ~/.config/orca/orca-devices.json)
orca-devices | grep -q "^${id:0:8} " || { echo "FAIL  device not listed"; exit 1; }
echo "OK    paired device listed"
before=$(jq length ~/.config/orca/orca-devices.json)
orca-devices rename "${id:0:8}" "test laptop" >/dev/null || { echo "FAIL  rename"; exit 1; }
for _ in $(seq 30); do orca-ide status --json 2>/dev/null | grep -q '"state": "ready"' && break; sleep 2; done
orca-devices | grep -q "^${id:0:8}  test laptop  " || { echo "FAIL  device not renamed"; exit 1; }
ORCA_PAIRING_CODE=$code orca-ide status --json | jq -e .ok >/dev/null || { echo "FAIL  renamed device lost its code"; exit 1; }
echo "OK    device renamed, its code still works"
orca-devices remove "${id:0:8}" >/dev/null || { echo "FAIL  remove"; exit 1; }
for _ in $(seq 30); do orca-ide status --json 2>/dev/null | grep -q '"state": "ready"' && break; sleep 2; done
if orca-devices | grep -q "^${id:0:8} "; then echo "FAIL  device still listed"; exit 1; fi
if ORCA_PAIRING_CODE=$code orca-ide status --json 2>/dev/null | jq -e .ok >/dev/null; then echo "FAIL  revoked code still works"; exit 1; fi
echo "OK    revoked device rejected"
test "$(jq length ~/.config/orca/orca-devices.json)" -eq $((before - 1)) || { echo "FAIL  a restart added a pairing code"; exit 1; }
echo "OK    restarts add no pairing codes"
orca-devices remove "zzzz" >/dev/null 2>&1 && { echo "FAIL  invalid id accepted"; exit 1; }
echo "OK    invalid device id rejected"
SH
./op-server.sh status

echo "--- Orca versions from the host"
latest=$(pod exec --user dev orca-pods-server orca-update --check)
./op-server.sh orca-update 1.4.241 >/dev/null
./op-server.sh status | grep -qx "  Orca      1.4.241, $latest available: op-server.sh orca-update" \
  || { echo "FAIL  status after a rollback"; exit 1; }
echo "OK    status shows the running and the available Orca"
./op-server.sh status | grep -q "^  Image     built 20[0-9-]*, " || { echo "FAIL  status without the build date of the image"; exit 1; }
echo "OK    status shows the build date of the image"
./op-server.sh orca-update >/dev/null
./op-server.sh status | grep -qx "  Orca      $latest, up to date" || { echo "FAIL  status after orca-update"; exit 1; }
echo "OK    orca-update switches to the latest Orca"
cache=$XDG_CACHE_HOME/orca-pods/orca
[ -s "$cache/1.4.241/orca-linux.AppImage" ] && [ -s "$cache/$latest/orca-linux.AppImage" ] \
  || { echo "FAIL  the releases are not in the cache of the host"; exit 1; }
echo "OK    the host keeps both releases in its cache"
# Without the extracted copy in the home the container has to use the file the host sends.
pod exec --user dev orca-pods-server sh -c 'rm -rf ~/.local/share/orca-server/1.4.241'
case "$(./op-server.sh orca-update 1.4.241)" in
  *"Orca 1.4.241 from the cache"*) ;;
  *) echo "FAIL  the second install did not come from the cache"; exit 1 ;;
esac
./op-server.sh status | grep -qx "  Orca      1.4.241, $latest available: op-server.sh orca-update" \
  || { echo "FAIL  Orca from the cache does not run"; exit 1; }
echo "OK    the container extracts and runs a release from the cache of the host"
./op-server.sh orca-update >/dev/null
if ./op-server.sh orca-update '1.4;id' >/dev/null 2>&1; then echo "FAIL  invalid version accepted"; exit 1; fi
echo "OK    invalid version rejected"

echo "--- the server does not start without a firewall"
./op-server.sh stop >/dev/null
if PODS_SOURCED=1 sh -c '. ./op-server.sh; firewall_rules() { echo broken; }; prepare_store; start_server' >/dev/null 2>&1; then
  echo "FAIL  the server started with a broken firewall"; exit 1
fi
if pod container exists orca-pods-server; then echo "FAIL  the container was created"; exit 1; fi
echo "OK    no container with a broken firewall"
printf 'not a certificate\n' >"$sec/ca/broken.pem"
if ./op-server.sh start >/dev/null 2>&1; then echo "FAIL  the server started with a broken CA file"; exit 1; fi
rm -f "$sec/ca/broken.pem"
if pod container exists orca-pods-server; then echo "FAIL  the container stayed after a broken CA file"; exit 1; fi
echo "OK    no server with a broken CA file"

if [ "${PODS_CONTAINERS:-}" = 1 ]; then
  echo "--- nested mode refuses setuid files"
  good=$(pod image inspect --format '{{.Id}}' orca-pods)
  printf 'FROM %s\nRUN cp /bin/true /usr/local/bin/x && chmod u+s /usr/local/bin/x\n' "$good" \
    | pod build -q --security-opt label=disable -t orca-pods-setuid -f - . >/dev/null
  pod tag orca-pods-setuid orca-pods
  refused=0
  ./op-server.sh start 2>&1 | grep -q '^setid /usr/local/bin/x$' && refused=1
  pod tag "$good" orca-pods
  pod rmi orca-pods-setuid >/dev/null
  [ "$refused" = 1 ] && ! pod container exists orca-pods-server || { echo "FAIL  an image with a setuid file started"; exit 1; }
  echo "OK    an image with a setuid file is refused"
  for mode in 1:1:4755 "$DEV_IN_NS:1:2755"; do
    pod unshare sh -c 'cp /bin/true "$1/x" && chown "${2%:*}" "$1/x" && chmod "${2##*:}" "$1/x"' sh "$STORE/home" "$mode"
    refused=0
    ./op-server.sh start 2>&1 | grep -q 'setuid or setgid files of container root' && refused=1
    pod unshare rm -f "$STORE/home/x"
    [ "$refused" = 1 ] && ! pod container exists orca-pods-server || { echo "FAIL  a home with $mode started"; exit 1; }
    echo "OK    a home with a file $mode is refused"
  done
fi
./op-server.sh start

echo "--- crash and recovery"
pod kill orca-pods-server >/dev/null
sleep 1
./op-server.sh start
pod exec --user dev orca-pods-server sh -c 'for i in $(seq 30); do orca-ide status --json 2>/dev/null | grep -q "\"state\": \"ready\"" && break; sleep 2; done; orca-ide status --json | jq -r .result.runtime.appVersion; test -d "$HOME/proj"'
test "$(pod exec --user dev orca-pods-server cat /etc/machine-id)" = "$(cat "$STORE/machine-id")" || { echo "FAIL  machine id not fixed"; exit 1; }
echo "OK    fixed machine id, a new image does not leave a foreign Orca lock"

echo "--- refresh of PODS_ALLOW while the server runs"
# The target stands for a host in the LAN: a private address the firewall drops, behind an interface of
# its own. Not in a second Podman network, netavark 2 blocks every other one whatever our firewall says.
# getent of the host is a stand-in that reads the DNS of this test from a file.
target_ip=10.77.0.2
pod run -d --rm --name orca-pods-target --network none --security-opt label=disable --entrypoint sh orca-pods \
  -c 'python3 -m http.server 8081 --directory /srv & exec python3 -m http.server 8080 --directory /srv' >/dev/null
pod unshare --rootless-netns sh -ec '
  ip link add pods-target type veth peer name eth0 netns "$1"
  ip addr add 10.77.0.1/24 dev pods-target
  ip link set pods-target up
  nsenter -t "$1" -n sh -ec "ip addr add $2/24 dev eth0; ip link set eth0 up; ip route add default via 10.77.0.1"
' sh "$(pod container inspect --format '{{.State.Pid}}' orca-pods-target)" "$target_ip"
stub=$STORE/dns-stub
mkdir -p "$stub"
cat >"$stub/getent" <<STUB
#!/bin/sh
[ "\$2" = refresh.internal.example ] || exec $(command -v getent) "\$@"
[ -s "$stub/address" ] || exit 2
echo "\$(cat "$stub/address") STREAM \$2"
STUB
chmod 755 "$stub/getent"
refresh() { PATH="$stub:$PATH" PODS_ALLOW=refresh.internal.example:8080 ./op-server.sh refresh; }
reach() { pod exec --user dev orca-pods-server curl -sS -m 4 -o /dev/null "http://$1/" 2>/dev/null; }
same() { pod container inspect --format '{{.Id}} {{.State.StartedAt}} {{.State.Pid}}' orca-pods-server; }
server_before=$(same)
: >"$stub/address"
refresh >/dev/null 2>&1
if reach "$target_ip:8080"; then echo "FAIL  the target is open before its name resolves"; exit 1; fi
echo "$target_ip" >"$stub/address"
# Two at once must not leave a mix.
refresh >/dev/null 2>&1 & refresh >/dev/null 2>&1; wait "$!"
reach refresh.internal.example:8080 || { echo "FAIL  the target is blocked after refresh"; exit 1; }
echo "OK    refresh opens a target by name, dev sees it in /etc/hosts"
if reach refresh.internal.example:8081; then echo "FAIL  another port of the target is open"; exit 1; fi
echo "OK    another port of the target stays blocked"
[ "$(refresh)" = "PODS_ALLOW: no change." ] || { echo "FAIL  a second refresh changed something"; exit 1; }
if PODS_SOURCED=1 sh -c '. ./op-server.sh; firewall_rules() { echo broken; }; prepare_store; refresh_allow' >/dev/null 2>&1; then
  echo "FAIL  refresh accepted a broken firewall"; exit 1
fi
reach refresh.internal.example:8080 || { echo "FAIL  a broken refresh closed the target"; exit 1; }
if reach "$target_ip:8081"; then echo "FAIL  a broken refresh opened the firewall"; exit 1; fi
echo "OK    a firewall that does not load keeps the old rules"
: >"$stub/address"
refresh >/dev/null 2>&1
if reach "$target_ip:8080"; then echo "FAIL  the target is open after its name is gone"; exit 1; fi
if pod exec --user dev orca-pods-server grep refresh.internal.example /etc/hosts; then echo "FAIL  the name is still in /etc/hosts"; exit 1; fi
pod exec --user dev orca-pods-server grep -q localhost /etc/hosts || { echo "FAIL  /etc/hosts lost its other entries"; exit 1; }
echo "OK    refresh closes a target whose name is gone"
[ "$(same)" = "$server_before" ] || { echo "FAIL  the server was restarted"; exit 1; }
echo "OK    the same container kept running"
pod rm -f -t 0 orca-pods-target >/dev/null
./op-server.sh refresh >/dev/null
./op-server.sh restart >/dev/null
# A stop can kill orcad before it releases its lock. Orca has to serve again in the new container, also
# with the lock a killed orcad leaves: from the previous PID namespace on the same boot.
serving() { pod exec --user dev orca-pods-server curl -sS -m 3 -o /dev/null http://127.0.0.1:6768/ 2>/dev/null; }
wait_serving() { # what was done before
  for _ in $(seq 30); do serving && return 0; sleep 2; done
  echo "FAIL  Orca does not serve after $1: $(pod exec --user dev orca-pods-server sh -c 'grep -o "OrcadInstanceLockError[^.]*" /tmp/orca-serve/serve.log | tail -n 1')"
  exit 1
}
wait_serving "a restart"
lock=$(pod exec --user dev orca-pods-server cat /home/dev/.config/orca/orcad.lock) || { echo "FAIL  no lock of orcad"; exit 1; }
./op-server.sh stop >/dev/null
pod unshare sh -c 'printf %s "$1" >"$2" && chown 30101:30101 "$2" && chmod 600 "$2"' sh "$lock" "$STORE/home/.config/orca/orcad.lock"
./op-server.sh start >/dev/null
wait_serving "a restart with the lock of a killed orcad"
echo "OK    Orca serves again after a restart, also with the lock of a killed orcad"
[ "$(./op-server.sh shell -- sh -c 'id -u; pwd' </dev/null | tr '\n' ' ')" = "30100 /home/dev " ] || { echo "FAIL  shell"; exit 1; }
echo "OK    shell as dev in the server"
put_src=$(mktemp -d)
mkdir -p "$put_src/put-proj/node_modules"
echo a >"$put_src/put-proj/a.txt"; touch "$put_src/put-proj/node_modules/x.js"
./op-server.sh put --exclude node_modules "$put_src/put-proj" >/dev/null </dev/null
[ "$(./op-server.sh shell -- sh -c 'stat -c %u projects/put-proj/a.txt; test -e projects/put-proj/node_modules || echo excluded' </dev/null | tr '\n' ' ')" = "30100 excluded " ] \
  || { echo "FAIL  put"; exit 1; }
if ./op-server.sh put "$put_src/put-proj" >/dev/null 2>&1 </dev/null; then echo "FAIL  put replaced a folder"; exit 1; fi
./op-server.sh shell -- rm -rf projects/put-proj </dev/null
rm -rf "$put_src"
echo "OK    put copies as dev, leaves out excludes, keeps what is there"
[ "$(pod container inspect --format '{{.State.Running}}' orca-pods-server)" = true ] || { echo "FAIL  restart"; exit 1; }
echo "OK    restart"
# A chmod in the secrets folder takes the access of the server away, doctor names it, restart grants it again.
chmod 600 "$sec/env/EXAMPLE_TOKEN"
./op-server.sh doctor 2>&1 | grep -q "cannot read $sec/env/EXAMPLE_TOKEN," || { echo "FAIL  doctor missed an unreadable secret"; exit 1; }
./op-server.sh restart >/dev/null
if ./op-server.sh doctor 2>&1 | grep -q "cannot read"; then echo "FAIL  restart did not grant the access again"; exit 1; fi
echo "OK    doctor names an unreadable secret, restart grants access again"
./op-server.sh stop
./op-server.sh refresh | grep -q "not running" || { echo "FAIL  refresh of a stopped server"; exit 1; }
if pod container exists orca-pods-server; then echo "FAIL  refresh started the server"; exit 1; fi
echo "OK    refresh does not start a stopped server"
ip -br link | grep -q "^br-orca-pods" && { echo "FAIL  br-orca-pods left behind"; exit 1; }
echo "RESULT e2e: all OK"
