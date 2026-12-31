#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Lukáš Ježek <https://github.com/jezeklu>
# Fast tests without Podman or network. Also run inside a container.
set -u
cd "$(dirname "$(readlink -f "$0")")/.."
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
FAILS=0
ok() { if [ "$2" = "$3" ]; then echo "OK    $1"; else echo "FAIL  $1: expected '$3', got '$2'"; FAILS=$((FAILS + 1)); fi; }

ROLE=client; PODS_CONFIG=$tmp/none; PODS_STORE=$tmp/store
# No unit or settings of this machine may change a result.
XDG_CONFIG_HOME=$tmp/xdg-config; XDG_DATA_HOME=$tmp/xdg-data
export PODS_CONFIG PODS_STORE XDG_CONFIG_HOME XDG_DATA_HOME
. lib/common.sh
set +e

for v in 5.0.0 5.4.2 5.10.1 6.1.4; do version_ok "$v"; ok "version $v accepted" $? 0; done
for v in 4.9.3 4.9.10; do version_ok "$v"; ok "version $v rejected" $? 1; done

osr() { printf '%s\n' "$1" >"$tmp/os"; OS_RELEASE=$tmp/os os_family; }
ok "arch" "$(osr 'ID=arch')" arch
ok "fedora" "$(osr 'ID=fedora')" fedora
ok "debian" "$(osr 'ID=debian')" debian
ok "ubuntu" "$(osr 'ID=ubuntu
ID_LIKE=debian')" debian
ok "mint" "$(osr 'ID=linuxmint
ID_LIKE="ubuntu debian"')" debian
ok "rocky" "$(osr 'ID=rocky
ID_LIKE="rhel centos fedora"')" fedora
ok "unknown" "$(osr 'ID=gentoo')" unknown
OS_RELEASE=$tmp/os; export OS_RELEASE
printf 'ID=ubuntu\n' >"$tmp/os"
case "$(packages_cmd gocryptfs)" in "sudo apt install "*uidmap*gocryptfs*) r=ok ;; *) r=bad ;; esac; ok "ubuntu packages" "$r" ok
for id in arch fedora debian; do
  printf 'ID=%s\n' "$id" >"$tmp/os"
  case "$(PODS_SOURCED=1 sh -c '. ./op-server.sh; main packages')" in
    *iproute*curl*openssh*" git systemd") r=ok ;; *) r=bad ;; esac; ok "$id: server packages" "$r" ok
done
unset OS_RELEASE

# doctor checks every program the host runs for the role, also the ones a plain start does not need.
# Only the base system and stand-ins on the PATH, set after loading, which adds the sbin folders.
# A tool of this machine cannot hide a gap.
mkdir -p "$tmp/doctor-bin"
for t in awk grep id dirname readlink sort head tail cat sed tr mkdir; do
  ln -sf "$(command -v "$t")" "$tmp/doctor-bin/$t"
done
for t in podman pasta nft setfacl getfacl ip curl ssh-keygen git systemctl loginctl ss gocryptfs; do
  ln -sf "$(command -v true)" "$tmp/doctor-bin/$t"
done
doctor_out() { # role, tool to leave out
  rm -f "$tmp/doctor-bin/$2"
  DB=$tmp/doctor-bin PODS_SOURCED=1 sh -c ". ./op-$1.sh; PATH=\$DB; main doctor" 2>&1
  ln -sf "$(command -v true)" "$tmp/doctor-bin/$2"
}
for t in ip curl ssh-keygen git systemctl loginctl ss; do
  case "$(doctor_out server "$t")" in *"FAIL  missing $t"*) r=ok ;; *) r=bad ;; esac; ok "server doctor: missing $t" "$r" ok
done
for t in ip curl ssh-keygen gocryptfs; do
  case "$(doctor_out client "$t")" in *"FAIL  missing $t"*) r=ok ;; *) r=bad ;; esac; ok "client doctor: missing $t" "$r" ok
done
case "$(doctor_out client git)" in *"missing git"*) r=bad ;; *) r=ok ;; esac; ok "client doctor: git not needed" "$r" ok
out=$(DB=$tmp/doctor-bin PODS_SOURCED=1 sh -c '. ./op-server.sh; PATH=$DB; run_tests' 2>&1)
ok "test: needs python3" "$?:$out" "1:The isolation tests need python3."

ok "instance path" "$STORE" "$tmp/store/client"
ok "instance runroot" "$RUNROOT" "/run/user/$(id -u)/orca-pods-client"
case "$RUNROOT" in /run/user/*) r=ok ;; *) r=bad ;; esac; ok "runroot in /run/user" "$r" ok

for name in 'Bad' 'a/b' '-x' 'a b' 'secrets' ''; do
  ( ROLE=server; PODS_INSTANCE=$name; [ -n "$name" ] || PODS_INSTANCE=' '; . lib/common.sh ) >/dev/null 2>&1
  ok "instance '$name' rejected" $? 1
done
( ROLE=server; PODS_INSTANCE=main-2; . lib/common.sh; [ "$STORE" = "$tmp/store/main-2" ] )
ok "instance main-2" $? 0

printf 'PODS_INSTANCE=sample\n' >"$tmp/env"
ok "config file" "$(ROLE=server; PODS_CONFIG=$tmp/env; . lib/common.sh; echo "$INSTANCE")" sample

for tools in 'agy;id' 'agy $(id)' 'AGY'; do
  ( PODS_SOURCED=1 PODS_TOOLS=$tools sh -c '. ./op-server.sh' ) >/dev/null 2>&1
  ok "PODS_TOOLS '$tools' rejected" $? 1
done
( PODS_SOURCED=1 PODS_TOOLS='agy other-tool' sh -c '. ./op-server.sh' ) >/dev/null 2>&1
ok "PODS_TOOLS list accepted" $? 0
for runtimes in 'node@24;id' 'node@$(id)' 'node@24 python/3'; do
  ( PODS_SOURCED=1 PODS_RUNTIMES=$runtimes sh -c '. ./op-server.sh' ) >/dev/null 2>&1
  ok "PODS_RUNTIMES '$runtimes' rejected" $? 1
done
( PODS_SOURCED=1 PODS_RUNTIMES='node@24 python@3.13 go@1.25' sh -c '. ./op-server.sh' ) >/dev/null 2>&1
ok "PODS_RUNTIMES list accepted" $? 0

for allow in 'git.internal.example' 'git.internal.example:0' 'git.internal.example:65536' 'git.internal.example:0443' \
  'git.internal.example:1234567' ':443' 'git.internal.example:' 'a:b:443' '-x:443' '.x:443' 'x.:443' 'a..b:443' \
  'GIT.example:443' 'x;id:443' '*:443' 'x:443,y:443'; do
  ( PODS_SOURCED=1 PODS_ALLOW=$allow sh -c '. ./op-server.sh' ) >/dev/null 2>&1
  ok "PODS_ALLOW '$allow' rejected" $? 1
done
( PODS_SOURCED=1 PODS_ALLOW='git.internal.example:443 10.0.0.5:8443  db-1.internal.example:65535' sh -c '. ./op-server.sh' ) >/dev/null 2>&1
ok "PODS_ALLOW list accepted" $? 0

for publish in '3000,5173' 'x' '0' '03000' '65536' '1234567' '6768' '6769' '3000 3000'; do
  ( PODS_SOURCED=1 PODS_PUBLISH=$publish sh -c '. ./op-server.sh' ) >/dev/null 2>&1
  ok "PODS_PUBLISH '$publish' rejected" $? 1
done
( PODS_SOURCED=1 PODS_PUBLISH='3000  5173 65535' sh -c '. ./op-server.sh' ) >/dev/null 2>&1
ok "PODS_PUBLISH list accepted" $? 0
( PODS_SOURCED=1 PODS_PORT=6770 PODS_PUBLISH='6769' sh -c '. ./op-server.sh' ) >/dev/null 2>&1
ok "PODS_PUBLISH 6769 accepted with another PODS_PORT" $? 0

for audio in 2 yes ' '; do
  ( PODS_SOURCED=1 PODS_AUDIO=$audio sh -c '. ./op-client.sh' ) >/dev/null 2>&1
  ok "PODS_AUDIO '$audio' rejected" $? 1
done
for audio in 0 1; do
  ( PODS_SOURCED=1 PODS_AUDIO=$audio sh -c '. ./op-client.sh' ) >/dev/null 2>&1
  ok "PODS_AUDIO $audio accepted" $? 0
done

# A rejected saved login falls back to an anonymous pull, other errors do not.
pull_log=$tmp/pull.log
pod() {
  echo "$*" >>"$pull_log"
  case "$*" in
    "pull -q --authfile "*) [ -z "${PULL_ANON_FAILS:-}" ] || { echo "Error: denied" >&2; return 1; } ;;
    "pull -q "*) echo "Error: $PULL_ERROR" >&2; return 1 ;;
  esac
}
: >"$pull_log"; PULL_ERROR="unauthorized: incorrect username or password"
( PULL=1; update_image ) 2>/dev/null
ok "rejected login retried anonymously" "$(grep -c -- '--authfile' "$pull_log")" 1
: >"$pull_log"; PULL_ERROR="connection refused"
( PULL=1; update_image ) >/dev/null 2>&1
ok "network error not retried" "$(grep -c -- '--authfile' "$pull_log")" 0
# The state of the image names the reason when it is unknown, a rejected login is retried without one.
state_of() { # exit code, stderr, exit code without a login
  : >"$tmp/state.log"
  ( pod() { echo sha256:new; }
    timeout() { shift; "$@"; }
    podman() {
      echo "$*" >>"$tmp/state.log"
      case "$*" in *--authfile*) rc=${STATE_ANON:-0} ;; *) rc=$STATE_RC ;; esac
      [ "$rc" = 0 ] || { printf '%s\n' "$STATE_ERR" >&2; return "$rc"; }
      echo '{"manifests":[{"digest":"sha256:new"}]}'
    }
    STATE_RC=$1 STATE_ERR=$2 STATE_ANON=${3:-0}
    TMPDIR=$tmp/state-tmp; export TMPDIR; mkdir -p "$TMPDIR"
    image_state )
}
denied='Error: reading image "docker://x/y:z": reading manifest z in x/y: unauthorized'
ok "image state: current" "$(state_of 0 '')" current
ok "image state: rejected login, read without it" "$(state_of 125 "$denied") $(grep -c -- '--authfile' "$tmp/state.log")" "current 1"
ok "image state: refused also without a login" "$(state_of 125 "$denied" 125)" "unknown the registry refused access"
ok "image state: rate limit behind a timeout" \
  "$(state_of 124 'time="x" level=debug msg="Too many requests to https://x/v2/: sleeping for 2.000000 seconds before next attempt"')" \
  "unknown the rate limit of the registry is reached, try again later"
ok "image state: rate limit as an error" "$(state_of 125 'Error: reading image "docker://x/y:z": toomanyrequests: limit')" \
  "unknown the rate limit of the registry is reached, try again later"
ok "image state: timeout, no second try" "$(state_of 124 'time="x" level=debug msg="GET https://x/v2/"') $(grep -c . "$tmp/state.log")" \
  "unknown the registry did not answer in 10 seconds 1"
ok "image state: another error in its own words, no control characters" \
  "$(state_of 125 "$(printf 'Error: reading image "docker://x/y:z": no such\033[31m host')")" "unknown no such[31m host"
ok "image state: no temporary files left" "$(ls -A "$tmp/state-tmp")" ""
ok "image state: no local image" "$(pod() { return 125; }; image_state)" "unknown there is no local image to compare"

# On a terminal the pull shows its progress, a failed one runs quietly again for the error text.
pod() {
  echo "$*" >>"$pull_log"
  case "$*" in
    "pull --authfile "*) ;;
    "pull -q --authfile "*) ;;
    "pull "*) echo "Error: $PULL_ERROR" >&2; return 1 ;;
  esac
}
on_terminal() { :; }
: >"$pull_log"; PULL_ERROR="unauthorized: incorrect username or password"
( PULL=1; update_image ) >/dev/null 2>&1
ok "terminal: progress, quiet retry, then anonymous with progress" "$(grep ^pull "$pull_log" | cut -d' ' -f1-2 | tr '\n' ' ')" "pull $IMAGE pull -q pull --authfile "
unset -f pod on_terminal
. lib/common.sh
set +e

# The old image is removed with a message only when the pull moved the tag.
pod() {
  case "$*" in
    "image inspect "*) cat "$tmp/image-id" 2>/dev/null || return 1 ;;
    "tag "*) echo "$NEW_ID" >"$tmp/image-id" ;;
  esac
}
prune_images() { echo prune >>"$tmp/prune.log"; }
upd() { # old ID, new ID
  rm -f "$tmp/image-id" "$tmp/prune.log"; [ -z "$1" ] || echo "$1" >"$tmp/image-id"
  NEW_ID=$2; ( PULL=1; update_image ) 2>&1 | grep -v '^Pulling '; echo "$(cat "$tmp/prune.log")"
}
ok "image: same image, pruned quietly" "$(upd id-a id-a)" prune
ok "image: new image, old one removed with a message" "$(upd id-a id-b)" "Removing the old image...
prune"
ok "image: first image, pruned quietly" "$(upd "" id-b)" prune
STORE=$tmp/started; mkdir -p "$STORE"; echo id-a >"$tmp/image-id"
new_image; ok "image: never started is new" $? 0
image_started; new_image; ok "image: started is not new" $? 1
echo id-b >"$tmp/image-id"; new_image; ok "image: another one is new" $? 0
unset -f pod prune_images
STORE=$PODS_STORE
. lib/common.sh
set +e

# A step keeps its output after the line, its exit code and its variables.
quiet_fail() { STEP_VAR=kept; echo "out"; echo "err" >&2; return 3; }
out=$(step "Working" quiet_fail 2>&1); ok "step: output after the line" "$out" "Working...
out
err"
step "Working" quiet_fail 2>/dev/null; ok "step: exit code kept" "$?:$STEP_VAR" "3:kept"
if command -v script >/dev/null; then
  # The second sleep would show a tick of a counter that kept running.
  out=$(script -qec 'sh -c "ROLE=client; . lib/common.sh; step Waiting sleep 1.5; sleep 1.5; echo done"' /dev/null | tr -d '\n' | tr '\r' '|')
  ok "step: terminal counts the seconds, then stops" "$out" "Waiting...|Waiting... 1 s|done|"
else
  echo "SKIP  step on a terminal, script is missing"
fi

rules=$(firewall_rules)
for want in 'iifname "br-orca-pods" drop' 'tcp dport 443 accept' '192.168.0.0/16' 'meta nfproto ipv6 drop'; do
  case "$rules" in *"$want"*) r=ok ;; *) r=bad ;; esac; ok "firewall: $want" "$r" ok
done

# Allowed targets: before every drop and only as address and port pairs. Without them nothing changes,
# the client calls firewall_rules without an argument.
rules=$(firewall_rules "10.0.0.5 8443
192.168.1.9 22")
allow_line=$(printf '%s\n' "$rules" | grep -n 'ip daddr . tcp dport { 10.0.0.5 . 8443, 192.168.1.9 . 22 } accept' | cut -d: -f1)
first_drop=$(printf '%s\n' "$rules" | grep -n '^    ip daddr {' | head -n 1 | cut -d: -f1)
ok "firewall: allowed pairs before the drops" "$([ -n "$allow_line" ] && [ "$allow_line" -lt "$first_drop" ] && echo yes)" yes
ok "firewall: one allow rule" "$(printf '%s\n' "$rules" | grep -c 'tcp dport {')" 1
ok "firewall: unchanged without targets" "$(firewall_rules "")" "$(firewall_rules)"
case "$(firewall_rules)" in *"tcp dport {"*) r=bad ;; *) r=ok ;; esac; ok "firewall: no allow rule without targets" "$r" ok

# Lookup on the host: the first address, literals as they are, a missing name stays out with a warning.
allow_run() { # PODS_ALLOW function
  PODS_SOURCED=1 PODS_ALLOW=$1 sh -c '. ./op-server.sh; set +e
    getent() { case "$2" in git.internal.example) printf "10.0.0.5 STREAM git\n10.0.0.5 DGRAM\n10.0.0.6 STREAM\n" ;; *) return 2 ;; esac; }
    host_addresses() { printf "192.168.1.20\n203.0.113.7\n"; }
    pod() { printf "[{ \"subnets\": [ {\n  \"subnet\": \"10.89.0.0/24\",\n  \"gateway\": \"10.89.0.1\" } ] }]\n"; }
    '"$2"
}
ok "allow: lookup" "$(allow_run 'git.internal.example:443 10.1.2.3:22 missing.internal.example:443' resolve_allow 2>/dev/null | tr '\n' ' ')" \
  "git.internal.example 10.0.0.5 443 10.1.2.3 10.1.2.3 22 "
ok "allow: warning for a missing name" "$(allow_run 'missing.internal.example:443' resolve_allow 2>&1)" \
  "WARNING: cannot resolve missing.internal.example, missing.internal.example:443 stays blocked until a refresh or start finds it."
ok "allow: one --add-host per name, none for an address" \
  "$(allow_run '' 'allowed_hosts "git.internal.example 10.0.0.5 443
git.internal.example 10.0.0.5 22
10.1.2.3 10.1.2.3 22"')" "--add-host git.internal.example:10.0.0.5 "
ok "allow: rules get address and port" "$(allow_run '' 'allowed_rules "git.internal.example 10.0.0.5 443"')" "10.0.0.5 443"
for addr in 127.0.0.1 0.0.0.0 169.254.1.2 224.0.0.1 255.255.255.255 192.168.1.20 203.0.113.7 10.89.0.1 10.89.0.200; do
  allow_run '' "check_allowed 'x.internal.example $addr 443'" >/dev/null 2>&1
  ok "allow: $addr refused" $? 1
done
for addr in 10.0.0.5 10.89.1.1 172.16.0.1 192.168.1.21 100.64.0.1 1.1.1.1; do
  allow_run '' "check_allowed 'x.internal.example $addr 443'" >/dev/null 2>&1
  ok "allow: $addr accepted" $? 0
done
ok "allow: refusal names the target" "$(allow_run '' "check_allowed 'x.internal.example 127.0.0.1 443'" 2>&1)" \
  "PODS_ALLOW: x.internal.example:443 is 127.0.0.1, the host, a local address or the container network, which stays closed."
# doctor names secrets the server cannot read, from the effective rights of the container user.
sa=$tmp/secrets-access
mkdir -p "$sa/git" "$sa/env"
: >"$sa/git/ok.token"; : >"$sa/git/masked.token"; : >"$sa/env/NO_ENTRY"
ok "secrets access: unreadable files named" "$(PODS_SOURCED=1 PODS_SECRETS_DIR=$sa sh -c '. ./op-server.sh
  instance_running() { :; }; dev_host_uid() { echo 554388; }
  getfacl() { case "$2" in
    */masked.token) printf "user::rw-\nuser:554388:r--\t#effective:---\nmask::---\n" ;;
    */NO_ENTRY) printf "user::rw-\ngroup::---\n" ;;
    */git|*/env|"$PODS_SECRETS_DIR") printf "user::rwx\nuser:554388:r-x\nmask::r-x\n" ;;
    *) printf "user::rw-\nuser:554388:r--\nmask::r--\n" ;;
  esac; }
  secrets_access_doctor' | sort)" \
  "WARNING: the server cannot read $sa/env/NO_ENTRY, a chmod or mode 600 removed its access. Grant it again: sh restart
WARNING: the server cannot read $sa/git/masked.token, a chmod or mode 600 removed its access. Grant it again: sh restart"
ok "secrets access: a stopped server is not checked" "$(PODS_SOURCED=1 PODS_SECRETS_DIR=$sa sh -c '. ./op-server.sh
  instance_running() { return 1; }; getfacl() { echo bad; }; secrets_access_doctor')" ""
rm -rf "$sa"

# pair names the missing Orca instead of waiting for a code that never comes.
ok "pair: no Orca installed" "$(PODS_SOURCED=1 sh -c '. ./op-server.sh; require_running() { :; }
  pod() { case "$*" in *" test -x "*) return 1 ;; *) echo "pod $*" ;; esac; }; pairing' 2>&1; echo "rc=$?")" \
  "Orca is not installed in the server yet. Install it: sh orca-update
rc=1"
case "$(PODS_SOURCED=1 sh -c '. ./op-server.sh; require_running() { :; }; root_exec() { return 1; }
  pod() { case "$*" in *" test -x "*) return 0 ;; *) echo "pod $*" ;; esac; }; pairing' 2>/dev/null)" in
  "pod exec --user dev orca-pods-server orca-pair ws://127.0.0.1:6769") r=ok ;; *) r=bad ;; esac
ok "pair: Orca installed, codes requested" "$r" ok

# Before a pull, the layers come from another instance that holds the image the registry names.
# podman stands for the registry and the stores of the other instances, pod for the own store.
ic=$tmp/image-copy
mkdir -p "$ic/b/podman" "$ic/c/podman"
copy_run() { # own digest, digest in b, digest in c, registry answer
  : >"$ic/log"
  IC=$ic OWN=$1 DB=$2 DC=$3 LIST=$4 PODS_INSTANCE=a PODS_SOURCED=1 sh -c '. ./op-server.sh; set +e
    installed_instances() { printf "%s none\n" a b c d; }
    instance_store() { echo "$IC/$1"; }
    timeout() { shift; "$@"; }
    pod() { echo "own $*" >>"$IC/log"; case "$*" in *"{{.Digest}}"*) [ -z "$OWN" ] || echo "$OWN" ;; "load "*) [ -z "${LOAD_FAILS:-}" ] ;; esac; }
    podman() {
      case "$*" in "manifest inspect "*) [ -z "$LIST" ] || echo "$LIST"; return 0 ;; esac
      store=${2%/podman}; name=${store##*/}; run=$4; shift 4
      echo "$name $run $*" >>"$IC/log"
      case "$name" in b) d=$DB ;; c) d=$DC ;; *) d="" ;; esac
      case "$*" in *"{{.Digest}}"*) [ -n "$d" ] && echo "$d" ;; *"{{.Id}}"*) echo "id-$name" ;; esac
    }
    image_from_instance; echo "rc=$?"' 2>&1
}
list='{"manifests":[{"digest":"sha256:new","platform":{"architecture":"amd64","os":"linux"}}]}'
copies() { grep -c ' save -o ' "$ic/log"; }

out=$(copy_run sha256:old sha256:old sha256:new "$list")
ok "image copy: from the instance with the current image" "$(grep ' save -o ' "$ic/log")" "c /run/user/$(id -u)/orca-pods-c save -o $tmp/store/a/image-copy.tar id-c"
ok "image copy: loaded into the own store" "$(grep -c "^own load -q -i $tmp/store/a/image-copy.tar$" "$ic/log")" 1
ok "image copy: says where it comes from" "$out" "Copying the image from instance c, the pull then downloads only the manifest...
rc=0"
ok "image copy: not from itself, not from an instance without a store" "$(grep -c -e '^a ' -e '^d ' "$ic/log")" 0
copy_run sha256:new sha256:new sha256:new "$list" >/dev/null
ok "image copy: own image current, nothing copied" "$(copies)" 0
copy_run "" sha256:new sha256:new "$list" >/dev/null
ok "image copy: first instance with it, no own image yet" "$(grep ' save -o ' "$ic/log" | cut -d' ' -f1)" b
copy_run sha256:old sha256:old "" "$list" >/dev/null
ok "image copy: no instance has it" "$(copies) $(grep -c '^own load' "$ic/log")" "0 0"
copy_run sha256:old sha256:new sha256:new "" >/dev/null
ok "image copy: registry not reachable" "$(copies)" 0
copy_run sha256:old sha256:new sha256:new '{"schemaVersion":2,"config":{}}' >/dev/null
ok "image copy: no manifest list" "$(copies)" 0
copy_run sha256:old "" sha256:new "$list" >/dev/null
ok "image copy: an image without a digest is no source" "$(grep ' save -o ' "$ic/log" | cut -d' ' -f1)" c
out=$(LOAD_FAILS=1 copy_run sha256:old sha256:new sha256:new "$list")
ok "image copy: a failed copy tries the next one" "$(copies) $(printf '%s\n' "$out" | grep -c '^WARNING: could not copy')" "2 2"
ok "image copy: a failure still lets the pull run" "$(printf '%s\n' "$out" | tail -n 1)" "rc=0"

# Orca goes through the cache of the host: one download for all instances, checked on the host and
# again in the container, and the old way for an image without --stdin or a failed download.
oc=$tmp/orca-cache
mkdir -p "$oc"
printf 'fake appimage\n' >"$oc/app"
b64_sum() { # file, prints its SHA-512 in base64 like latest-linux.yml
  # shellcheck disable=SC2059 # the format is the octal escapes awk writes
  printf "$(sha512sum "$1" | cut -d ' ' -f 1 | awk '{
    for (i = 1; i < length($0); i += 2)
      printf "\\%03o", (index("0123456789abcdef", substr($0, i, 1)) - 1) * 16 + index("0123456789abcdef", substr($0, i + 1, 1)) - 1
  }')" | base64 | tr -d '\n'
}
orca_yml() { # version, sha512; the indented sum of the file list must not count
  printf 'version: %s\nfiles:\n  - url: orca-linux.AppImage\n    sha512: AAAA\n    size: 1\nsha512: %s\n' "$1" "$2" >"$oc/yml"
}
orca_run() { # answer to --features, version
  : >"$oc/log"
  rm -f "$oc/got"
  OC=$oc FEAT=$1 XDG_CACHE_HOME=$oc/cache PODS_SOURCED=1 sh -c '. ./op-server.sh; set +e
    curl() { echo "curl $*" >>"$OC/log"; case "$*" in *.yml) cat "$OC/yml" ;; *) while [ "$1" != -o ]; do shift; done; cp "$OC/app" "$2" ;; esac; }
    pod() { echo "pod $*" >>"$OC/log"; case "$*" in *--features*) [ -z "$FEAT" ] || echo "$FEAT" ;; *--stdin*) cat >"$OC/got" ;; esac; }
    orca_install "$1" --no-restart' sh "$2" >/dev/null 2>&1
}
downloads() { grep -c -- ' -o ' "$oc/log"; }
cached=$oc/cache/orca-pods/orca

orca_yml 1.4.300 "$(b64_sum "$oc/app")"
orca_run stdin ""
ok "orca cache: the latest description" "$(grep -c 'releases/latest/download/latest-linux.yml$' "$oc/log")" 1
ok "orca cache: first instance downloads" "$(downloads)" 1
ok "orca cache: the file goes on stdin" "$(cat "$oc/got")" "fake appimage"
ok "orca cache: the host names the version" "$(grep -c -- '^pod exec -i --user dev orca-pods-server orca-update --no-restart --stdin 1.4.300$' "$oc/log")" 1
orca_run stdin ""
ok "orca cache: second instance downloads nothing" "$(downloads)" 0
ok "orca cache: second instance gets the file" "$(cat "$oc/got")" "fake appimage"

echo broken >"$cached/1.4.300/orca-linux.AppImage"
orca_run stdin ""
ok "orca cache: a broken file is downloaded again" "$(downloads) $(cat "$cached/1.4.300/orca-linux.AppImage")" "1 fake appimage"

orca_yml 1.4.301 "$(b64_sum "$oc/yml")"
orca_run stdin ""
ok "orca cache: wrong SHA-512, the server downloads itself" "$(grep -c -- '^pod exec --user dev orca-pods-server orca-update --no-restart$' "$oc/log")" 1
ok "orca cache: wrong SHA-512, nothing sent or kept" "$(grep -c -- '--stdin' "$oc/log"; [ ! -e "$cached/1.4.301" ] && echo gone)" "0
gone"

orca_yml '1.4;id' "$(b64_sum "$oc/app")"
orca_run stdin ""
ok "orca cache: odd version in the description refused" "$(downloads; grep -c -- '--stdin' "$oc/log")" "0
0"

orca_yml 1.4.241 "$(b64_sum "$oc/app")"
orca_run "" 1.4.241
ok "orca cache: older image, no download on the host" "$(grep -c '^curl' "$oc/log")" 0
ok "orca cache: older image downloads itself" "$(grep -c -- '^pod exec --user dev orca-pods-server orca-update --no-restart 1.4.241$' "$oc/log")" 1
orca_run stdin 1.4.241
ok "orca cache: a given version" "$(grep -c 'releases/download/v1.4.241/latest-linux.yml$' "$oc/log"; grep -c -- '--stdin 1.4.241$' "$oc/log")" "1
1"

orca_yml 1.4.302 "$(b64_sum "$oc/app")"
orca_run stdin ""
ok "orca cache: the two versions installed last stay" "$(ls "$cached" | tr '\n' ' ')" "1.4.241 1.4.302 recent "

# The container side checks its arguments before it touches the network.
ok "orca-update: features" "$(bash server/bin/orca-update --features)" stdin

# A lock orcad left in the previous container goes, a lock Orca can check itself or one with orcad running stays.
mkdir -p "$tmp/sl/bin" "$tmp/sl/root"
stale() { # PID namespace in the lock, exit code of pgrep
  printf '#!/bin/sh\nexit %s\n' "$2" >"$tmp/sl/bin/pgrep"; chmod +x "$tmp/sl/bin/pgrep"
  printf '{"pid":7,"linuxPidNs":"%s","role":"orcad"}' "$1" >"$tmp/sl/root/orcad.lock"
  PATH="$tmp/sl/bin:$PATH" sh server/bin/orca-stale-lock "$tmp/sl/root" >/dev/null
  [ -e "$tmp/sl/root/orcad.lock" ] && echo kept || echo removed
}
own_ns=$(readlink /proc/self/ns/pid | sed 's/^pid://')
ok "orca-stale-lock: lock of another PID namespace removed" "$(stale '[1]' 1)" removed
ok "orca-stale-lock: lock of the own PID namespace kept" "$(stale "$own_ns" 1)" kept
ok "orca-stale-lock: kept while an orcad runs" "$(stale '[1]' 0)" kept
rm -f "$tmp/sl/root/orcad.lock"
ok "orca-stale-lock: no lock, nothing to do" "$(sh server/bin/orca-stale-lock "$tmp/sl/root"; echo $?)" 0
ok "orca-serve clears a stale lock before the first serve" \
  "$(awk '/^orca-stale-lock$/ { l = NR } /^while :; do$/ { w = NR } END { print (l && l < w) ? "ok" : "bad" }' server/bin/orca-serve)" ok
bash server/bin/orca-update --stdin 2>/dev/null; ok "orca-update: --stdin needs a version" $? 1
bash server/bin/orca-update --check --stdin 1.4.300 2>/dev/null; ok "orca-update: --stdin with --check refused" $? 1
bash image/bin/orca-release install "$tmp/none" "" --stdin 2>/dev/null; ok "orca-release: --stdin needs a version" $? 1
bash image/bin/orca-release install "$tmp/none" 1.4.300 --other 2>/dev/null; ok "orca-release: unknown option refused" $? 1

# put runs the commands meant for the server in a local folder that stands for /home/dev.
mkdir -p "$tmp/put/home" "$tmp/put/src/proj/node_modules/x" "$tmp/put/src/proj/.next" "$tmp/put/src/proj/sub"
echo a >"$tmp/put/src/proj/a.txt"; echo b >"$tmp/put/src/proj/sub/b.txt"
touch "$tmp/put/src/proj/node_modules/x/i.js" "$tmp/put/src/proj/.next/c"
echo e >"$tmp/put/src/one.env"
put_run() {
  PUT_HOME=$tmp/put/home PODS_SOURCED=1 sh -c '. ./op-server.sh; cd "${PUT_CWD:-.}"; require_running() { :; }
    pod() { while [ "$1" != orca-pods-server ]; do shift; done; shift; (cd "$PUT_HOME" && "$@"); }
    put_files "$@"' sh "$@" 2>&1
  echo "rc=$?"
}
ok "put: folder with excludes" "$(put_run --exclude node_modules --exclude=.next "$tmp/put/src/proj")" \
  "Copied $tmp/put/src/proj to /home/dev/projects/proj.
rc=0"
ok "put: excluded parts left out" "$(cd "$tmp/put/home/projects" && find proj | sort | tr '\n' ' ')" \
  "proj proj/a.txt proj/sub proj/sub/b.txt "
ok "put: a name already there is refused" "$(put_run "$tmp/put/src/proj/")" \
  "/home/dev/projects/proj is already in the server, nothing copied. Pick another folder or remove it: sh shell
rc=1"
ok "put: file into a new folder" "$(put_run "$tmp/put/src/one.env" projects/proj/conf)" \
  "Copied $tmp/put/src/one.env to /home/dev/projects/proj/conf/one.env.
rc=0"
ok "put: file content" "$(cat "$tmp/put/home/projects/proj/conf/one.env")" e
ok "put: . takes the name of the folder" "$(PUT_CWD=$tmp/put/src/proj/sub put_run . other)" \
  "Copied $tmp/put/src/proj/sub to /home/dev/other/sub.
rc=0"
ok "put: missing source" "$(put_run "$tmp/put/src/missing")" "$tmp/put/src/missing does not exist.
rc=1"
usage_line="Usage: sh put [--exclude PATTERN]... SOURCE [FOLDER in the server, default: projects]
rc=1"
ok "put: no source" "$(put_run)" "$usage_line"
ok "put: unknown option" "$(put_run --force "$tmp/put/src/proj")" "$usage_line"
ok "put: --exclude without a pattern" "$(put_run "$tmp/put/src/proj" --exclude)" "$usage_line"
ok "put: three paths" "$(put_run a b c)" "$usage_line"
ok "put: the root is refused" "$(put_run /)" "Copy a file or a folder, not /.
rc=1"

# doctor compares a fresh lookup with the firewall of the running server, status shows what it has.
mkdir -p "$tmp/store/server"
printf 'git.internal.example 10.0.0.9 443\n' >"$tmp/store/server/allow"
ok "allow: doctor sees a changed address" \
  "$(allow_run 'git.internal.example:443 missing.internal.example:443 10.1.2.3:22' 'instance_running() { :; }; allow_doctor' | tr '\n' '|')" \
  "WARNING: PODS_ALLOW: git.internal.example:443 is now 10.0.0.5, the firewall has 10.0.0.9. Run: sh refresh|WARNING: PODS_ALLOW: missing.internal.example does not resolve on this host, missing.internal.example:443 stays blocked.|WARNING: PODS_ALLOW: 10.1.2.3:22 is now 10.1.2.3, the firewall has no address for it. Run: sh refresh|"
ok "allow: doctor of a stopped server only resolves" \
  "$(allow_run 'git.internal.example:443' 'instance_running() { return 1; }; allow_doctor')" "OK    PODS_ALLOW: git.internal.example:443 at 10.0.0.5"
ok "network: status" "$(PODS_PUBLISH='3000 5173' allow_run 'git.internal.example:443 missing.internal.example:443' status_network | tr '\n' '|')" \
  "|Network|  Published 127.0.0.1:3000, 127.0.0.1:5173|  Allowed   git.internal.example:443 at 10.0.0.9|  Blocked   missing.internal.example:443, did not resolve or was refused: sh refresh|"
ok "allow: doctor and status name an entry that is gone from PODS_ALLOW" \
  "$(allow_run '' 'instance_running() { :; }; allow_doctor; status_network' | tr '\n' '|')" \
  "WARNING: PODS_ALLOW no longer lists git.internal.example:443, the firewall still has it. Run: sh refresh||Network|  Allowed   git.internal.example:443, no longer in PODS_ALLOW, close it: sh refresh|"
printf 'gone.internal.example 10.0.0.9 443\n' >"$tmp/store/server/allow"
ok "allow: doctor sees a name that stopped resolving" "$(allow_run 'gone.internal.example:443' 'instance_running() { :; }; allow_doctor')" \
  "WARNING: PODS_ALLOW: gone.internal.example no longer resolves on this host, the firewall still has 10.0.0.9 for gone.internal.example:443. Run: sh refresh"
ok "allow: doctor does not advise a refresh for a refused address" "$(allow_run '127.0.0.1:443' 'removed_targets() { :; }; instance_running() { :; }; allow_doctor')" \
  "WARNING: PODS_ALLOW: 127.0.0.1:443 is 127.0.0.1, the host, a local address or the container network, which stays closed."

# refresh on a running server: what reaches nft, /etc/hosts and the store. DNS is a file here.
rf=$tmp/refresh; mkdir -p "$rf/run/x" "$tmp/store/server"
rf_hosts="127.0.0.1	localhost localhost.localdomain
10.9.9.9	other.example git.internal.example
10.89.0.3	orca-pods-server"
refresh() { # PODS_ALLOW [code after the stubs]
  : >"$rf/log"
  PODS_SOURCED=1 PODS_ALLOW=$1 R=$rf sh -c '. ./op-server.sh; set +e
    RUNROOT=$R/run
    getent() { awk -v n="$2" "\$1 == n { print \$2, \"STREAM\" }" "$R/dns"; }
    host_addresses() { cat "$R/own"; }
    ip() { :; }
    running() { [ ! -e "$R/stopped" ]; }
    load_fw() { echo load >>"$R/log"; cat >"$R/new"; [ ! -e "$R/broken" ] || return 1; mv "$R/new" "$R/fw"; }
    pod() {
      case "$*" in
        *HostsPath*) echo "$R/run/x/hosts" ;;
        *Config.Env*) echo "[PATH=/usr/bin]" ;;
        "network inspect"*) echo "\"subnet\": \"10.89.0.0/24\"" ;;
        "unshare cat"*) shift; "$@" ;;
        "unshare sh"*) echo hosts >>"$R/log"; shift; "$@" ;;
        *) echo "unexpected: pod $*" >>"$R/log" ;;
      esac
    }
    '"${2:-}"'
    refresh_allow' 2>&1
}
rf_log() { tr '\n' ' ' <"$rf/log"; }
rf_allow() { tr '\n' '|' <"$tmp/store/server/allow"; }
rf_pairs() { sed -n 's/.*tcp dport { \(.*\) } accept/\1/p' "$rf/fw"; }
echo 192.168.1.20 >"$rf/own"; : >"$rf/dns"
printf '%s\n' "$rf_hosts" >"$rf/run/x/hosts"
inode=$(stat -c %i "$rf/run/x/hosts")
git_two='git.internal.example:443 git.internal.example:22 10.1.2.3:5432'
refresh "$git_two" >/dev/null
ok "refresh: without the VPN only the literal address is open" "$(rf_pairs):$(rf_allow)" "10.1.2.3 . 5432:10.1.2.3 10.1.2.3 5432|"
ok "refresh: no change" "$(refresh "$git_two" | tail -n 1):$(rf_log)" "PODS_ALLOW: no change.:"
echo 'git.internal.example 10.0.0.5' >"$rf/dns"
out=$(refresh "$git_two"); rc=$?
ok "refresh: a new name opens all its ports" "$rc:$(rf_pairs)" "0:10.0.0.5 . 443, 10.0.0.5 . 22, 10.1.2.3 . 5432"
ok "refresh: says what it opened" "$(printf '%s\n' "$out" | tr '\n' '|')" \
  "Opened git.internal.example:443 at 10.0.0.5|Opened git.internal.example:22 at 10.0.0.5|PODS_ALLOW: firewall updated, the server kept running.|"
ok "refresh: /etc/hosts gets the name once, other entries stay" "$(cat "$rf/run/x/hosts")" "10.0.0.5	git.internal.example
127.0.0.1	localhost localhost.localdomain
10.9.9.9	other.example
10.89.0.3	orca-pods-server"
ok "refresh: /etc/hosts is written in place" "$(stat -c %i "$rf/run/x/hosts")" "$inode"
ok "refresh: unchanged again" "$(refresh "$git_two" | tail -n 1):$(rf_log)" "PODS_ALLOW: no change.:"
printf 'git.internal.example 10.0.0.%s\n' 8 5 >"$rf/dns"
ok "refresh: another order of the same addresses is no change" "$(refresh "$git_two" | tail -n 1):$(rf_log)" "PODS_ALLOW: no change.:"
echo 'git.internal.example 10.0.0.6' >"$rf/dns"
refresh "$git_two" >/dev/null
ok "refresh: changed address" "$(rf_pairs):$(grep git "$rf/run/x/hosts")" "10.0.0.6 . 443, 10.0.0.6 . 22, 10.1.2.3 . 5432:10.0.0.6	git.internal.example"
echo 10.7.0.2 >>"$rf/own"
refresh "$git_two" >/dev/null
ok "refresh: a new address of the host reloads the firewall, /etc/hosts stays" "$(rf_log):$(grep -c 'ip daddr { 192.168.1.20, 10.7.0.2 } drop' "$rf/fw")" "load :1"
echo 'git.internal.example 10.0.0.7' >"$rf/dns"; touch "$rf/broken"
before="$(rf_allow)$(cat "$rf/fw" "$rf/run/x/hosts")"
out=$(refresh "$git_two"); rc=$?
ok "refresh: a failed load keeps rules, /etc/hosts and state" "$rc:$out:$(rf_log)" "1:The new firewall did not load, the old rules stay.:load "
ok "refresh: nothing else changed after a failed load" "$(rf_allow)$(cat "$rf/fw" "$rf/run/x/hosts")" "$before"
rm "$rf/broken"
out=$(refresh "$git_two" 'update_hosts() { return 1; }'); rc=$?
ok "refresh: a failed /etc/hosts is an error" "$rc:$(rf_allow | grep -c 10.0.0.7)" "1:0"
refresh "$git_two" >/dev/null
ok "refresh: the next one finishes the job" "$(rf_log):$(rf_allow | grep -c 10.0.0.7)" "load hosts :1"
echo 'db.internal.example 127.0.0.1' >>"$rf/dns"
out=$(refresh "$git_two db.internal.example:5432"); rc=$?
ok "refresh: a refused address warns, the rest works" "$rc:$(printf '%s\n' "$out" | head -n 1):$(rf_pairs)" \
  "0:WARNING: PODS_ALLOW: db.internal.example:5432 is 127.0.0.1, the host, a local address or the container network, which stays closed.:10.0.0.7 . 443, 10.0.0.7 . 22, 10.1.2.3 . 5432"
echo 10.0.0.7 >>"$rf/own"
refresh "$git_two" >/dev/null
ok "refresh: a target that became the host is closed" "$(rf_pairs)" "10.1.2.3 . 5432"
echo 192.168.1.20 >"$rf/own"; refresh "$git_two" >/dev/null
: >"$rf/dns"
out=$(refresh "$git_two"); rc=$?
ok "refresh: a lost name is closed" "$rc:$(rf_pairs):$(grep -c git "$rf/run/x/hosts"):$(printf '%s\n' "$out" | grep -c '^Closed git')" "0:10.1.2.3 . 5432:0:2"
echo 'git.internal.example 10.0.0.5' >"$rf/dns"; refresh "$git_two" >/dev/null; refresh '' >/dev/null
ok "refresh: entries gone from PODS_ALLOW are closed" "$(rf_pairs):$(rf_allow):$(cat "$rf/run/x/hosts")" "::127.0.0.1	localhost localhost.localdomain
10.9.9.9	other.example
10.89.0.3	orca-pods-server"
refresh "$git_two" 'ip() { return 1; }' >/dev/null
ok "refresh: unreadable host addresses change nothing" "$?:$(rf_log)" "1:"
( PODS_CONTAINERS=1; export PODS_CONTAINERS; refresh "$git_two" ) >/dev/null
ok "refresh: a changed PODS_CONTAINERS does not open port 80" "$(grep -c 'dport 80 ' "$rf/fw")" 0
touch "$rf/stopped"
out=$(refresh "$git_two"); rc=$?
ok "refresh: a stopped server stays stopped" "$rc:$out:$(rf_log)" "0:The server is not running, nothing to refresh. The next start resolves PODS_ALLOW.:"
ok "hosts: localhost and comments stay" "$(printf '127.0.0.1\tlocalhost\n# localhost\n' | allow_run '' 'hosts_with "" localhost')" "127.0.0.1	localhost
# localhost"
rm -rf "$tmp/store/server"

# The lock: one command of an instance at a time, not inherited by what it starts.
mkdir -p "$tmp/store/server"
lock_run() { PODS_SOURCED=1 L=$tmp/lock.log sh -c '. ./op-server.sh; '"$1" 2>/dev/null; }
: >"$tmp/lock.log"
lock_run 'f() { echo a >>"$L"; sleep 1; echo a >>"$L"; }; locked f' &
sleep 0.4
lock_run 'f() { echo b >>"$L"; }; locked f'; wait
ok "lock: the second command waits" "$(tr '\n' ' ' <"$tmp/lock.log")" "a a b "
lock_run 'f() { sleep 5 & }; locked f'
ok "lock: a process left behind does not hold it" "$(flock -n "$tmp/store/server/lock" echo free)" free
lock_run 'f() { set +e; return 3; }; locked f'; ok "lock: keeps the exit status" $? 3
rm -rf "$tmp/store/server"

# The service: a burst is one change, a change during the tries starts them over, none is lost.
watch_run() { # seconds that feed events, shell code
  : >"$tmp/watch.log"
  { eval "$1"; } | PODS_SOURCED=1 L=$tmp/watch.log sh -c '. ./op-server.sh; WATCH_TRIES=3 WATCH_PAUSE=0.5
    note() { echo refresh >>"$L"; }; watch_events note'
  echo "rc=$?" >>"$tmp/watch.log"
}
watched() { grep -c refresh "$tmp/watch.log"; }
watch_run 'sleep 2.3'; ok "watch: the start is followed by its tries only" "$(watched):$(tail -n 1 "$tmp/watch.log")" "3:rc=1"
watch_run 'sleep 1.9; for i in $(seq 200); do echo event; done; sleep 2'
ok "watch: a burst after the tries is one change" "$(watched)" 6
watch_run 'sleep 0.75; echo event; sleep 2.2'; ok "watch: an event during the tries starts them over" "$(watched)" 4

# The unit: outside installed_instances, bound to the unit of the server, kept in line with PODS_ALLOW.
wx=$tmp/watch-unit; mkdir -p "$wx/systemd/user" "$wx/orca-pods"
watch_setup() { # PODS_ALLOW state of the main unit
  : >"$wx/log"
  XDG_CONFIG_HOME=$wx PODS_SOURCED=1 PODS_ALLOW=$1 S=$2 L=$wx/log sh -c '. ./op-server.sh
    systemctl() { case "$*" in *is-active*) echo "$S" ;; *) echo "$*" >>"$L" ;; esac; }
    [ "$S" = none ] || write_unit; setup_watch; installed_instances | cut -d" " -f1'
}
wu=$wx/systemd/user/refresh-orca-pods-server.service
watch_setup 'git.internal.example:443' none >/dev/null
ok "watch unit: none without an installed instance" "$(test -e "$wu" && echo there):$(cat "$wx/log")" ":"
watch_setup '' active >/dev/null
ok "watch unit: none without PODS_ALLOW" "$(test -e "$wu" && echo there):$(cat "$wx/log")" ":"
ok "watch unit: no instance of its own" "$(watch_setup 'git.internal.example:443' activating)" server
ok "watch unit: enabled and started without waiting" "$(tr '\n' '|' <"$wx/log")" \
  "--user daemon-reload|--user -q enable refresh-orca-pods-server.service|--user restart --no-block refresh-orca-pods-server.service|"
ok "watch unit: bound to the server" "$(grep -c -x -e 'BindsTo=orca-pods-server.service' -e 'After=orca-pods-server.service' -e 'WantedBy=orca-pods-server.service' "$wu")" 3
watch_setup 'git.internal.example:443' active >/dev/null
ok "watch unit: unchanged, only started" "$(cat "$wx/log")" "--user start --no-block refresh-orca-pods-server.service"
watch_setup '' active >/dev/null
ok "watch unit: gone with PODS_ALLOW" "$(test -e "$wu" && echo there):$(grep -c disable "$wx/log")" ":1"

# The pull service: one for all instances, outside installed_instances, pulled in by every unit.
px=$tmp/pull-unit; mkdir -p "$px/systemd/user" "$px/orca-pods"
pu=$px/systemd/user/pull-orca-pods.service
pm=$px/systemd/user/orca-pods-server.service
ok "pull unit: written with the unit, no instance of its own" \
  "$(XDG_CONFIG_HOME=$px PODS_SOURCED=1 sh -c '. ./op-server.sh; write_unit; installed_instances | cut -d" " -f1')" server
ok "pull unit: wanted and waited for, not required" \
  "$(grep -c -x -e 'Wants=network-online.target pull-orca-pods.service' -e 'After=network-online.target pull-orca-pods.service' "$pm"):$(grep -c '^Requires' "$pm")" "2:0"
ok "pull unit: runs pull-all once, not enabled" \
  "$(grep -c -x -e 'ExecStart=/.* pull-all' -e 'Type=oneshot' -e 'RemainAfterExit=yes' "$pu"):$(grep -c Install "$pu")" "3:0"
pull_inst() { # name enabled? PODS_PULL
  printf 'PODS_PULL=%s\n' "$3" >"$px/orca-pods/$1.env"
  printf '[Service]\nEnvironment=PODS_CONFIG=%s\nEnvironment=PODS_INSTANCE=%s\n' "$px/orca-pods/$1.env" "$1" \
    >"$px/systemd/user/orca-pods-$1.service"
  [ "$2" = no ] || echo "orca-pods-$1.service" >>"$px/enabled"
}
pull_run() { # function, failing instance
  XDG_CONFIG_HOME=$px PODS_SOURCED=1 F=$2 E=$px/enabled sh -c '. ./op-server.sh; set +e
    systemctl() { case "$*" in "--user -q is-enabled "*) grep -qx "$4" "$E" ;; esac; }
    for_instance() { echo "for $1 $2 $3"; [ "$1" != "$F" ]; }
    "$1"; echo "rc=$?"' sh "$1" 2>&1
}
rm -f "$pm"; : >"$px/enabled"
pull_inst a yes 1; pull_inst b no 1; pull_inst c yes 1
ok "pull-all: enabled instances one after the other, the others skipped" "$(pull_run pull_all '')" "=== a
for a $px/orca-pods/a.env pull_instance
=== b
Does not start at boot, skipped.
=== c
for c $px/orca-pods/c.env pull_instance
rc=0"
ok "pull-all: a failure goes on with the next and fails at the end" "$(pull_run pull_all a | tr '\n' '|')" \
  "=== a|for a $px/orca-pods/a.env pull_instance|WARNING: could not pull the image of instance a, it starts with the last one.|=== b|Does not start at boot, skipped.|=== c|for c $px/orca-pods/c.env pull_instance|rc=1|"
pull_one() { # PODS_PULL
  PODS_SOURCED=1 PODS_PULL=$1 PODS_STORE=$tmp/pull-store sh -c '. ./op-server.sh; set +e
    image_from_instance() { echo copy; }; update_image() { echo pull; }; pull_instance' 2>&1
}
ok "pull-all: an instance copies, then pulls" "$(pull_one 1 | tr '\n' ' ')" "copy pull "
ok "pull-all: PODS_PULL=0 keeps its image" "$(pull_one 0)" "PODS_PULL=0, skipped."
ok "pull-all: no store of the default instance" "$(XDG_CONFIG_HOME=$px PODS_STORE=$tmp/pull-def PODS_SOURCED=1 sh -c '. ./op-server.sh
  pull_all() { :; }; main pull-all'; test -e "$tmp/pull-def" && echo created)" ""
out=$(XDG_CONFIG_HOME=$px PODS_SOURCED=1 sh -c 'unset PODS_CONFIG; . ./op-server.sh; main pull-all' sh -i a 2>&1)
ok "pull-all: takes no -i" "$?:$out" "1:pull-all takes no -i, it is not about one instance."
# units: every installed instance again, with its own settings, then one reload.
ok "units: every instance, then a reload" "$(pull_run write_units '' | tr '\n' '|')" \
  "for a $px/orca-pods/a.env write_unit|for b $px/orca-pods/b.env write_unit|for c $px/orca-pods/c.env write_unit|Units written for: a, b, c.|rc=0|"
rm -f "$px"/systemd/user/orca-pods-*.service
ok "units: nothing without an instance" "$(pull_run write_units '')" "rc=0"
ok "self-update: the new script writes the units" "$(grep -c '^    self-update) self_update; "$(readlink -f "$0")" units; restart_watches ;;$' op-server.sh)" 1
for v in 10.0.0.5 255.255.255.255; do allow_run '' "is_ipv4 $v"; ok "ipv4: $v" $? 0; done
for v in 10.0.0 10.0.0.256 a.b.c.d 1.2.3.4.5; do allow_run '' "is_ipv4 $v"; ok "ipv4: $v is not" $? 1; done

# Host UID of dev, namespace ID 30101: from the running user namespace, else /etc/subuid in file order.
me=$(id -un)
host_uid() { # subuid-lines live-map
  printf '%b\n' "$1" >"$tmp/subuid"
  ( SUBUID_FILE=$tmp/subuid; LIVE_MAP=$2
    pod() { [ "$*" = "unshare cat /proc/self/uid_map" ] && [ -n "$LIVE_MAP" ] && printf '%b\n' "$LIVE_MAP"; }
    dev_host_uid 2>/dev/null )
}
ok "subuid: one line" "$(host_uid "$me:100000:65536" '')" 130100
ok "subuid: two adjacent lines" "$(host_uid "$me:100000:65536\n$me:165536:100000" '')" 130100
ok "subuid: first line shorter than 30101 IDs" "$(host_uid "$me:100000:30000\n$me:200000:65536" '')" 200100
ok "subuid: lines of other users skipped" "$(host_uid "other:100000:65536\n$me:165536:65536" '')" 195636
ok "subuid: line by UID" "$(host_uid "$(id -u):100000:65536" '')" 130100
ok "subuid: live map wins" "$(host_uid "$me:100000:65536" "0 $(id -u) 1\n1 300000 20000\n20001 400000 65536")" 410100
ok "subuid: live map without dev falls back" "$(host_uid "$me:100000:65536" "0 $(id -u) 1\n1 300000 1000")" 130100
ok "subuid: too few IDs" "$(host_uid "$me:100000:30000" ''; echo " $?")" " 1"
ok "subuid: no line" "$(host_uid "other:100000:65536" ''; echo " $?")" " 1"

# Subordinate IDs for nested containers: the range doctor proposes, from fixture files and a getent stub.
nested_files() { # subuid subgid [login.defs] [nsswitch] [passwd] [group]
  printf '%b\n' "$1" >"$tmp/n-subuid"; printf '%b\n' "$2" >"$tmp/n-subgid"
  printf '%b\n' "${3:-SUB_UID_MIN 100000\nSUB_UID_MAX 600100000\nSUB_GID_MIN 100000\nSUB_GID_MAX 600100000}" >"$tmp/n-defs"
  printf '%b\n' "${4:-passwd: files systemd\ngroup: files [SUCCESS=merge] systemd\nsubid: files}" >"$tmp/n-nss"
  printf '%b\n' "${5:-root:x:0:0::/root:/bin/sh\nnobody:x:65534:65534::/:/bin/false}" >"$tmp/n-passwd"
  printf '%b\n' "${6:-root:x:0:\nnobody:x:65534:}" >"$tmp/n-group"
  N=$tmp PODS_SOURCED=1 sh -c '. ./op-server.sh; set +e
    SUBUID_FILE=$N/n-subuid SUBGID_FILE=$N/n-subgid LOGIN_DEFS=$N/n-defs NSSWITCH=$N/n-nss
    getent() { cat "$N/n-$1"; }
    nested_ids_files' 2>&1
}
cmd_of() { printf '%s\n' "$1" | sed -n 's/^ *\(sudo usermod .*\)$/\1/p'; }
out=$(nested_files "$me:100000:65536" "$me:100000:65536"); rc=$?
ok "nested ids: single user fails" $rc 1
ok "nested ids: single user command" "$(cmd_of "$out")" "sudo usermod --add-subuids 165536-296607 --add-subgids 165536-296607 $me"
out=$(nested_files "other:100000:65536\n$me:165536:65536\nthird:231072:65536" "other:100000:65536\n$me:165536:65536\nthird:231072:65536")
ok "nested ids: several users" "$(cmd_of "$out")" "sudo usermod --add-subuids 296608-427679 --add-subgids 296608-427679 $me"
out=$(nested_files "other:100000:65536\n$me:200000:65536" "other:100000:65536\n$me:200000:65536")
ok "nested ids: a gap too small is skipped" "$(cmd_of "$out")" "sudo usermod --add-subuids 265536-396607 --add-subgids 265536-396607 $me"
out=$(nested_files "other:100000:65536\n$me:400000:65536" "other:100000:65536\n$me:400000:65536")
ok "nested ids: a large enough gap is used" "$(cmd_of "$out")" "sudo usermod --add-subuids 165536-296607 --add-subgids 165536-296607 $me"
out=$(nested_files "$me:524288:65536" "$me:524288:65536" "SUB_UID_MIN 524288\nSUB_UID_MAX 600100000\nSUB_GID_MIN 524288\nSUB_GID_MAX 600100000")
ok "nested ids: Fedora SUB_UID_MIN 524288" "$(cmd_of "$out")" "sudo usermod --add-subuids 589824-720895 --add-subgids 589824-720895 $me"
out=$(nested_files "other:100000:400000\n$me:500000:65536" "other:100000:400000\n$me:500000:65536"); rc=$?
ok "nested ids: no block below 524288 fails" $rc 1
ok "nested ids: no block below 524288, no command" "$(cmd_of "$out")" ""
out=$(nested_files "$me:100000:65536" "$me:100000:65536" "" "" "root:x:0:0::/root:/bin/sh\nremote:x:200000:200000::/home/remote:/bin/sh")
ok "nested ids: an account UID inside the candidate is skipped" "$(cmd_of "$out")" "sudo usermod --add-subuids 200001-331072 --add-subgids 200001-331072 $me"
out=$(nested_files "$me:100000:65536" "$me:100000:65536" "SUB_UID_MIN 100000\nSUB_UID_MAX 200000\nSUB_GID_MIN 100000\nSUB_GID_MAX 200000"); rc=$?
ok "nested ids: no free block fails" $rc 1
ok "nested ids: no free block, no command" "$(cmd_of "$out")" ""
out=$(nested_files "$me:100000:65536\n$me:165536:131072" "$me:100000:65536\n$me:165536:131072"); rc=$?
ok "nested ids: enough already" $rc 0
ok "nested ids: enough already, no command" "$(cmd_of "$out")" ""
out=$(nested_files "$me:100000:30000\n$me:300000:35536\n$me:400000:100000" "$me:100000:30000\n$me:300000:35536\n$me:400000:100000"); rc=$?
ok "nested ids: ranges split over several lines" $rc 0
out=$(nested_files "$me:100000:65536\n$me:165536:131072" "$me:100000:65536")
ok "nested ids: only GIDs missing" "$(cmd_of "$out")" "sudo usermod --add-subgids 296608-427679 $me"
out=$(nested_files "$me:100000:65536" "$me:100000:65536" "" "passwd: files systemd\ngroup: files systemd\nsubid: sss"); rc=$?
ok "nested ids: subid from sss fails" $rc 1
ok "nested ids: subid from sss, no command" "$(cmd_of "$out")" ""
out=$(nested_files "$me:100000:65536" "$me:100000:65536" "" "passwd: files sss\ngroup: files sss"); rc=$?
ok "nested ids: accounts from sss fail" $rc 1
ok "nested ids: accounts from sss, no command" "$(cmd_of "$out")" ""
out=$(nested_files "$me:100000:65536\n$me:165536:131072" "$me:100000:65536\n$me:165536:131072" "" "passwd: files sss\ngroup: files"); rc=$?
ok "nested ids: accounts from sss, enough already" $rc 0

# The running user namespace: too small prints the migration steps and runs nothing.
live_map() { # uid_map gid_map [podman version]
  : >"$tmp/live.log"
  L=$tmp/live.log UMAP=$1 GMAP=$2 PV=${3:-5.4.2} PODS_SOURCED=1 sh -c '. ./op-server.sh; set +e
    podman() { echo "podman version $PV"; }
    pod() { echo "$*" >>"$L"
      case "$*" in "unshare cat /proc/self/uid_map") printf "%b\n" "$UMAP" ;; "unshare cat /proc/self/gid_map") printf "%b\n" "$GMAP" ;; *) return 1 ;; esac; }
    nested_live_map' 2>&1
}
small="0 1000 1\n1 100000 65536"
big="0 1000 1\n1 100000 65536\n65537 165536 131072"
out=$(live_map "$small" "$big"); rc=$?
ok "live map: too small fails" $rc 1
case "$out" in *"podman system migrate"*) r=ok ;; *) r=bad ;; esac; ok "live map: prints the migration" "$r" ok
ok "live map: runs nothing but reading the maps" "$(sort -u "$tmp/live.log" | tr '\n' ';')" "unshare cat /proc/self/gid_map;unshare cat /proc/self/uid_map;"
out=$(live_map "$big" "$small"); ok "live map: GIDs too small fail" $? 1
out=$(live_map "$big" "$big"); ok "live map: large enough" $? 0
out=$(live_map "$small" "$small" 4.9.3); rc=$?
ok "live map: old Podman skips" $rc 0
case "$out" in "SKIP  "*) r=ok ;; *) r=bad ;; esac; ok "live map: old Podman prints SKIP" "$r" ok
ok "live map: old Podman reads no map" "$(cat "$tmp/live.log")" ""

# PODS_CONTAINERS: only empty, 0 and 1. Without 1, doctor, install and start run no nested check.
for v in yes 2 ' '; do
  ( PODS_SOURCED=1 PODS_CONTAINERS=$v sh -c '. ./op-server.sh' ) >/dev/null 2>&1
  ok "PODS_CONTAINERS '$v' rejected" $? 1
done
for v in 0 1; do
  ( PODS_SOURCED=1 PODS_CONTAINERS=$v sh -c '. ./op-server.sh' ) >/dev/null 2>&1
  ok "PODS_CONTAINERS $v accepted" $? 0
done
flow() { # PODS_CONTAINERS command
  : >"$tmp/flow.log"
  L=$tmp/flow.log PODS_SOURCED=1 PODS_CONTAINERS=$1 sh -c '. ./op-server.sh; set +e
    log() { echo "$1" >>"$L"; }
    doctor() { log doctor; }; require_user() { log require_user; }; prepare_store() { log prepare_store; }
    nested_ids_files() { log nested_files; echo "FAIL  nested"; return 1; }; nested_live_map() { log nested_live; }
    check_secrets() { :; }; running() { return 1; }; teardown() { log teardown; }; update_image() { log update_image; }
    image_from_instance() { log image_from_instance; }
    write_unit() { log write_unit; }; systemctl() { log systemctl; }
    '"$2" >/dev/null 2>&1
  echo "$?:$(tr '\n' ' ' <"$tmp/flow.log")"
}
ok "doctor: default mode unchanged" "$(flow '' server_doctor)" "0:doctor "
ok "doctor: nested check with PODS_CONTAINERS=1" "$(flow 1 server_doctor)" "1:doctor nested_files "
ok "start: default mode, no nested check" "$(flow 0 '(start_server)' | cut -d: -f2 | grep -c nested)" 0
ok "start: refused before anything runs" "$(flow 1 '(start_server)')" "1:nested_files "
ok "install: refused before the unit" "$(flow 1 '(install_server)')" "1:doctor nested_files "

# Nested mode: the flags of the server container in both modes, from run_container itself.
flags() { # PODS_CONTAINERS
  PODS_SOURCED=1 PODS_INSTANCE=t PODS_CONTAINERS=$1 sh -c '. ./op-server.sh; set +e
    pod() { printf "%s\n" "$@" >&2; }; SERVER_IMAGE=${SERVER_IMAGE:-orca-pods}; [ "$CONTAINERS" != 1 ] || SERVER_IMAGE=sha123
    run_container --extra; echo "STORE=$STORE"' 2>&1 | tr '\n' ' '
}
f0=$(flags 0); f1=$(flags 1)
st=${f1##*STORE=}; st=${st% }
ok "flags: default mode unchanged" "$f0" "run -d --rm --name orca-pods-server --hostname orca-pods-t --network orca-pods-net --dns 1.1.1.1 --dns 9.9.9.9 --uidmap 0:1:65536 --gidmap 0:1:65536 --device /dev/net/tun --cap-drop=all --cap-add=NET_ADMIN --security-opt no-new-privileges --security-opt label=disable --read-only --tmpfs /tmp:rw,exec,size=2g,mode=1777 --tmpfs /run --memory 10g --pids-limit 4096 -p 127.0.0.1:6769:6768 --extra orca-pods STORE=$st "
ok "flags: nested mode" "$f1" "run -d --rm --name orca-pods-server --hostname orca-pods-t --network orca-pods-net --dns 1.1.1.1 --dns 9.9.9.9 --uidmap 0:1:165536 --gidmap 0:1:165536 --device /dev/net/tun --cap-drop=all --cap-add=NET_ADMIN,SETUID,SETGID --security-opt label=disable --security-opt unmask=/proc/* --security-opt seccomp=$st/seccomp-nested.json --read-only --tmpfs /tmp:rw,exec,size=2g,mode=1777 --tmpfs /run --env PODS_NESTED=1 --env XDG_RUNTIME_DIR=/run/user/30100 --env DOCKER_HOST=unix:///run/user/30100/podman/podman.sock --memory 10g --pids-limit 16384 -p 127.0.0.1:6769:6768 --extra sha123 STORE=$st "
for f in "$f0" "$f1"; do
  case "$f" in *" --uidmap 0:1:"*" --gidmap 0:1:"*" --memory 10g --pids-limit "*) r=ok ;; *) r=bad ;; esac
  ok "flags: map from 0:1: and limits in both modes" "$r" ok
done
fp=$(PODS_PUBLISH='3000 5173' flags 0)
case "$fp" in *" -p 127.0.0.1:6769:6768 -p 127.0.0.1:3000:3000 -p 127.0.0.1:5173:5173 --extra orca-pods "*) r=ok ;; *) r=bad ;; esac
ok "flags: PODS_PUBLISH on loopback only" "$r" ok
ok "flags: default mode passes no seccomp option" "$(printf '%s' "$f0" | grep -c seccomp)" 0

# Nested start: the order of the checks, the profile in the store, the helper for the Docker API.
nflow() { # PODS_CONTAINERS
  rm -rf "$tmp/nf"; mkdir -p "$tmp/nf/server"; : >"$tmp/nf.log"
  L=$tmp/nf.log NF=$tmp/nf PODS_SOURCED=1 PODS_STORE=$tmp/nf PODS_CONTAINERS=$1 sh -c '. ./op-server.sh; set +e
    log() { echo "$*" >>"$L"; }
    check_secrets() { :; }; running() { return 1; }; teardown() { :; }; update_image() { log update_image; }
    image_from_instance() { log image_from_instance; }
    nested_ids_files() { log nested_files; }; nested_live_map() { log nested_live; }
    check_image() { log "check_image $1"; }; check_home() { log check_home; }; check_proc() { log "check_proc:$1"; }
    grant_secrets() { log grant; }; prepare_dirs() { log prepare_dirs; }; start_network() { log network; }
    run_container() { log "run $SERVER_IMAGE $*"; }
    pod() { case "$1 $2" in "image exists") ;; "image inspect") echo sha123 ;; "exec -d") log "$*" ;; esac; }
    start_server' >/dev/null 2>&1
  echo "$?"
}
ok "nested start: runs" "$(nflow 1)" 0
ok "nested start: order" "$(cut -d' ' -f1-2 "$tmp/nf.log" | tr '\n' ' ')" "nested_files nested_live image_from_instance update_image check_image sha123 grant prepare_dirs check_home network run sha123 check_proc:$tmp/nf/server/proc-warning exec -d exec -d exec -d "
ok "nested start: /state without setuid and devices" "$(grep -c '^run .*dst=/state,nosuid,nodev ' "$tmp/nf.log")" 1
ok "nested start: warning kept in the store" "$(grep -c "^check_proc:$tmp/nf/server/proc-warning$" "$tmp/nf.log")" 1
ok "nested start: orca-serve, then the Docker API and healthcheck helpers" "$(grep '^exec' "$tmp/nf.log" | tr '\n' ' ')" "exec -d --user dev orca-pods-server orca-serve exec -d --user dev orca-pods-server orca-containers exec -d --user dev orca-pods-server orca-healthchecks "
ok "nested start: profile written to the store" "$(cmp -s "$tmp/nf/server/seccomp-nested.json" server/seccomp-nested.json; echo $?)" 0
ok "default start: runs" "$(nflow 0)" 0
ok "default start: no image check, no home check, no helper" "$(grep -c -e check_image -e check_home -e check_proc -e orca-containers "$tmp/nf.log")" 0
ok "default start: image by tag, /state as today" "$(grep -c '^run orca-pods .*dst=/state -v' "$tmp/nf.log")" 1
ok "default start: no profile in the store" "$(test -e "$tmp/nf/server/seccomp-nested.json" && echo found)" ""

# The image check: the image lists its own setuid files and file capabilities.
good='/usr/bin/newgidmap cap_setgid=ep
/usr/bin/newuidmap cap_setuid=ep'
imgcheck() { # scan output, scan exit code, [ID already in image-checked]
  rm -rf "$tmp/ic"; mkdir -p "$tmp/ic"; : >"$tmp/ic.log"
  [ -z "${3:-}" ] || printf '%s\n' "$3" >"$tmp/ic/image-checked"
  OUT=$1 RC=$2 IC=$tmp/ic L=$tmp/ic.log PODS_SOURCED=1 PODS_CONTAINERS=1 sh -c '. ./op-server.sh; set +e
    STORE=$IC; pod() { echo "$*" >>"$L"; [ -z "$OUT" ] || printf "%s\n" "$OUT"; return "$RC"; }
    check_image sha123' >/dev/null 2>&1
  echo "$?"
}
ok "image check: the server image passes" "$(imgcheck "$good" 0)" 0
ok "image check: result kept" "$(cat "$tmp/ic/image-checked")" sha123
ok "image check: no network, no capability but reading, NNP" "$(grep -c -- '^run --rm --network none --cap-drop=all --cap-add=DAC_READ_SEARCH --security-opt no-new-privileges .* sha123 ' "$tmp/ic.log")" 1
ok "image check: setuid file refused" "$(imgcheck "$good
setid /usr/bin/sudo" 0)" 1
ok "image check: a refused image is not kept" "$(test -e "$tmp/ic/image-checked" && echo kept)" ""
ok "image check: third file capability refused" "$(imgcheck "$good
/usr/bin/ping cap_net_raw=ep" 0)" 1
ok "image check: missing capability refused" "$(imgcheck '/usr/bin/newgidmap cap_setgid=ep' 0)" 1
ok "image check: missing getcap refused" "$(imgcheck "find: 'getcap': No such file or directory" 1)" 1
ok "image check: find error refused" "$(imgcheck "$good
find: '/x': Permission denied" 1)" 1
ok "image check: failed scan refused" "$(imgcheck "$good" 1)" 1
ok "image check: checked image not scanned again" "$(imgcheck '' 1 sha123):$(wc -l <"$tmp/ic.log")" "0:0"
ok "image check: another image scanned" "$(imgcheck "$good" 0 sha999):$(cat "$tmp/ic/image-checked")" "0:sha123"

# The home check: a setuid file of container root or setgid file of its group would work inside.
homecheck() { # find output, find exit code
  : >"$tmp/hc.log"
  OUT=$1 RC=$2 L=$tmp/hc.log PODS_SOURCED=1 PODS_CONTAINERS=1 sh -c '. ./op-server.sh; set +e
    pod() { echo "$*" >>"$L"; [ -z "$OUT" ] || printf "%s\n" "$OUT"; return "$RC"; }; check_home' >/dev/null 2>&1
  echo "$?"
}
ok "home check: clean home" "$(homecheck '' 0)" 0
ok "home check: searches setuid of ID 1 and setgid of group 1" "$(grep -c -e '-uid 1 -perm -4000' "$tmp/hc.log"):$(grep -c -e '-gid 1 -perm -2000' "$tmp/hc.log")" "1:1"
ok "home check: setuid file refused" "$(homecheck /home/x/bin/sh 0)" 1
ok "home check: find error refused" "$(homecheck '' 1)" 1

# The /proc check after a nested start: container root may write only the allowlist and known
# kernel leaks, which stay as a warning for status and doctor.
proccheck() { # find output, [a warning left from the last start]
  rm -rf "$tmp/pc"; mkdir -p "$tmp/pc"
  [ -z "${2:-}" ] || echo old >"$tmp/pc/proc-warning"
  OUT=$1 PC=$tmp/pc PODS_SOURCED=1 PODS_CONTAINERS=1 sh -c '. ./op-server.sh; set +e
    root_exec() { printf "%s\n" "$OUT"; return 1; }; check_proc "$PC/proc-warning"' >"$tmp/pc.out" 2>&1
  echo "$?"
}
allowed='/proc/sys/net/core/somaxconn
/proc/sys/kernel/shmmax'
ok "proc check: only the allowlist" "$(proccheck "$allowed" old):$(test -e "$tmp/pc/proc-warning" && echo kept)" "0:"
ok "proc check: cad_pid starts with a warning" "$(proccheck "$allowed
/proc/sys/kernel/cad_pid")" 0
ok "proc check: cad_pid warning printed" "$(grep -c '^WARNING: .*cad_pid' "$tmp/pc.out")" 1
ok "proc check: cad_pid warning kept" "$(grep -c 'cad_pid' "$tmp/pc/proc-warning")" 1
ok "proc check: another file refused" "$(proccheck "$allowed
/proc/sys/kernel/cad_pid
/proc/sys/kernel/core_pattern")" 1
ok "proc check: refusal names the file" "$(grep -c '^/proc/sys/kernel/core_pattern$' "$tmp/pc.out")" 1
ok "proc check: empty list refused" "$(proccheck '')" 1
warnshow() { # command
  rm -rf "$tmp/ws"; mkdir -p "$tmp/ws"; echo 'WARNING: test leak' >"$tmp/ws/proc-warning"
  WS=$tmp/ws PODS_SOURCED=1 PODS_CONTAINERS=1 sh -c '. ./op-server.sh; set +e
    STORE=$WS; running() { :; }; tailscale_state() { :; }; orca_versions() { :; }; pod() { :; }
    doctor() { :; }; nested_ids_files() { :; }; require_user() { :; }; prepare_store() { :; }; nested_live_map() { :; }
    '"$1" 2>&1 | grep -c 'WARNING: test leak'
}
ok "proc check: status shows the warning" "$(warnshow show_status)" 1
ok "proc check: doctor shows the warning" "$(warnshow server_doctor)" 1

# Port 80 only for a nested server, after every drop.
fw() { # role PODS_CONTAINERS
  PODS_SOURCED=1 PODS_CONTAINERS=$2 sh -c '. ./op-'"$1"'.sh; host_addresses() { echo 203.0.113.7; }; firewall_rules'
}
case "$(fw server 1)" in
  *'240.0.0.0/4'*'} drop'*'ip daddr { 203.0.113.7 } drop'*'tcp dport 443 accept'*'tcp dport 80 accept'*'meta l4proto udp accept'*) r=ok ;; *) r=bad ;; esac
ok "firewall: nested server accepts port 80 after the drops" "$r" ok
ok "firewall: default server, no port 80" "$(fw server 0 | grep -c 'dport 80 ')" 0
ok "firewall: client, no port 80" "$(fw client 1 | grep -c 'dport 80 ')" 0

# Nested processes are visible in the PID namespace of the server, so the helpers must not touch them.
ok "server/bin: pkill and pgrep stay in the own PID namespace" "$(grep -n -E '\b(pkill|pgrep)\b' server/bin/* | grep -v -e '--ns \$\$ --nslist pid' -e ':[0-9]*: *#')" ""

# The nested profile is the pinned upstream default plus sethostname, setdomainname and chroot.
if command -v jq >/dev/null; then
  ok "seccomp: pinned upstream default" "$(sha256sum server/seccomp-default.json | cut -d' ' -f1)" 9b755202516aee4b45d9d411ab800c20fe4f7af97166a93b7f07d5b16c1a4ecd
  three='["chroot", "setdomainname", "sethostname"]'
  ok "seccomp: the three are conditional in the default" "$(jq --argjson t "$three" '[.syscalls[] | select(.action == "SCMP_ACT_ERRNO" and (.names - $t) != .names)] | length' server/seccomp-default.json)" 2
  derived=$(jq -S --argjson t "$three" '.syscalls |= (map(if .action == "SCMP_ACT_ERRNO" then .names -= $t else . end | select(.names != []))
    + [{names: $t, action: "SCMP_ACT_ALLOW"}])' server/seccomp-default.json)
  ok "seccomp: nested profile differs only in the three syscalls" "$(jq -S . server/seccomp-nested.json 2>&1)" "$derived"
else
  echo "SKIP  seccomp profile, jq not installed"
fi
ok "seccomp: op-server.sh carries the profile" "$(PODS_SOURCED=1 sh -c '. ./op-server.sh; seccomp_profile' 2>&1 | cmp -s - server/seccomp-nested.json; echo $?)" 0

ok "help names PODS_CONTAINERS" "$(PODS_CONFIG="$tmp/none" PODS_STORE="$tmp/store" ./op-server.sh help | grep -c PODS_CONTAINERS)" 1
ok "server.env.example names PODS_CONTAINERS" "$(grep -c '^#PODS_CONTAINERS=1$' server.env.example)" 1

# The README command that deletes the nested store from the host, run as written. A fake podman
# drops "unshare", the paths below the home are what the container could have planted.
delcmd=$(sed -n '/^If the server no longer starts for step 1/,/^```$/p' README.md | grep '^podman unshare ')
ok "README delete command: default home of the server" "$(printf '%s' "$delcmd" | grep -c ' sh ~/.local/share/orca-pods/server/home$')" 1
mkdir -p "$tmp/fp" && printf '%s\n' '#!/bin/sh' 'shift; exec "$@"' >"$tmp/fp/podman" && chmod 755 "$tmp/fp/podman"
delrun() { # home
  PATH=$tmp/fp:$PATH sh -c "${delcmd% *} \"\$1\"" sh "$1" >/dev/null 2>&1
  echo "$?"
}
victim() { rm -rf "$tmp/victim"; mkdir -p "$tmp/victim/share/containers"; echo x >"$tmp/victim/share/containers/f"; }
rm -rf "$tmp/dh"; mkdir -p "$tmp/dh/.local/share/containers/storage"; echo x >"$tmp/dh/.local/share/containers/storage/f"
ok "README delete command: deletes the store" "$(delrun "$tmp/dh"):$(test -e "$tmp/dh/.local/share/containers" && echo left)" "0:"
ok "README delete command: keeps the rest of the home" "$(test -d "$tmp/dh/.local/share" && echo kept)" kept
victim; rm -rf "$tmp/dh"; mkdir -p "$tmp/dh"; ln -s "$tmp/victim" "$tmp/dh/.local"
ok "README delete command: link at .local refused" "$(delrun "$tmp/dh"):$(cat "$tmp/victim/share/containers/f")" "1:x"
victim; rm -rf "$tmp/dh"; mkdir -p "$tmp/dh/.local"; ln -s "$tmp/victim/share" "$tmp/dh/.local/share"
ok "README delete command: link at .local/share refused" "$(delrun "$tmp/dh"):$(cat "$tmp/victim/share/containers/f")" "1:x"
victim; rm -rf "$tmp/dh"; mkdir -p "$tmp/dh/.local/share"; ln -s "$tmp/victim/share/containers" "$tmp/dh/.local/share/containers"
ok "README delete command: link at containers removes only the link" "$(delrun "$tmp/dh"):$(cat "$tmp/victim/share/containers/f"):$(test -L "$tmp/dh/.local/share/containers" && echo left)" "0:x:"

# Inside a server with containers the outer firewall blocks the same targets, the tests say so.
NESTED_MARKER=$tmp/nested-marker
ok "no note outside a nested server" "$(nested_note)" ""
: >"$NESTED_MARKER"
case "$(nested_note)" in "WARNING: "*"outer firewall"*"./test.sh vm"*) r=ok ;; *) r=bad ;; esac
ok "note inside a nested server" "$r" ok
rm -f "$NESTED_MARKER"
for f in op-server.sh dev.sh; do
  ok "$f: isolation tests print the note" "$(sed -n '/^run_tests() {/,/^}/p' "$f" | grep -c '^  nested_note$')" 1
done

# Without a host UID for dev, nothing gets an ACL: setfacl with an empty user changes the owner entry.
acl_log=$tmp/acl.log
: >"$acl_log"
mkdir -p "$tmp/acl-secrets"
ACL_LOG=$acl_log ACL_DIR=$tmp PODS_SOURCED=1 sh -c '. ./op-server.sh; set +e
  dev_host_uid() { return 1; }; setfacl() { echo "$*" >>"$ACL_LOG"; }
  SECRETS=$ACL_DIR/acl-secrets; grant_secrets' >/dev/null 2>&1
ok "server: no UID, grant_secrets fails" $? 1
mkdir -p "$tmp/acl-run"
ACL_LOG=$acl_log ACL_DIR=$tmp PODS_SOURCED=1 sh -c '. ./op-client.sh; set +e
  dev_host_uid() { return 1; }; setfacl() { echo "$*" >>"$ACL_LOG"; }; getfacl() { :; }
  AUDIO=1; PULSE_SOCK=$ACL_DIR/sock; RUNROOT=$ACL_DIR/acl-run; share_audio' >/dev/null 2>&1
ok "client: no UID, share_audio fails" $? 1
ok "no ACL set without a UID" "$(cat "$acl_log")" ""
ok "client: every ACL checks the UID" "$(grep -n 'setfacl.*\$(dev_host_uid)' op-client.sh op-server.sh)" ""

# The vault keeps one random machine id: created once, reused afterwards, never the host's.
mkdir -p "$tmp/mid-open"
mid() { MID_OPEN=$tmp/mid-open PODS_SOURCED=1 sh -c '. ./op-client.sh; pod() { [ "$1" = unshare ] && shift; "$@"; }
  OPEN=$MID_OPEN; vault_machine_id && cat "$OPEN/machine-id"' 2>&1; }
first=$(mid)
case "$first" in *[!0-9a-f]*|"") r=bad ;; *) [ "${#first}" = 32 ] && r=ok || r=bad ;; esac
ok "client: machine id created, 32 hex digits" "$r" ok
ok "client: machine id reused" "$(mid)" "$first"
ok "client: machine id readable by the container" "$(stat -c %a "$tmp/mid-open/machine-id")" 644
ok "client: machine id is not the host's" "$([ "$first" = "$(cat /etc/machine-id 2>/dev/null)" ] && echo host)" ""
ok "client: no machine id of the host mounted" "$(grep -n 'src=/etc/machine-id\|/etc/machine-id:/' op-client.sh op-server.sh)" ""

# login checks the runroot before any Podman command, Podman would create it and block the next start.
login_run() { # state of the container, [runroot to create]
  rm -rf "$tmp/login-run" "$tmp/login.log"
  [ -z "${2:-}" ] || mkdir -p "$tmp/login-run"
  LOGIN_DIR=$tmp LOGIN_STATE=$1 PODS_SOURCED=1 sh -c '. ./op-client.sh; RUNROOT=$LOGIN_DIR/login-run
    pod() { echo "$*" >>"$LOGIN_DIR/login.log"; [ "$1" != container ] || echo "$LOGIN_STATE"; }
    tailscale_login' 2>"$tmp/login.err" >/dev/null
}
login_run true
ok "client: login while closed fails" $? 1
case "$(cat "$tmp/login.err")" in "The client is not running. Start it with "*" login from a second terminal.") r=ok ;; *) r=bad ;; esac
ok "client: login while closed says so" "$r" ok
ok "client: login while closed runs no Podman" "$(cat "$tmp/login.log" 2>/dev/null)" ""
ok "client: login while closed leaves no runroot" "$([ -e "$tmp/login-run" ] && echo left)" ""
login_run "" left
ok "client: login with leftover state fails" $? 1
case "$(cat "$tmp/login.err")" in *"running or left state behind"*) r=ok ;; *) r=bad ;; esac
ok "client: login with leftover state points to cleanup" "$r" ok
ok "client: login with leftover state runs no exec" "$(grep -c '^exec' "$tmp/login.log")" 0
login_run true left
ok "client: login while running succeeds" $? 0
ok "client: login while running brings Tailscale up" "$(grep -c '^exec orca-pods-client tailscale up' "$tmp/login.log")" 1

# logout: the same running check as login, a failure prints no success message.
ts_run() { # role function container-state exit-of-exec [runroot]
  rm -rf "$tmp/login-run" "$tmp/login.log"
  [ -z "${5:-}" ] || mkdir -p "$tmp/login-run"
  LOGIN_DIR=$tmp LOGIN_STATE=$3 LOGIN_EXIT=$4 PODS_SOURCED=1 sh -c '. ./op-$0.sh; RUNROOT=$LOGIN_DIR/login-run
    pod() { echo "$*" >>"$LOGIN_DIR/login.log"; [ "$1" != container ] || echo "$LOGIN_STATE"; [ "$1" != exec ] || return "$LOGIN_EXIT"; }
    "$1"' "$1" "$2" >"$tmp/login.out" 2>"$tmp/login.err"
}
for role in client server; do
  ts_run "$role" tailscale_logout true 0 left
  ok "$role: logout while running succeeds" $? 0
  ok "$role: logout runs tailscale logout" "$(grep -c "^exec .*orca-pods-$role tailscale logout" "$tmp/login.log")" 1
  case "$(cat "$tmp/login.out")" in "Logged out of Tailscale. Log in again, also with another account: "*" login"*) r=ok ;; *) r=bad ;; esac
  ok "$role: logout points to login" "$r" ok
  ts_run "$role" tailscale_logout false 0
  ok "$role: logout while stopped fails" $? 1
  ok "$role: logout while stopped runs no exec" "$(cat "$tmp/login.log" 2>/dev/null | grep -c '^exec')" 0
  case "$role:$(cat "$tmp/login.err")" in
    "client:The client is not running. Start it with "*" logout from a second terminal.") r=ok ;;
    "server:The server is not running. Run: "*" start") r=ok ;;
    *) r=bad ;;
  esac
  ok "$role: logout while stopped says so" "$r" ok
  ts_run "$role" tailscale_logout true 1 left
  ok "$role: failed logout fails" $? 1
  ok "$role: failed logout prints no success" "$(grep -c 'Logged out' "$tmp/login.out")" 0
  ts_run "$role" tailscale_login true 1 left
  ok "$role: failed login fails" $? 1
  case "$(cat "$tmp/login.err")" in *"log out first: "*" logout") r=ok ;; *) r=bad ;; esac
  ok "$role: failed login points to logout" "$r" ok
done

# The git settings are copied into the container home at install, no git config of the host is mounted.
ok "no git config of the host mounted" "$(grep -n -e '\.gitconfig:' -e 'HOME/\.gitconfig' op-server.sh op-client.sh lib/common.sh dev.sh)" ""

# Copying git settings at install. The host config and the one of dev in the server are files of
# the test, and writing runs the same code the server runs.
gitrun() { # host-config server-config shell-code, answers on stdin
  GIT_CONFIG_GLOBAL=$1 SRV=$2 PODS_SOURCED=1 sh -c '. ./op-server.sh; set +e
    server_git_put() { GIT_CONFIG_GLOBAL=$SRV bash -c "$GIT_PUT" bash "$1"; }
    server_git_get() { GIT_CONFIG_GLOBAL=$SRV git config --global --get "$1" 2>/dev/null | printable; }
    server_git_sections() { echo sections; }
    '"$3" 2>&1
}
srv() { git config --file "$tmp/srv.gitconfig" "$@"; }
for k in credential.helper credential.https://example.com.username include.path includeif.gitdir:~/w/.path \
  url.git@github.com:.insteadof http.extraheader http.https://example.com.proxy gpg.program sendemail.smtppass \
  commit.gpgsign tag.gpgsign user.signingkey core.sshcommand core.hookspath; do
  gitrun /dev/null /dev/null "git_skipped '$k'" >/dev/null; ok "git: $k never copied" $? 0
done
for k in user.name user.email alias.co core.pager pull.rebase init.defaultbranch; do
  gitrun /dev/null /dev/null "git_skipped '$k'" >/dev/null; ok "git: $k offered" $? 1
done

cat >"$tmp/host.gitconfig" <<'EOF'
[user]
	name = Example User
	email = example-user@example.com
	signingkey = ABC
[alias]
	co = checkout
	ml = "!f() { echo \"a\nb\"; }; f"
	q = "say \"hi\" \\ # ; x"
[core]
	pager = less -R
	sshCommand = ssh -i /home/example-user/.ssh/key
	quotepath
	fsync =
[credential]
	helper = store
[url "git@github.com:"]
	insteadOf = https://github.com/
[include]
	path = /nonexistent/example.gitconfig
[pull]
	rebase = true
[push]
	default = current
[safe]
	directory = /a
EOF
chmod 600 "$tmp/host.gitconfig"
printf '[alias]\n\tco = old\n[init]\n\tdefaultBranch = main\n' >"$tmp/srv.gitconfig"
out=$(printf 'y\ny\nmaybe\ny\nn\nq\n' | gitrun "$tmp/host.gitconfig" "$tmp/srv.gitconfig" 'git_offer "$SRV.keys"; git_write "$SRV.keys"')
case "$out" in *"Never copied"*credential.helper*url.git@github.com:.insteadof*include.path*) r=ok ;; *) r=bad ;; esac
ok "git: the skipped keys are listed" "$r" ok
case "$out" in *'[url "git@github.com:"]'*|*"[credential]"*|*"[safe]"*) r=bad ;; *) r=ok ;; esac
ok "git: no skipped section offered, none after quit" "$r" ok
case "$out" in *'  ml = !f() { echo "a\nb"; }; f'*) r=ok ;; *) r=bad ;; esac
ok "git: a newline in a value is shown escaped" "$r" ok
ok "git: copied count" "$(printf '%s\n' "$out" | tail -n 1)" "Copied 8 git settings into the server."
ok "git: user.name" "$(srv --get user.name)" "Example User"
ok "git: user.email" "$(srv --get user.email)" "example-user@example.com"
ok "git: a value with a newline" "$(srv --get alias.ml)" "$(GIT_CONFIG_GLOBAL=$tmp/host.gitconfig git config --global --get alias.ml)"
ok "git: a value with quotes, backslash, # and ;" "$(srv --get alias.q)" 'say "hi" \ # ; x'
ok "git: a copied key replaces its old value" "$(srv --get-all alias.co)" checkout
ok "git: a key without = stays true" "$(srv --type=bool --get core.quotepath)" true
ok "git: an empty value stays false" "$(srv --type=bool --get core.fsync)" false
ok "git: other keys of the server stay" "$(srv --get init.defaultbranch)" main
ok "git: skipped keys stay out" "$(srv --get user.signingkey; srv --get core.sshcommand; srv --get credential.helper)" ""
ok "git: declined and unasked sections stay out" "$(srv --get pull.rebase; srv --get push.default; srv --get safe.directory)" ""
printf 'y\ny\ny\ny\ny\ny\n' | gitrun "$tmp/host.gitconfig" "$tmp/srv.gitconfig" 'git_offer "$SRV.keys"; git_write "$SRV.keys"' >/dev/null
ok "git: copying again adds no duplicates" "$(srv --get-all alias.co; srv --get-all safe.directory)" "checkout
/a"

rm -f "$tmp/srv.gitconfig"
out=$(printf 'y\n' | gitrun "$tmp/host.gitconfig" "$tmp/srv.gitconfig" 'git_offer "$SRV.keys"; git_write "$SRV.keys"')
ok "git: the end of the answers writes what was confirmed" "$(srv --get user.name; srv --get alias.co)" "Example User"
out=$(gitrun "$tmp/none.gitconfig" "$tmp/srv2.gitconfig" 'git_offer "$SRV.keys"; git_write "$SRV.keys"' </dev/null)
ok "git: no config on the host" "$out" "No git settings on this host to copy.
Copied 0 git settings into the server."
out=$(printf '\n' | gitrun /dev/null "$tmp/srv2.gitconfig" 'git_ask user.name "name: "')
case "$out" in *"WARNING: no user.name"*) r=ok ;; *) r=bad ;; esac; ok "git: an empty name warns" "$r" ok
ok "git: an empty name is not written" "$(git config --file "$tmp/srv2.gitconfig" --get user.name)" ""
printf 'Example "User" \\ x\n' | gitrun /dev/null "$tmp/srv2.gitconfig" 'git_ask user.name "name: "' >/dev/null
ok "git: a typed name" "$(git config --file "$tmp/srv2.gitconfig" --get user.name)" 'Example "User" \ x'

# Without a terminal install asks nothing: it shows what the server has, or warns.
rm -f "$tmp/srv3.gitconfig"
out=$(gitrun "$tmp/host.gitconfig" "$tmp/srv3.gitconfig" 'git_setup' </dev/null)
case "$out" in "WARNING: git in the server has no user.name or user.email"*) r=ok ;; *) r=bad ;; esac
ok "git: no terminal, no identity: a warning" "$r" ok
ok "git: no terminal: nothing copied" "$(cat "$tmp/srv3.gitconfig" 2>/dev/null)" ""
printf '[user]\n\tname = Example User\n\temail = example-user@example.com\n' >"$tmp/srv3.gitconfig"
out=$(gitrun "$tmp/host.gitconfig" "$tmp/srv3.gitconfig" 'git_setup' </dev/null)
ok "git: no terminal, identity set: kept" "$out" "Git in the server: Example User <example-user@example.com>, sections: sections"
mkdir -p "$tmp/gd/server/podman"
out=$(PODS_STORE=$tmp/gd gitrun /dev/null "$tmp/srv2.gitconfig" 'podman() { :; }; server_doctor() { :; }; running() { :; }; doctor_cmd')
case "$out" in *"WARNING: git in the server has no user.name or user.email"*) r=ok ;; *) r=bad ;; esac
ok "git: doctor warns about a running server without an email" "$r" ok
out=$(PODS_STORE=$tmp/gd gitrun /dev/null "$tmp/srv3.gitconfig" 'podman() { :; }; server_doctor() { :; }; running() { :; }; doctor_cmd')
ok "git: doctor is quiet when git can commit" "$out" ""
ok "git: status checks git" "$(sed -n '/^show_status() {/,/^}/p' op-server.sh | grep -c '^  git_identity_check$')" 1
# Secrets per instance: the default, overlaps with other instances, the doctor warnings.
sx=$tmp/sx; sd=$sx/data/orca-pods
unit_of() { # name, settings file with its PODS_SECRETS_DIR
  mkdir -p "$sx/config/systemd/user" "$sx/config/orca-pods"
  printf 'PODS_SECRETS_DIR="%s"\n' "$2" >"$sx/config/orca-pods/$1.env"
  printf '[Service]\nEnvironment=PODS_CONFIG=%s\nEnvironment=PODS_INSTANCE=%s\n' "$sx/config/orca-pods/$1.env" "$1" \
    >"$sx/config/systemd/user/orca-pods-$1.service"
}
srv() { # instance, code
  XDG_CONFIG_HOME=$sx/config XDG_DATA_HOME=$sx/data PODS_STORE=$sd PODS_CONFIG=$sx/config/orca-pods/$1.env \
    PODS_INSTANCE=$1 PODS_SOURCED=1 sh -c '. ./op-server.sh; set +e; '"$2"
}
ok "secrets: default per instance" "$(srv gh 'echo "$DEFAULT_SECRETS"')" "$sd/secrets.d/gh"
for i in gh work; do
  srv "$i" 'server_doctor() { :; }; write_unit() { :; }; systemctl() { :; }; pod() { :; }; git_setup() { :; }
    loginctl() { :; }; install_next() { :; }; install_server' >/dev/null 2>&1
  ok "secrets: install of $i writes its own folder" "$(cat "$sx/config/orca-pods/$i.env")" "PODS_SECRETS_DIR=\"$sd/secrets.d/$i\""
  ok "secrets: folder of $i only for the owner" "$(stat -c %a "$sd/secrets.d/$i")" 700
done
rm -rf "$sx"
mkdir -p "$sd/secrets.d/a/sub" "$sd/secrets.d/b" "$sd/a/home" "$sd/b/x" "$sd/secrets"
unit_of a "$sd/secrets.d/a"
secrets_ok() { # folder for instance b
  XDG_CONFIG_HOME=$sx/config XDG_DATA_HOME=$sx/data PODS_STORE=$sd PODS_CONFIG=$tmp/none PODS_INSTANCE=b \
    PODS_SECRETS_DIR=$1 PODS_SOURCED=1 sh -c '. ./op-server.sh; check_secrets' >/dev/null 2>&1
}
secrets_ok "$sd/secrets.d/b"; ok "secrets: own folder accepted" $? 0
secrets_ok "$sd/secrets.d/a"; ok "secrets: the same folder as another instance accepted" $? 0
secrets_ok "$sd/secrets.d/a/sub"; ok "secrets: inside the secrets of another instance refused" $? 1
secrets_ok "$sd/secrets.d"; ok "secrets: around the secrets of another instance refused" $? 1
secrets_ok "$sd/a/home"; ok "secrets: inside the data of another instance refused" $? 1
secrets_ok "$sd/b/x"; ok "secrets: inside the own data refused" $? 1
secrets_ok "$sd"; ok "secrets: around every store refused" $? 1
unit_of a "$sd/secrets"
secrets_ok "$sd/secrets.d/b"; ok "secrets: new folder next to the old shared one accepted" $? 0
out=$(srv b 'secrets_doctor')
case "$out" in "WARNING: instance a keeps its secrets in $sd/secrets,"*"mv $sd/secrets $sd/secrets.d/a"*) r=ok ;; *) r=bad ;; esac
ok "secrets: doctor tells how to move the old folder" "$r" ok
unit_of b "$sd/secrets"
out=$(srv b 'secrets_doctor')
case "$out" in "WARNING: instances a b share the secrets in $sd/secrets,"*) r=ok ;; *) r=bad ;; esac
ok "secrets: doctor warns about shared secrets" "$r" ok
ok "secrets: shared old folder, no move of one instance" "$(printf '%s\n' "$out" | grep -c '^        mv ')" 0
unit_of a "$sd/secrets.d/a"; unit_of b "$sd/secrets.d/b"
ok "secrets: doctor quiet with own folders" "$(srv b 'secrets_doctor')" ""
ok "secrets: doctor runs the check" "$(sed -n '/^server_doctor() {/,/^}/p' op-server.sh | grep -c '^  secrets_doctor$')" 1

# -i picks an instance by its settings file. Without it the instance is server, as before.
ix=$tmp/ix
mkdir -p "$ix/config/orca-pods"
for n in gh server client secrets; do printf 'PODS_SECRETS_DIR=/x\n' >"$ix/config/orca-pods/$n.env"; done
printf 'PODS_INSTANCE=other\n' >"$ix/config/orca-pods/odd.env"
sel() { # code, arguments of op-server. PC and PI set PODS_CONFIG and PODS_INSTANCE.
  code=$1; shift
  XDG_CONFIG_HOME=$ix/config XDG_DATA_HOME=$ix/data PODS_STORE=$ix/store PODS_SOURCED=1 PC=${PC:-} PI=${PI:-} \
    sh -c 'unset PODS_CONFIG PODS_INSTANCE; [ -z "$PC" ] || PODS_CONFIG=$PC; [ -z "$PI" ] || PODS_INSTANCE=$PI
      . ./op-server.sh; '"$code" sh "$@" 2>&1
}
gh="gh $ix/config/orca-pods/gh.env status"
ok "-i: settings and instance" "$(sel 'echo "$INSTANCE $CONFIG $*"' -i gh status)" "$gh"
ok "--instance NAME" "$(sel 'echo "$INSTANCE $CONFIG $*"' --instance gh status)" "$gh"
ok "--instance=NAME" "$(sel 'echo "$INSTANCE $CONFIG $*"' --instance=gh status)" "$gh"
ok "-i: hints name the instance" "$(sel 'echo "$prog"' -i gh status)" "sh -i gh"
ok "without -i: server as before" "$(sel 'echo "$INSTANCE $CONFIG $prog"' status)" "server $ix/config/orca-pods/server.env sh"
out=$(sel : -i nope status); rc=$?
ok "-i: missing settings refused" "$rc:$out" "1:No instance nope, $ix/config/orca-pods/nope.env is missing. Create it: sh create nope"
out=$(PC=$tmp/none sel : -i gh status); ok "-i: other PODS_CONFIG refused" $? 1
out=$(PC=$ix/config/orca-pods/gh.env sel 'echo "$INSTANCE"' -i gh status); ok "-i: the same PODS_CONFIG accepted" "$?:$out" 0:gh
out=$(PI=work sel : -i gh status); ok "-i: other PODS_INSTANCE refused" $? 1
out=$(sel : -i odd status); ok "-i: settings with another PODS_INSTANCE refused" "$?:$out" "1:$ix/config/orca-pods/odd.env sets PODS_INSTANCE=other, not odd."
for args in '-i client' '-i secrets' '-i a/b' '-i Gh' '-i -x' '-i' '--instance=' '-i gh -i server'; do
  # shellcheck disable=SC2086 # arguments split on purpose
  out=$(sel 'echo started' $args status); rc=$?
  case "$out" in *started*) rc=started ;; esac; ok "-i: '$args' refused" "$rc" 1
done
out=$(sel : -i '' status); ok "-i: empty name refused" $? 1
out=$(PI=client sel : status); ok "instance client refused" $? 1

# Without a choice: an instance server that does not exist fails and nothing gets created.
dflt() { # command
  sel 'require_user() { :; }; prepare_store() { echo prepared; }; show_status() { echo status; }
    install_server() { echo installed; }; main "$@"' "$@"
}
mv "$ix/config/orca-pods/server.env" "$ix/server.env"
out=$(dflt status); rc=$?
ok "default missing: status fails" "$rc:$out" "1:No instance server yet. Run: sh install"
ok "default missing: no store created" "$(test -e "$ix/store/server" && echo created)" ""
ok "default missing: first install runs" "$(dflt install)" "prepared
installed"
mkdir -p "$ix/config/systemd/user"
printf '[Service]\nEnvironment=PODS_CONFIG=%s\nEnvironment=PODS_INSTANCE=gh\n' "$ix/config/orca-pods/gh.env" \
  >"$ix/config/systemd/user/orca-pods-gh.service"
out=$(dflt shell); rc=$?
ok "default missing: names the installed ones" "$rc:$out" "1:Instance server is not installed. Installed: gh. Pick one: sh -i NAME shell"
out=$(dflt install); rc=$?
case "$rc:$out" in "1:Instance server is not installed."*"Or create a new one: sh create NAME") r=ok ;; *) r=bad ;; esac
ok "default missing: install points to create" "$r" ok
ok "-i: the selected instance runs" "$(dflt -i gh status)" "prepared
status"
ok "default missing: help still works" "$(dflt help | grep -c '^Usage: ')" 1
# Settings and data left after uninstall: no target while another instance is installed.
mv "$ix/server.env" "$ix/config/orca-pods/server.env"; mkdir -p "$ix/store/server"
out=$(dflt stop); rc=$?
ok "default uninstalled: stop fails" "$rc:$out" "1:Instance server is not installed. Installed: gh. Pick one: sh -i NAME stop"
out=$(dflt install); rc=$?
case "$out" in *"Install server again: sh -i server install"*) r=ok ;; *) r=bad ;; esac; ok "default uninstalled: install names -i server" "$rc:$r" 1:ok
rm -rf "$ix/store/server"
ok "default uninstalled: no store created" "$(test -e "$ix/store/server" && echo created)" ""
printf '[Service]\nEnvironment=PODS_CONFIG=%s\nEnvironment=PODS_INSTANCE=server\n' "$ix/config/orca-pods/server.env" \
  >"$ix/config/systemd/user/orca-pods-server.service"
ok "default installed: runs next to others" "$(dflt shell | head -n 1)" "prepared"
rm "$ix/config/systemd/user/orca-pods-server.service" "$ix/config/systemd/user/orca-pods-gh.service"
ok "default alone, not installed: runs as before" "$(dflt status)" "prepared
status"
printf '[Service]\nEnvironment=PODS_CONFIG=%s\nEnvironment=PODS_INSTANCE=gh\n' "$ix/config/orca-pods/gh.env" \
  >"$ix/config/systemd/user/orca-pods-gh.service"
for cmd in version packages self-update create instances; do
  out=$(dflt -i gh "$cmd"); ok "-i: $cmd refused" "$?:$out" "1:$cmd takes no -i, it is not about one instance."
done

# create: a free port, an own secrets folder, then install. instances and doctor across instances.
cx=$tmp/cx
cr() { # code, arguments
  code=$1; shift
  XDG_CONFIG_HOME=${CXC:-$cx/config} XDG_DATA_HOME=$cx/data PODS_SOURCED=1 \
    sh -c 'unset PODS_CONFIG PODS_INSTANCE PODS_STORE; . ./op-server.sh; set +e
      ss() { printf "LISTEN 0 4096 127.0.0.1:6771 0.0.0.0:*\nLISTEN 0 4096 [::]:22 [::]:*\n"; }
      install_new() { echo "install $1"; }; '"$code" sh "$@" 2>&1
}
cunit() { # name config
  mkdir -p "$cx/config/systemd/user"
  printf '[Service]\nEnvironment=PODS_CONFIG=%s\nEnvironment=PODS_INSTANCE=%s\n' "$2" "$1" >"$cx/config/systemd/user/orca-pods-$1.service"
}
mkdir -p "$cx/config/orca-pods"
printf 'PODS_SECRETS_DIR=/x\n' >"$cx/config/orca-pods/server.env"
printf 'PODS_PORT=6770\n' >"$cx/config/orca-pods/gh.env"
printf 'PODS_PORT=6772\n' >"$cx/config/orca-pods/client.env"
ok "port: settings, listening sockets, client.env ignored" "$(cr free_port)" 6772
printf 'PODS_PORT=6772\n' >"$cx/elsewhere.env"; cunit far "$cx/elsewhere.env"
ok "port: settings of an installed instance elsewhere" "$(cr free_port)" 6773
out=$(cr 'create_instance "$1"' work); rc=$?
ok "create: installs the new instance" "$rc:$(printf '%s\n' "$out" | tail -n 1)" "0:install work"
ok "create: settings" "$(cat "$cx/config/orca-pods/work.env")" "PODS_INSTANCE=\"work\"
PODS_PORT=6773
PODS_SECRETS_DIR=\"$cx/data/orca-pods/secrets.d/work\""
ok "create: secrets only for the owner" "$(stat -c %a "$cx/data/orca-pods/secrets.d/work")" 700
cr 'create_instance "$1"' other >/dev/null
ok "create: the next one gets the next port" "$(grep PODS_PORT "$cx/config/orca-pods/other.env")" "PODS_PORT=6774"
ok "create: two instances, two secrets folders" "$(grep -h PODS_SECRETS_DIR "$cx/config/orca-pods/work.env" "$cx/config/orca-pods/other.env" | sort -u | grep -c .)" 2
out=$(cr 'create_instance "$1"' work); ok "create: existing settings refused" $? 1
mkdir -p "$cx/data/orca-pods/old"
out=$(cr 'create_instance "$1"' old); ok "create: existing data refused" "$?:$(test -e "$cx/config/orca-pods/old.env" && echo written)" 1:
cunit taken "$cx/none.env"
out=$(cr 'create_instance "$1"' taken); ok "create: installed name refused" $? 1
for n in '' client secrets 'A' 'a/b' '-x'; do
  out=$(cr 'create_instance "$1"' "$n"); ok "create: name '$n' refused" $? 1
done
rm -f "$cx/config/systemd/user/orca-pods-taken.service"

# instances: one row per installed instance, from its own settings.
ok "instances: none installed" "$(CXC=$tmp/empty cr list_instances)" "No instance installed. Run: sh install, or: sh create NAME"
cunit work "$cx/config/orca-pods/work.env"; cunit gone "$cx/config/orca-pods/gone.env"
out=$(cr 'for_instance() { echo "row $1 $2 $3"; }; list_instances')
ok "instances: header" "$(printf '%s\n' "$out" | head -n 1)" "NAME             PORT   STATE    DEVICES  STORE  SECRETS"
ok "instances: a row from each instance" "$(printf '%s\n' "$out" | grep -c "^row work $cx/config/orca-pods/work.env instance_row$")" 1
case "$out" in *"gone             -      no settings -        $cx/config/orca-pods/gone.env is missing"*) r=ok ;; *) r=bad ;; esac
ok "instances: missing settings shown" "$r" ok
row() { # running? orca-devices output
  R=$1 D=$2 XDG_CONFIG_HOME=$cx/config XDG_DATA_HOME=$cx/data PODS_SOURCED=1 PODS_CONFIG=$cx/config/orca-pods/work.env \
    PODS_INSTANCE=work sh -c 'unset PODS_STORE; . ./op-server.sh; mkdir -p "$STORE/podman"
      podman() { :; }; running() { [ "$R" = 1 ]; }; pod() { printf "%s\n" "$D"; }; instance_row'
}
ok "instances: running row" "$(row 1 "978c2014  laptop  paired
1234abcd  phone  paired")" "work             6773   running  2        $cx/data/orca-pods/work  $cx/data/orca-pods/secrets.d/work"
ok "instances: no devices" "$(row 1 'No paired devices.' | awk '{ print $4 }')" 0
ok "instances: stopped row" "$(row 0 '' | awk '{ print $3, $4 }')" "stopped -"

# doctor across instances: a port twice and missing settings fail.
out=$(cr instances_doctor); rc=$?
ok "doctor: missing settings fail" "$rc:$out" "1:FAIL  instance gone: its settings $cx/config/orca-pods/gone.env are missing. Remove it: PODS_CONFIG=/dev/null PODS_INSTANCE=gone sh uninstall"
rm -f "$cx/config/systemd/user/orca-pods-gone.service"
ok "doctor: distinct ports pass" "$(cr instances_doctor; echo "rc=$?")" "rc=0"
cunit dup "$cx/config/orca-pods/work.env"
out=$(cr instances_doctor); rc=$?
case "$rc:$out" in "1:FAIL  instances"*" use the same port 6773"*) r=ok ;; *) r=bad ;; esac; ok "doctor: a port twice fails" "$r" ok
rm -f "$cx/config/systemd/user/orca-pods-dup.service"
printf 'PODS_PUBLISH=6772\n' >>"$cx/config/orca-pods/work.env"
out=$(cr instances_doctor); rc=$?
case "$rc:$out" in "1:FAIL  instances far work use the same port 6772"*"PODS_PUBLISH."*) r=ok ;; *) r=bad ;; esac
ok "doctor: a published port of one instance is the port of another" "$r" ok
printf 'PODS_PUBLISH="6772 6775"\n' >>"$cx/config/orca-pods/work.env"
ok "port: published ports are taken" "$(cr free_port)" 6776
sed -i '/^PODS_PUBLISH=/d' "$cx/config/orca-pods/work.env"
out=$(cr 'doctor() { echo host; }; secrets_doctor() { :; }; for_instance() { echo "each $1 $3"; }; server_doctor() { echo single; }
  doctor_cmd')
ok "doctor: several instances, the host once and each instance" "$out" "host
=== far
each far instance_doctor
=== work
each work instance_doctor"
out=$(cr 'doctor() { echo host; }; secrets_doctor() { :; }; for_instance() { echo "each $1"; }; server_doctor() { echo single; }
  doctor_cmd' -i work)
ok "doctor: -i checks that instance only" "$(printf '%s\n' "$out" | head -n 1)" single

# update, restart and orca-update without -i: every installed instance, a failure does not stop the rest.
ax=$tmp/ax
aunit() { # name
  mkdir -p "$ax/config/systemd/user" "$ax/config/orca-pods"
  printf 'PODS_SECRETS_DIR=/x\n' >"$ax/config/orca-pods/$1.env"
  printf '[Service]\nEnvironment=PODS_CONFIG=%s\nEnvironment=PODS_INSTANCE=%s\n' "$ax/config/orca-pods/$1.env" "$1" \
    >"$ax/config/systemd/user/orca-pods-$1.service"
}
all() { # arguments of op-server. STOPPED and FAILING name instances.
  XDG_CONFIG_HOME=$ax/config XDG_DATA_HOME=$ax/data PODS_SOURCED=1 STOPPED=${STOPPED:-} FAILING=${FAILING:-} \
    sh -c 'unset PODS_CONFIG PODS_INSTANCE PODS_STORE; . ./op-server.sh; set +e
      require_user() { :; }; prepare_store() { echo "single $INSTANCE"; }
      update_all() { echo "update $INSTANCE"; }; show_status() { echo "status $INSTANCE"; }; restart_server() { echo "restart $INSTANCE"; }; orca_update() { echo "orca-update $*"; }
      for_instance() { case " $STOPPED " in *" $1 "*) return 1 ;; esac; }
      run_for_instance() { echo "run $1 $3 ${4:-}"; case " $FAILING " in *" $1 "*) return 1 ;; esac; }
      main "$@"' sh "$@" 2>&1
}
aunit server
ok "all: server alone, as before" "$(all update)" "single server
update server"
aunit gh
out=$(all update </dev/null); rc=$?
ok "all: several without a terminal need --yes" "$rc:$out" "1:Several instances: gh, server. Run update for all with --yes, or for one: sh -i NAME update"
out=$(FAILING=gh all update --yes); rc=$?
ok "all: a failure does not stop the rest" "$rc:$out" "1:=== gh
run gh update 
=== server
run server update 

FAIL  gh
OK    server
RESULT: 1 failed"
out=$(STOPPED=gh all restart --yes); rc=$?
ok "all: restart skips a stopped instance" "$rc:$(printf '%s\n' "$out" | grep -e '^run' -e '^SKIP' -e '^RESULT')" "0:run server restart 
SKIP  gh, not running
RESULT: all OK"
out=$(STOPPED=gh all orca-update --yes 1.4.255)
ok "all: orca-update passes the version, skips a stopped one" "$(printf '%s\n' "$out" | grep -e '^run' -e '^SKIP')" "run server orca-update 1.4.255
SKIP  gh, not running"
out=$(STOPPED=gh all update --yes)
ok "all: update also pulls for a stopped instance" "$(printf '%s\n' "$out" | grep -c '^run ')" 2
ok "all: -i acts on one instance" "$(all -i gh update)" "single gh
update gh"
ok "all: -i takes --yes" "$(all -i gh orca-update --yes 1.4.255)" "single gh
orca-update 1.4.255"
rm "$ax/config/systemd/user/orca-pods-server.service" "$ax/config/orca-pods/server.env"
ok "all: one other instance, no question" "$(all restart </dev/null | grep '^run')" "run gh restart "
ok "all: status of the other instance" "$(all status)" "=== gh
  run gh status "
aunit server
out=$(STOPPED=gh FAILING=gh all status); rc=$?
ok "all: status of every instance, fails when one is not running" "$rc:$out" "1:=== gh
  run gh status 

=== server
  run server status "
ok "all: status with -i, one instance" "$(all -i gh status)" "single gh
status gh"

# Images: after a start the leftovers go, uninstall removes the image of the instance.
ok "start: prunes images after the server runs" "$(sed -n '/^start_server() {/,/^}/p' op-server.sh | grep -A1 'pod image prune -f' | tail -n 1)" '  echo "Server running on 127.0.0.1:$PORT."'
out=$(L=$tmp/un.log PODS_SOURCED=1 sh -c '. ./op-server.sh; set +e
  systemctl() { :; }; teardown() { echo teardown >>"$L"; }; pod() { echo "pod $*" >>"$L"; }; uninstall_server' 2>&1)
ok "uninstall: removes the image after the containers" "$(cat "$tmp/un.log")" "teardown
pod rmi -af"
# The pull service goes with the last instance.
ulx=$tmp/ulx; mkdir -p "$ulx/systemd/user"
un_last() { # other instance left?
  : >"$ulx/systemd/user/pull-orca-pods.service"
  : >"$ulx/systemd/user/orca-pods-server.service"
  [ "$1" = no ] || printf '[Service]\nEnvironment=PODS_INSTANCE=gh\n' >"$ulx/systemd/user/orca-pods-gh.service"
  XDG_CONFIG_HOME=$ulx PODS_SOURCED=1 sh -c '. ./op-server.sh; set +e
    systemctl() { :; }; teardown() { :; }; pod() { :; }; uninstall_server' >/dev/null 2>&1
  test -e "$ulx/systemd/user/pull-orca-pods.service" && echo kept
  rm -f "$ulx"/systemd/user/*.service
}
ok "uninstall: the pull service stays for another instance" "$(un_last yes)" kept
ok "uninstall: the last instance removes the pull service" "$(un_last no)" ""
case "$out" in "Service and image removed."*) r=ok ;; *) r=bad ;; esac; ok "uninstall: says the image is gone" "$r" ok
# What uninstall keeps, with the commands to delete it. Shared secrets stay out of them.
ux=$tmp/ux
mkdir -p "$ux/config/orca-pods" "$ux/config/systemd/user" "$ux/data/orca-pods/old/home" "$ux/data/orca-pods/secrets"
for n in old gh; do printf 'PODS_SECRETS_DIR="%s"\n' "$ux/data/orca-pods/secrets" >"$ux/config/orca-pods/$n.env"; done
printf '[Service]\nEnvironment=PODS_CONFIG=%s\nEnvironment=PODS_INSTANCE=gh\n' "$ux/config/orca-pods/gh.env" \
  >"$ux/config/systemd/user/orca-pods-gh.service"
kept() {
  XDG_CONFIG_HOME=$ux/config XDG_DATA_HOME=$ux/data PODS_SOURCED=1 sh -c '
    unset PODS_CONFIG PODS_INSTANCE PODS_STORE; . ./op-server.sh; set +e; kept_after_uninstall' sh -i old 2>&1
}
ok "uninstall: names what it kept" "$(kept)" "Kept for a new install. Delete by hand if instance old should go:
  settings  rm \"$ux/config/orca-pods/old.env\"
  data      podman unshare rm -rf \"$ux/data/orca-pods/old\"
  secrets   $ux/data/orca-pods/secrets is used by gh too, keep it."
rm "$ux/config/systemd/user/orca-pods-gh.service"
ok "uninstall: secrets of its own can go" "$(kept | tail -n 1)" "  secrets   rm -rf \"$ux/data/orca-pods/secrets\""

# rename-instance: uninstall, move data, settings and the default secrets folder, fresh image store, install.
rx=$tmp/rx
rlay() { # layout of an installed instance server with the default secrets folder
  rm -rf "$rx"; mkdir -p "$rx/config/orca-pods" "$rx/config/systemd/user" "$rx/data/orca-pods/server/podman/x" \
    "$rx/data/orca-pods/server/home" "$rx/data/orca-pods/secrets.d/server/github"
  printf 'PODS_SECRETS_DIR="%s"\nPODS_TOOLS="agy"\n' "$rx/data/orca-pods/secrets.d/server" >"$rx/config/orca-pods/server.env"
  printf '[Service]\nEnvironment=PODS_CONFIG=%s\nEnvironment=PODS_INSTANCE=server\n' "$rx/config/orca-pods/server.env" \
    >"$rx/config/systemd/user/orca-pods-server.service"
  echo m >"$rx/data/orca-pods/server/machine-id"; echo t >"$rx/data/orca-pods/secrets.d/server/github/example-user.token"
}
ren() { # arguments of rename-instance
  L=$rx/log XDG_CONFIG_HOME=$rx/config XDG_DATA_HOME=$rx/data PODS_SOURCED=1 sh -c '
    unset PODS_CONFIG PODS_INSTANCE PODS_STORE; . ./op-server.sh; set +e
    run_for_instance() { echo "$3 $1 $2" >>"$L"; [ "$3" != uninstall ] || rm -f "$UNIT_DIR/orca-pods-$1.service"; }
    for_instance() { return 1; }; podman() { shift; "$@"; }
    rename_instance "$@"' sh "$@" 2>&1
}
rlay
out=$(ren server gh); rc=$?
ok "rename: runs" "$rc" 0
ok "rename: uninstall, then install with the new settings" "$(cat "$rx/log")" "uninstall server $rx/config/orca-pods/server.env
install gh $rx/config/orca-pods/gh.env"
ok "rename: settings renamed, instance and default secrets set" "$(cat "$rx/config/orca-pods/gh.env")" "PODS_SECRETS_DIR=\"$rx/data/orca-pods/secrets.d/gh\"
PODS_TOOLS=\"agy\"
PODS_INSTANCE=\"gh\""
ok "rename: old settings gone" "$(test -e "$rx/config/orca-pods/server.env" && echo kept)" ""
ok "rename: data moved, image store dropped" "$(cat "$rx/data/orca-pods/gh/machine-id"):$(test -d "$rx/data/orca-pods/gh/home" && echo home):$(test -e "$rx/data/orca-pods/gh/podman" && echo podman)" "m:home:"
ok "rename: secrets moved" "$(cat "$rx/data/orca-pods/secrets.d/gh/github/example-user.token")" t
case "$out" in *"For the new name: sh -i gh login") r=ok ;; *) r=bad ;; esac; ok "rename: names the Tailscale login" "$r" ok
rlay; printf 'PODS_INSTANCE="server"\nPODS_SECRETS_DIR="/elsewhere"\n' >"$rx/config/orca-pods/server.env"
ren server gh >/dev/null
ok "rename: an own secrets folder stays, PODS_INSTANCE replaced" "$(cat "$rx/config/orca-pods/gh.env")" "PODS_INSTANCE=\"gh\"
PODS_SECRETS_DIR=\"/elsewhere\""
for c in 'gh-taken-config' 'gh-taken-data' 'missing' 'bad-name' 'elsewhere'; do
  rlay
  case $c in
    gh-taken-config) : >"$rx/config/orca-pods/gh.env"; args="server gh" ;;
    gh-taken-data) mkdir -p "$rx/data/orca-pods/gh"; args="server gh" ;;
    missing) args="nope gh" ;;
    bad-name) args="server Gh" ;;
    elsewhere) mv "$rx/config/orca-pods/server.env" "$rx/server.env"
      sed -i "s|=$rx/config/orca-pods/server.env|=$rx/server.env|" "$rx/config/systemd/user/orca-pods-server.service"; args="server gh" ;;
  esac
  # shellcheck disable=SC2086 # two names
  out=$(ren $args); rc=$?
  ok "rename: $c refused before anything changes" "$rc:$(cat "$rx/log" 2>/dev/null):$(test -d "$rx/data/orca-pods/server/podman" && echo kept)" "1::kept"
done

# status names the settings, the data and the secrets, and says when a default applies.
stat_of() { # PODS_STORE, PODS_SECRETS_DIR
  PS=$1 PSD=$2 PODS_SOURCED=1 sh -c 'unset PODS_STORE PODS_SECRETS_DIR; [ -z "$PS" ] || PODS_STORE=$PS
    [ -z "$PSD" ] || PODS_SECRETS_DIR=$PSD; . ./op-server.sh; set +e; running() { return 1; }; show_status' 2>&1
}
ok "status: stopped, files with defaults" "$(stat_of '' '')" "The server is not running.

Files
  Settings  $tmp/none, missing
  Data      $XDG_DATA_HOME/orca-pods/server, the default
  Secrets   none, PODS_SECRETS_DIR is not set, the server will not start"
ok "status: files from the settings" "$(stat_of "$tmp/st" "$tmp/sec" | tail -n 2)" "  Data      $tmp/st/server
  Secrets   $tmp/sec"
mkdir -p "$tmp/sec2/github" "$tmp/sec2/git" "$tmp/sec2/env" "$tmp/sec2/ca"
: >"$tmp/sec2/github/a.token"; : >"$tmp/sec2/github/b.token"; : >"$tmp/sec2/github/notes.txt"
: >"$tmp/sec2/git/git.internal.example.token"; : >"$tmp/sec2/git/git.internal.example.user"
: >"$tmp/sec2/env/EXAMPLE_TOKEN"; : >"$tmp/sec2/ca/a.pem"; : >"$tmp/sec2/ca/b.crt"
# install creates the folder of each kind and leaves existing ones alone.
mkdir -p "$tmp/sec3/git"; : >"$tmp/sec3/git/kept.token"
printf 'PODS_SECRETS_DIR="%s"\n' "$tmp/sec3" >"$tmp/sec3.env"
PODS_SOURCED=1 PODS_CONFIG=$tmp/sec3.env sh -c '. ./op-server.sh; set +e
  server_doctor() { :; }; write_unit() { :; }; systemctl() { :; }; pod() { :; }; git_setup() { :; }
  loginctl() { :; }; install_next() { :; }; install_server' >"$tmp/sec3.out" 2>&1
ok "install: a folder for each kind of secret" "$(ls "$tmp/sec3" | tr '\n' ' ')$(ls "$tmp/sec3/git")" "ca env git github kept.token"
case "$(cat "$tmp/sec3.out")" in *"The server reads secrets from $tmp/sec3, one value per file:"*"git/<host>.token"*) r=ok ;; *) r=bad ;; esac
ok "install: says what goes into the new folders" "$r" ok
PODS_SOURCED=1 PODS_CONFIG=$tmp/sec3.env sh -c '. ./op-server.sh; set +e
  server_doctor() { :; }; write_unit() { :; }; systemctl() { :; }; pod() { :; }; git_setup() { :; }
  loginctl() { :; }; install_next() { :; }; install_server' >"$tmp/sec3.out" 2>&1
ok "install again: no help when the folders exist" "$(grep -c 'The server reads secrets' "$tmp/sec3.out")" 0
rm -rf "$tmp/sec3" "$tmp/sec3.env" "$tmp/sec3.out"
ok "status: what the secrets folder holds, by kind" "$(stat_of "$tmp/st" "$tmp/sec2" | tail -n 1)" \
  "  Secrets   $tmp/sec2 (github 2, git 1, env 1, ca 2)"
rm -rf "$tmp/sec2"
# Running: state first, a heading that says whether anything is newer, devices, files last.
run_status() { # running Orca, latest Orca, image state, latest release, pulled image
  O=$1 L=$2 I=$3 R=$4 P=${5:-old} PODS_SOURCED=1 PODS_SECRETS_DIR=/x sh -c '. ./op-server.sh; set +e; prog=op-server; VERSION=v0.4.0
    running() { :; }; tailscale_state() { echo Running; }; proc_warning() { :; }; git_identity_check() { :; }
    orca_running() { echo "$O"; }; orca_latest() { echo "$L"; }; image_state() { echo "$I"; }; latest_release() { echo "$R"; }
    image_version() { case "${1:-$P}" in old) echo "0.4.0, built 2026-11-23" ;; *) echo "0.4.0, built 2026-11-30" ;; esac; }
    pod() { case "$1" in inspect) echo old ;; image) echo "$P" ;; *) echo "978c2014  laptop  paired 2026-11-20 08:38 UTC" ;; esac; }; show_status' 2>&1
}
ok "status: all up to date" "$(run_status 1.4.285 1.4.285 current v0.4.0 | head -n 12)" "Server running on 127.0.0.1:6769, Tailscale: Running.

Updates: everything up to date
  Orca      1.4.285, up to date
  Image     0.4.0, built 2026-11-23, up to date
  Script    v0.4.0, up to date

Devices
  978c2014  laptop  paired 2026-11-20 08:38 UTC

Files
  Settings  $tmp/none, missing"
ok "status: newer versions named in the heading" "$(run_status 1.4.241 1.4.285 newer v0.5.0 | sed -n '3,6p')" "Updates available: Orca, image, script
  Orca      1.4.241, 1.4.285 available: op-server orca-update
  Image     0.4.0, built 2026-11-23, a newer one is available, it may carry security updates: op-server update
  Script    v0.4.0, v0.5.0 available: op-server self-update"
ok "status: says why the image is unknown" "$(run_status 1.4.285 1.4.285 'unknown no such host' v0.4.0 | grep Image)" \
  "  Image     0.4.0, built 2026-11-23, could not check for a newer one: no such host"
ok "status: an image pulled but not running yet" "$(run_status 1.4.285 1.4.285 current v0.4.0 new | sed -n '3p;5p')" "Updates available: image
  Image     0.4.0, built 2026-11-23, a newer one is pulled (0.4.0, built 2026-11-30): op-server restart"
ok "status: offline, nothing claimed" "$(run_status 1.4.241 '' 'unknown no such host' '' | sed -n 3p)" "Updates: none found, could not check: Orca, image, script"

# rename still names a device, with a warning.
out=$(PODS_SOURCED=1 sh -c '. ./op-server.sh; set +e
  require_user() { :; }; prepare_store() { :; }; rename_device() { echo "device $*"; }; main rename 1a2b laptop' 2>&1)
ok "rename: still names a device" "$out" "WARNING: rename is now rename-device.
device 1a2b laptop"

# Every DEPRECATED(<id>) comment has an entry in DEPRECATED.md and every entry still a comment.
marked=$(grep -rhoE --exclude-dir=.git --exclude-dir=dist --exclude-dir=.local --exclude=DEPRECATED.md \
  'DEPRECATED\([a-z0-9-]+\)' . | sed 's/^DEPRECATED(\(.*\))$/\1/' | sort -u)
listed=$(sed -n 's/^| `\([a-z0-9-]*\)` |.*/\1/p' DEPRECATED.md | sort -u)
ok "deprecated: comments and entries match" "$marked" "$listed"
ok "deprecated: every entry has a valid id" "$(printf '%s' "$listed" | grep -c .)" "$(grep -c '^| `' DEPRECATED.md)"

# After install only the steps still missing: login unless Tailscale runs, pair unless a device is paired.
next_of() { # tailscale-state orca-devices-output
  TS=$1 DEV=$2 PODS_SOURCED=1 sh -c '. ./op-server.sh; set +e; prog=op-server
    tailscale_state() { echo "$TS"; }
    pod() { [ -n "$DEV" ] || return 1; printf "%s\n" "$DEV"; }
    install_next'
}
paired="978c2014  laptop  paired 2026-12-01 08:38 UTC"
ok "install: fresh server" "$(next_of NeedsLogin 'No paired devices.')" "Done. Next: op-server login and op-server pair"
ok "install: logged in, nothing paired" "$(next_of Running 'No paired devices.')" "Done. Next: op-server pair"
ok "install: paired, not logged in" "$(next_of NeedsLogin "$paired")" "Done. Next: op-server login"
ok "install: a server in use" "$(next_of Running "$paired")" "Done."
ok "install: devices unknown, pair suggested" "$(next_of Running '')" "Done. Next: op-server pair"
ok "git: what dev wrote loses its control characters" "$(printf 'a\033]0;x\007b\tc\n' | gitrun /dev/null /dev/null 'printable')" "a]0;xbc"

# prepare_dirs runs as root of the user namespace in a home that dev controls, so it follows no link.
mkdir -p "$tmp/fakebin"
printf '#!/bin/sh\necho "$*" >>"%s"\n' "$tmp/chown.log" >"$tmp/fakebin/chown"
chmod +x "$tmp/fakebin/chown"
dirs_case() { # shell code run in the home first
  rm -rf "$tmp/pd"; mkdir -p "$tmp/pd/home" "$tmp/pd/state" "$tmp/pd/victim"; : >"$tmp/chown.log"
  (cd "$tmp/pd/home" && eval "$1")
  PD=$tmp/pd PATH="$tmp/fakebin:$PATH" PODS_SOURCED=1 sh -c '. ./op-server.sh; set +e
    pod() { shift; "$@"; }
    prepare_dirs "$PD/home" "$PD/state"' >/dev/null 2>&1
}
dirs_case :
ok "prepare_dirs: fresh home" $? 0
ok "prepare_dirs: fresh home created" "$(test -d "$tmp/pd/home/.local/share/orca-server" && grep -c 'orca-server' "$tmp/chown.log")" 1
dirs_case 'ln -s ../victim .local'
ok "prepare_dirs: link at a parent refused" $? 1
ok "prepare_dirs: nothing created through the link" "$(ls -A "$tmp/pd/victim")" ""
dirs_case 'ln -s ../victim projects'
ok "prepare_dirs: link at a last component refused" $? 1
ok "prepare_dirs: link target not chowned" "$(grep -c projects "$tmp/chown.log")" 0
dirs_case 'touch .claude'
ok "prepare_dirs: file instead of a directory refused" $? 1

# tests/vm.sh with fake QEMU and ssh: the settings reach QEMU, a bad value stops before anything runs.
if [ -w /dev/kvm ]; then
  mkdir -p "$tmp/vmbin" "$tmp/vm/images"
  : >"$tmp/vm/images/debian.qcow2"
  for tool in qemu-system-x86_64 qemu-img; do
    printf '#!/bin/sh\necho "%s $*" >>"%s"\n' "$tool" "$tmp/qemu.log" >"$tmp/vmbin/$tool"
  done
  # Keeps only the script that runs in the VM, not the copy of the repository.
  printf '#!/bin/sh\ncase "$*" in *"bash -s") cat >>"%s" ;; *) cat >/dev/null ;; esac\n' "$tmp/ssh.log" >"$tmp/vmbin/ssh"
  chmod +x "$tmp/vmbin/"*
  vm_run() { : >"$tmp/qemu.log"; env PATH="$tmp/vmbin:$PATH" PODS_VM_DIR="$tmp/vm" "$@" tests/vm.sh debian </dev/null 2>&1; }
  for setting in PODS_VM_DISK=20 PODS_VM_MEMORY=lots PODS_VM_CPUS=0 PODS_VM_DIR=relative PODS_VM_KEEP=yes; do
    vm_run "$setting" >/dev/null; ok "vm: $setting rejected" $? 1
    ok "vm: $setting starts nothing" "$(cat "$tmp/qemu.log")" ""
  done
  out=$(vm_run PODS_VM_DISK=30G PODS_VM_MEMORY=6G PODS_VM_CPUS=4); ok "vm: run with settings" $? 0
  ok "vm: disk size" "$(grep -c "^qemu-img create .*$tmp/vm/run-debian/disk.qcow2 30G$" "$tmp/qemu.log")" 1
  ok "vm: memory and CPUs" "$(grep -c '^qemu-system-x86_64 .*-smp 4 -m 6G ' "$tmp/qemu.log")" 1
  ok "vm: run directory removed" "$(ls -A "$tmp/vm" | tr '\n' ' ')" "images "
  out=$(vm_run); ok "vm: defaults" "$(grep -c -e ' 20G$' -e '-smp 2 -m 4G ' "$tmp/qemu.log")" 2
  out=$(vm_run PODS_VM_KEEP=1)
  line=$(printf '%s\n' "$out" | grep '^The VM keeps running. Log in with: ssh ')
  case "$line" in *" -i $tmp/vm/run-debian/key -p 20222 "*"UserKnownHostsFile=/dev/null"*" pods@127.0.0.1") r=ok ;; *) r=bad ;; esac
  ok "vm: PODS_VM_KEEP=1 prints the ssh command" "$r" ok
  for setting in "PODS_CONTAINERS=yes PODS_VM_SERVER=1" PODS_CONTAINERS=1; do
    # shellcheck disable=SC2086 # two settings
    vm_run $setting >/dev/null; ok "vm: $setting rejected" $? 1
    ok "vm: $setting starts nothing" "$(cat "$tmp/qemu.log")" ""
  done
  : >"$tmp/ssh.log"; vm_run PODS_VM_SERVER=1 PODS_CONTAINERS=1 >/dev/null
  ok "vm: PODS_CONTAINERS=1 reaches the VM" "$(grep -c '^export PODS_CONTAINERS=1$' "$tmp/ssh.log")" 1
  ok "vm: the VM adds the range doctor prints" "$(grep -c '^  add=.*op-server.sh doctor' "$tmp/ssh.log")" 1
else
  echo "SKIP  vm settings, no access to /dev/kvm"
fi

# The PATH of the server image starts in the home of dev, so root must not inherit it.
bad=$(grep -n 'pod exec' op-server.sh | grep -v -e '--user dev' -e '^[0-9]*:root_exec() {' -e '^[0-9]*: *pod exec --env "PATH=\$ROOT_PATH" ')
ok "every exec as root sets its PATH" "$bad" ""
ok "server tests exec only as dev" "$(grep -n 'pod exec' tests/server.sh | grep -v -e '--user dev')" ""
init_path=$(sed -n 's/^PATH=\(.*\)$/\1/p' server/bin/orca-server-init)
case ":$init_path:" in :/*:) case "$init_path" in *home*) r=bad ;; *) r=ok ;; esac ;; *) r=bad ;; esac
ok "orca-server-init sets a PATH without the home" "$r" ok

# Own addresses of the host go into a drop rule of their own, before any accept.
host_addresses() { printf '%s\n' 203.0.113.7 198.51.100.9; }
rules=$(firewall_rules)
case "$rules" in *'ip daddr { 203.0.113.7, 198.51.100.9 } drop'*'tcp dport 443 accept'*) r=ok ;; *) r=bad ;; esac
ok "firewall: host addresses dropped before the accepts" "$r" ok
host_addresses() { :; }
case "$(firewall_rules)" in *'{  }'*|*'{ }'*) r=bad ;; *) r=ok ;; esac
ok "firewall: no empty set without host addresses" "$r" ok
. lib/common.sh
set +e

./build.sh
for f in dist/op-*; do
  case "$f" in *.sig) continue ;; esac
  sh -n "$f"; ok "syntax $f" $? 0
  ok "no @include in $f" "$(grep -c '@include' "$f")" 0
  cp "$f" "$tmp/standalone"
  (cd "$tmp" && ./standalone packages >/dev/null); ok "$f runs standalone" $? 0
done
ok "seccomp: the profile in dist/op-server is the repository file" "$(PODS_SOURCED=1 sh -c '. dist/op-server; seccomp_profile' 2>&1 | cmp -s - server/seccomp-nested.json; echo $?)" 0

# Signed self-update: only a release with a valid signature replaces the script.
mkdir -p "$tmp/cfg"
ssh-keygen -q -t ed25519 -N '' -f "$tmp/key"
ssh-keygen -q -t ed25519 -N '' -f "$tmp/other"
printf 'orca-pods %s\n' "$(cat "$tmp/key.pub")" >"$tmp/cfg/allowed_signers"
for role in server client; do
  rel=$tmp/rel-$role
  mkdir -p "$rel"
  cp "dist/op-$role" "$rel/op-$role"
  echo '# new' >>"$rel/op-$role"
  ssh-keygen -q -Y sign -f "$tmp/key" -n orca-pods "$rel/op-$role" </dev/null
  cp "dist/op-$role" "$tmp/deployed"
  su_update() { PODS_CONFIG="$tmp/cfg/$role.env" PODS_RELEASE_DIR="$rel" PODS_STORE="$tmp/store" "$tmp/deployed" self-update >/dev/null 2>&1; }
  su_update; ok "$role: valid signature" $? 0
  ok "$role: script replaced" "$(tail -n 1 "$tmp/deployed")" '# new'
  cp "dist/op-$role" "$tmp/deployed"
  echo '# tampered' >>"$rel/op-$role"
  su_update; ok "$role: tampered file rejected" $? 1
  ok "$role: script unchanged" "$(cmp -s "dist/op-$role" "$tmp/deployed"; echo $?)" 0
  cp "dist/op-$role" "$rel/op-$role"
  rm -f "$rel/op-$role.sig"
  ssh-keygen -q -Y sign -f "$tmp/other" -n orca-pods "$rel/op-$role" </dev/null
  su_update; ok "$role: unknown key rejected" $? 1
done

# The release tag is written into the standalone files, and only there.
ok "version of a checkout" "$(PODS_CONFIG="$tmp/none" PODS_STORE="$tmp/store" ./op-client.sh version)" "op-client.sh dev"
mkdir "$tmp/src"
cp -r build.sh lib server op-client.sh op-server.sh "$tmp/src"
PODS_VERSION=v9.8.7 "$tmp/src/build.sh"
ok "version of a release" "$(PODS_CONFIG="$tmp/none" PODS_STORE="$tmp/store" "$tmp/src/dist/op-server" version)" "op-server v9.8.7"
release_line_of() { PODS_SOURCED=1 PODS_CONFIG="$tmp/none" PODS_STORE="$tmp/store" sh -c '. "$1"; release_line "$2"' sh "$tmp/src/dist/op-server" "$1"; }
ok "release: current" "$(release_line_of v9.8.7)" "Script: v9.8.7, the latest release."
ok "release: newer" "$(release_line_of v9.9.0)" "Script: v9.8.7, release v9.9.0 is available: sh self-update"
ok "release: unknown" "$(release_line_of '')" "Script: v9.8.7, the latest release is unknown."

# The release key lives in allowed_signers, the README shows the same line and its fingerprint to users.
release_fp=$(ssh-keygen -lf allowed_signers | cut -d ' ' -f 2)
ok "release key: one line in allowed_signers" "$(wc -l <allowed_signers)" 1
ok "release key: README has the line" "$(grep -cxF "echo '$(cat allowed_signers)' >~/.config/orca-pods/allowed_signers" README.md)" 1
ok "release key: README has the fingerprint" "$(grep -cF "Its fingerprint is \`$release_fp\`." README.md)" 1

# sign-release.sh uploads only signatures that self-update accepts. git and gh are stand-ins, no network.
mkdir -p "$tmp/signrel/bin"
cp -r build.sh lib server op-client.sh op-server.sh sign-release.sh allowed_signers "$tmp/signrel"
cat >"$tmp/signrel/bin/git" <<'EOF'
#!/bin/sh
case "$1" in describe) echo v9.8.7 ;; status) ;; *) exit 1 ;; esac
EOF
# The draft of CI is the build of the same checkout above.
cat >"$tmp/signrel/bin/gh" <<'EOF'
#!/bin/sh
echo "$*" >>"$GH_LOG"
if [ "$1 $2" = "release download" ]; then
  while [ "$#" -gt 1 ]; do [ "$1" = -D ] && dir=$2; shift; done
  cp "$GH_DRAFT/op-client" "$GH_DRAFT/op-server" "$dir/"
fi
EOF
chmod +x "$tmp/signrel/bin/git" "$tmp/signrel/bin/gh"
sign_release() {
  : >"$tmp/gh.log"
  PATH="$tmp/signrel/bin:$PATH" GH_LOG="$tmp/gh.log" GH_DRAFT="$tmp/src/dist" \
    "$tmp/signrel/sign-release.sh" "$1" </dev/null >/dev/null 2>"$tmp/signrel.err"
}
sign_release "$tmp/other"; ok "sign-release: other key refused" $? 1
ok "sign-release: other key, nothing uploaded or published" "$(grep -c 'release upload\|release edit' "$tmp/gh.log")" 0
ok "sign-release: other key, no signature left" "$(find "$tmp/signrel/dist" -name '*.sig' | wc -l)" 0
other_fp=$(ssh-keygen -lf "$tmp/other.pub" | cut -d ' ' -f 2)
ok "sign-release: names the key that signed" "$(grep -cxF "Signed with: $other_fp" "$tmp/signrel.err")" 1
ok "sign-release: names the release key" "$(grep -cxF "Release key: $release_fp" "$tmp/signrel.err")" 1
printf 'orca-pods %s\n' "$(cat "$tmp/key.pub")" >"$tmp/signrel/allowed_signers"
sign_release "$tmp/key"; ok "sign-release: release key accepted" $? 0
ok "sign-release: release key, uploaded and published" "$(grep -c '^release upload v9.8.7 \|^release edit v9.8.7 ' "$tmp/gh.log")" 2
(cd "$tmp" && sign_release key); ok "sign-release: key path relative to the caller" $? 0
# The signatures of the run above are still in dist/, a failed signing must not leave them behind.
sign_release "$tmp/no-such-key"; r=$?; ok "sign-release: missing key refused" "$([ "$r" -ne 0 ] && echo yes)" yes
ok "sign-release: missing key, no signature left" "$(find "$tmp/signrel/dist" -name '*.sig' | wc -l)" 0
# A broken allowed_signers is not reported as a wrong key.
echo 'orca-pods ssh-ed25519 broken' >"$tmp/signrel/allowed_signers"
sign_release "$tmp/key"; ok "sign-release: broken allowed_signers refused" $? 1
ok "sign-release: broken allowed_signers, nothing uploaded" "$(grep -c 'release upload' "$tmp/gh.log")" 0
ok "sign-release: broken allowed_signers reported" "$(grep -c 'does not verify with allowed_signers' "$tmp/signrel.err")" 1
ok "sign-release: broken allowed_signers is no key mismatch" "$(grep -c 'Signed with' "$tmp/signrel.err")" 0

# Every command main dispatches is described in help, so the help does not fall behind.
for role in server client; do
  help=$(PODS_CONFIG="$tmp/none" PODS_STORE="$tmp/store" "./op-$role.sh" help)
  ok "op-$role help" $? 0
  missing=""
  for cmd in $(sed -n '/^main() {/,/^}/s/^    \([a-z|-]*\)).*/\1/p' "op-$role.sh" | tr '|' ' '); do
    case $cmd in -*) continue ;; esac
    printf '%s\n' "$help" | grep -Eq "^  ([a-z-]+ \| )?$cmd( |$)" || missing="$missing $cmd"
  done
  ok "op-$role help lists every command" "$missing" ""
  err=$(PODS_CONFIG="$tmp/none" PODS_STORE="$tmp/store" "./op-$role.sh" no-such-command 2>&1 >/dev/null)
  ok "op-$role unknown command" $? 1
  # As root, the refusal to run with sudo comes first.
  [ "$(id -u)" -eq 0 ] || ok "op-$role unknown command message" "$err" "Unknown command: no-such-command. Run: op-$role.sh help"
done

# Every script we own carries the SPDX header. The list comes from git, so a new script cannot slip past.
spdx_files=$(git ls-files '*.sh' 'image/bin/*' 'server/bin/*' Dockerfile)
spdx_missing=""
[ -n "$spdx_files" ] || spdx_missing="no files from git ls-files"
for f in $spdx_files; do
  grep -qx '# SPDX-License-Identifier: AGPL-3.0-or-later' "$f" || spdx_missing="$spdx_missing $f"
done
ok "spdx: header in every script" "$spdx_missing" ""

if command -v shellcheck >/dev/null; then
  shellcheck -x -S warning -e SC1091,SC2034 op-client.sh op-server.sh dev.sh build.sh test.sh sign-release.sh lib/common.sh tests/*.sh server/bin/[a-z]* server/lib/*.sh image/bin/[a-z]*
  ok "shellcheck" $? 0
else
  echo "SKIP  shellcheck not installed"
fi

[ "$FAILS" -eq 0 ] && echo "RESULT: all OK" || { echo "RESULT: $FAILS failed"; exit 1; }
