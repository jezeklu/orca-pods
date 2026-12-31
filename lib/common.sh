# shellcheck shell=sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Lukáš Ježek <https://github.com/jezeklu>
# Shared by op-client and op-server. The caller sets ROLE before this file is loaded.

set -eu

# Debian keeps nft in /usr/sbin, which is not on the PATH of every session.
PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"
export PATH

MIN_PODMAN=5.0.0
# build.sh writes the release tag here.
VERSION=dev
RELEASES=https://github.com/jezeklu/orca-pods/releases

prog=${0##*/}

CONFIG="${PODS_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/orca-pods/$ROLE.env}"
if [ -f "$CONFIG" ]; then
  # shellcheck disable=SC1090
  . "$CONFIG"
fi

INSTANCE="${PODS_INSTANCE:-$ROLE}"
case "$INSTANCE" in
  ""|*[!a-z0-9-]*|-*|secrets) echo "Invalid instance name '$INSTANCE', use lowercase letters, digits and dashes." >&2; exit 1 ;;
esac

IMAGE="${PODS_IMAGE:-docker.io/jezeklu/orca-pods:$ROLE-latest}"
PULL="${PODS_PULL:-1}"
STORE="${PODS_STORE:-${XDG_DATA_HOME:-$HOME/.local/share}/orca-pods}/$INSTANCE"
# Must stay under /run/user, pasta cannot open a runroot from /home under SELinux.
# Own root and runroot per instance also mean own network namespace and firewall.
RUNROOT="/run/user/$(id -u)/orca-pods-$INSTANCE"

require_user() {
  [ "$(id -u)" -ne 0 ] || { echo "Run without sudo, $prog is rootless." >&2; exit 1; }
}

pod() {
  podman --root "$STORE/podman" --runroot "$RUNROOT" \
    --network-config-dir "$STORE/networks" "$@"
}

prepare_store() {
  mkdir -p "$STORE/podman" "$STORE/networks"
  # Set only here: Podman refuses to start when the file is missing, doctor runs before it exists.
  CONTAINERS_CONF_OVERRIDE="$STORE/containers.conf"
  export CONTAINERS_CONF_OVERRIDE
  # Explicit, because the firewalld driver would change firewalld on the host.
  printf '[network]\nfirewall_driver = "nftables"\n' >"$CONTAINERS_CONF_OVERRIDE"
}

# SELinux: every container runs with label=disable. The private store sits in the home directory,
# where the host policy would refuse to execute it, and relabelling needs root. Isolation comes from
# the user namespace, seccomp, dropped capabilities and the firewall.

# dev in a user namespace of the store: container UID n is n + 1, see --uidmap.
DEV_IN_NS=30101

# dev (UID 30100 in the container, see --uidmap) as seen by the host. The running user namespace
# comes first: the ACLs must match it, and it stays older than /etc/subuid until the pause process ends.
# Otherwise the lines of the user in file order, the way Podman builds the map.
SUBUID_FILE=/etc/subuid
dev_host_uid() {
  pod unshare cat /proc/self/uid_map 2>/dev/null | ns_to_host && return 0
  awk -F: -v u="$(id -un)" -v n="$(id -u)" 'BEGIN { at = 1 } $1 == u || $1 == n { print at, $2, $3; at += $3 }' \
    "$SUBUID_FILE" | ns_to_host && return 0
  echo "Cannot find the host UID of dev: $SUBUID_FILE needs at least $DEV_IN_NS subordinate IDs for $(id -un)." >&2
  return 1
}

# Orca tells its own stale lock from one held by another machine by the machine id. The image brings
# its own, so after an image change Orca would take its own old lock for a foreign one and not clear it.
# A random id, never the host's.
new_machine_id() {
  od -An -N16 -tx1 /dev/urandom | tr -d ' \n'
  echo
}

ns_to_host() { # uid_map lines on stdin
  awk -v id="$DEV_IN_NS" '$1 <= id && id < $1 + $3 { print $2 + id - $1; found = 1; exit } END { exit !found }'
}

# Global IPv4 addresses of the host, read once at start. IPv6 is dropped as a whole.
host_addresses() {
  ip -4 -o addr show scope global | awk '{ sub("/.*", "", $4); print $4 }' | sort -u
}

# For the isolation tests: host addresses with a service on 443, which the firewall otherwise lets through.
# Not the one pasta copies into the namespace (argument), traffic to it never leaves.
host_443_targets() { # address-of-the-default-route
  for a in $(host_addresses); do
    [ "$a" != "$1" ] || continue
    ! curl -sS -m 3 -o /dev/null "http://$a:443/" 2>/dev/null || echo "$a"
  done
}

# The own addresses of the host get a rule of their own: a public one is in no private range, and
# nft refuses overlapping elements in one set.
# The server passes the internal targets of PODS_ALLOW as "address port" lines. They come before
# every drop, so exactly these pairs reach the LAN or the VPN, nothing else on the same address.
firewall_rules() { # [allowed "address port" lines]
  own=$(host_addresses | paste -sd, - | sed 's/,/, /g')
  allowed=$(printf '%s\n' "${1:-}" | awk 'NF == 2 { printf "%s%s . %s", sep, $1, $2; sep = ", " }')
  cat <<'NFT'
destroy table inet orca_pods

table inet orca_pods {
  chain forward {
    type filter hook forward priority filter - 10; policy accept;
    iifname != "br-orca-pods" return
    meta nfproto ipv6 drop
NFT
  [ -z "$allowed" ] || echo "    ip daddr . tcp dport { $allowed } accept"
  cat <<'NFT'
    ip daddr {
      0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16,
      172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15,
      224.0.0.0/4, 240.0.0.0/4
    } drop
NFT
  [ -z "$own" ] || echo "    ip daddr { $own } drop"
  echo "    tcp dport 443 accept"
  # Plain HTTP for apt and image builds in a server with containers inside, after every drop.
  [ "$ROLE" != server ] || [ "${CONTAINERS:-}" != 1 ] || echo "    tcp dport 80 accept"
  cat <<'NFT'
    meta l4proto udp accept
    drop
  }
  chain input {
    type filter hook input priority filter - 10; policy accept;
    iifname "br-orca-pods" drop
  }
}
NFT
}

# Inside a server with PODS_CONTAINERS=1 its firewall blocks the same targets, so a pass proves less.
NESTED_MARKER=/run/orca-pods/nested
nested_note() {
  [ ! -e "$NESTED_MARKER" ] || echo "WARNING: inside a server with containers the outer firewall also blocks the LAN and the host, so these checks prove less. The firewall test that counts is ./test.sh vm."
}

# Holds the rootless network namespace open, so the firewall exists before the workload starts.
net_up() {
  pod network exists orca-pods-net || pod network create --disable-dns --interface-name br-orca-pods orca-pods-net >/dev/null
  pod run -d --rm --name orca-pods-fw --network orca-pods-net --read-only --cap-drop=all \
    --security-opt no-new-privileges --security-opt label=disable orca-pods sleep infinity >/dev/null
}

# Reads rules from stdin (nft accepts only a pipe in this context). Fails unless the table is really loaded.
# Callers must not start the workload after a failure.
load_fw() {
  pod unshare --rootless-netns nft -f - || return 1
  pod unshare --rootless-netns nft list table inet orca_pods >/dev/null
}

# Ubuntu's AppArmor profile lets pasta refuse a signal from the podman profile, so the last container
# cannot be removed. A plain shell is allowed to send it, then removal works.
remove_containers() { # seconds names...
  wait=$1; shift
  out=$(pod rm -f -t "$wait" "$@" 2>&1) && return 0
  case "$out" in
    *"kill network process"*) ;;
    *) echo "$out" >&2; return 1 ;;
  esac
  pidfile=$(find "$RUNROOT" -name rootless-netns-conn.pid 2>/dev/null | head -n 1)
  [ -z "$pidfile" ] || kill "$(cat "$pidfile")" 2>/dev/null || true
  sleep 1
  pod rm -f -t 0 "$@" >/dev/null 2>&1
}

on_terminal() { [ -t 2 ]; }

# Progress only on a terminal, a start under systemd writes to the journal. Progress and error share
# stderr, so after a failure a quiet pull runs once more for the text of the messages.
pull_once() { # pull options...
  if on_terminal && pod pull "$@" "$IMAGE" >/dev/null; then return 0; fi
  err=$(pod pull -q "$@" "$IMAGE" 2>&1 >/dev/null)
}

pull_image() {
  pull_once && return 0
  case "$err" in
    *unauthorized*|*"authentication required"*) ;;
    *) return 1 ;;
  esac
  # A stale saved registry login breaks even a public image, so retry without any login.
  anon=$(mktemp)
  echo '{}' >"$anon"
  if pull_once --authfile "$anon"; then
    echo "WARNING: the saved login for the registry was rejected, pulled without it. Renew or remove that login." >&2
    rm -f "$anon"
    return 0
  fi
  rm -f "$anon"
  return 1
}

# A long step that reports no progress of its own, such as Podman copying layers. On a terminal the
# seconds count up after the message, so a wait does not look like a hang. The output of the step
# waits in a file until the line ends, it would land in the counter. Not for steps that ask or whose
# stdout the caller reads.
STEP_TICK="" STEP_OPEN=0
step() { # message command...
  step_msg=$1; shift
  step_log=$(mktemp) || return 1
  printf '%s...' "$step_msg" >&2
  STEP_OPEN=1
  if [ -t 2 ]; then
    step_parent=$$
    (
      s=0
      while sleep 1 && kill -0 "$step_parent" 2>/dev/null; do
        s=$((s + 1))
        printf '\r%s... %s s' "$step_msg" "$s" >&2
      done
    ) &
    STEP_TICK=$!
  fi
  if "$@" >"$step_log" 2>&1; then step_rc=0; else step_rc=$?; fi
  step_stop
  cat "$step_log" >&2
  rm -f "$step_log"
  return "$step_rc"
}

# Also from teardown: a background job ignores Ctrl-C, the counter would write over the cleanup.
step_stop() {
  if [ -n "$STEP_TICK" ]; then
    kill "$STEP_TICK" 2>/dev/null || true
    wait "$STEP_TICK" 2>/dev/null || true
    STEP_TICK=""
  fi
  [ "$STEP_OPEN" = 0 ] || echo >&2
  STEP_OPEN=0
}

prune_images() { pod image prune -f >/dev/null; }

# Rootless Podman cannot shift IDs on mounts, so the first container of an image with the map of
# the role copies all layers, the later ones reuse the copy. The file names the image started last.
new_image() {
  [ "$(cat "$STORE/image-started" 2>/dev/null)" != "$(pod image inspect -f '{{.Id}}' orca-pods 2>/dev/null)" ]
}
image_started() {
  pod image inspect -f '{{.Id}}' orca-pods >"$STORE/image-started" 2>/dev/null || rm -f "$STORE/image-started"
}

# Offline start keeps working with the last image. The store is private, so pruning cannot touch other images.
update_image() {
  [ "$PULL" = 1 ] || return 0
  echo "Pulling $IMAGE, a new image takes a few minutes..." >&2
  update_old=$(pod image inspect -f '{{.Id}}' orca-pods 2>/dev/null || true)
  if pull_image; then
    pod tag "$IMAGE" orca-pods
    if [ "$update_old" = "$(pod image inspect -f '{{.Id}}' orca-pods)" ]; then
      prune_images
    elif [ -n "$update_old" ]; then
      # The old image may hold a few GB, with its copy for the map of the container.
      step "Removing the old image" prune_images
    else
      prune_images
    fi
  elif pod image exists orca-pods; then
    echo "WARNING: could not pull a new image, using the last one: ${err##*Error: }" >&2
  else
    echo "Cannot pull $IMAGE and no local image exists: ${err##*Error: }" >&2
    exit 1
  fi
}

# The tag of the latest published release, read from a redirect. Short timeouts, a start may be offline.
latest_release() {
  url=$(curl -fsS --connect-timeout 2 -m 4 -o /dev/null -w '%{redirect_url}' "$RELEASES/latest" 2>/dev/null) || return 1
  case "${url##*/}" in
    v[0-9]*) echo "${url##*/}" ;;
    *) return 1 ;;
  esac
}

release_line() { # latest
  if [ "$VERSION" = dev ]; then
    echo "Script: built from a checkout${1:+, the latest release is $1}."
  elif [ -z "$1" ]; then
    echo "Script: $VERSION, the latest release is unknown."
  elif [ "$1" = "$VERSION" ]; then
    echo "Script: $VERSION, the latest release."
  else
    echo "Script: $VERSION, release $1 is available: $prog self-update"
  fi
}

# Podman waits out a rate limit without a word until the timeout ends it, only the debug log names it.
# The log holds no credentials, image_reason reads it and it is deleted right away.
read_manifest() { # log, options...
  manifest_log=$1; shift
  timeout 10 podman --log-level debug manifest inspect "$@" "$IMAGE" 2>"$manifest_log"
}

# Why read_manifest failed, in a few words. The text of a registry is cut and loses control characters.
image_reason() { # exit code, log
  reason=$(grep '^Error: ' "$2" | tail -n 1 | tr -cd '[:print:]')
  if grep -qiE 'level=debug msg="Too many requests to |^Error: .*(toomanyrequests|too many requests)' "$2"; then
    echo "the rate limit of the registry is reached, try again later"
  elif [ "$1" = 124 ]; then
    echo "the registry did not answer in 10 seconds"
  else
    case "$reason" in
      *unauthorized*|*"authentication required"*) echo "the registry refused access" ;;
      "") echo "podman failed with exit code $1" ;;
      *) reason=${reason#Error: }; printf '%s\n' "${reason#reading image \"*\": }" | cut -c1-200 ;;
    esac
  fi
}

# newer when the registry holds another image than the local one, such as the weekly rebuild with
# security updates, current when it holds this one, unknown and the reason when it cannot tell.
# Reads only the manifest list, which names the digest a pull would store.
image_state() {
  digest=$(pod image inspect -f '{{.Digest}}' orca-pods 2>/dev/null) || digest=""
  [ -n "$digest" ] || { echo "unknown there is no local image to compare"; return 0; }
  log=$(mktemp) rc=0
  list=$(read_manifest "$log") || rc=$?
  # The same as in pull_image: a stale saved login breaks even a public image.
  if [ "$rc" != 0 ] && grep -qE '^Error: .*(unauthorized|authentication required)' "$log"; then
    anon=$(mktemp) rc=0
    echo '{}' >"$anon"
    list=$(read_manifest "$log" --authfile "$anon") || rc=$?
    rm -f "$anon"
  fi
  if [ "$rc" != 0 ]; then
    echo "unknown $(image_reason "$rc" "$log")"
    rm -f "$log"
    return 0
  fi
  rm -f "$log"
  case "$list" in
    *'"manifests"'*) ;;
    *) echo "unknown the registry sent no manifest list"; return 0 ;;
  esac
  case "$list" in
    *"\"$digest\""*) echo current ;;
    *) echo newer ;;
  esac
}

# Which image it is, such as "0.5.0, built 2026-12-30". The weekly rebuild keeps the version of the
# release, only the date tells the builds apart. It is in UTC like the date tags in the registry.
# Local builds and images from before the label have only the date.
image_version() { # image, default orca-pods
  pod image inspect -f '{{with index .Labels "org.opencontainers.image.version"}}{{.}}, {{end}}built {{.Created.UTC.Format "2006-01-02"}}' \
    "${1:-orca-pods}" 2>/dev/null | tr -cd '[:print:]'
}

# Signature first, the new file is never run before it. The trusted key stays on the host,
# the container cannot reach it, so code from the container does not get here unsigned.
self_update() {
  name=op-$ROLE
  signers=$(dirname "$CONFIG")/allowed_signers
  [ -f "$signers" ] || { echo "$signers with the signing public key is missing, see README." >&2; exit 1; }
  self=$(readlink -f "$0")
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  if [ -n "${PODS_RELEASE_DIR:-}" ]; then
    cp "$PODS_RELEASE_DIR/$name" "$PODS_RELEASE_DIR/$name.sig" "$work/"
  else
    for file in "$name" "$name.sig"; do
      curl -fsSL -o "$work/$file" "$RELEASES/latest/download/$file"
    done
  fi
  if ! ssh-keygen -Y verify -f "$signers" -I orca-pods -n orca-pods -s "$work/$name.sig" \
    <"$work/$name" >/dev/null 2>&1; then
    echo "Invalid signature, nothing changed." >&2
    exit 1
  fi
  chmod +x "$work/$name"
  mv "$work/$name" "$self"
  echo "Script updated from a signed release: $("$self" version)"
}

os_family() {
  file="${OS_RELEASE:-/etc/os-release}"
  [ -r "$file" ] || { echo unknown; return; }
  # shellcheck disable=SC1090
  ids=$(. "$file"; echo "${ID:-} ${ID_LIKE:-}")
  for id in $ids; do
    case "$id" in
      arch|fedora|debian) echo "$id"; return ;;
      ubuntu) echo debian; return ;;
      rhel|centos) echo fedora; return ;;
    esac
  done
  echo unknown
}

# Arguments: extra packages the role needs, the same name on every distribution.
packages_cmd() {
  extra=${1:-}
  case "$(os_family)" in
    arch) echo "sudo pacman -S --needed podman passt nftables acl iproute2 curl openssh $extra" ;;
    fedora) echo "sudo dnf install podman passt nftables acl iproute curl openssh $extra" ;;
    # dbus-user-session: without it Debian has no user session bus and Podman cannot create cgroups.
    debian) echo "sudo apt install podman passt nftables acl iproute2 curl openssh-client uidmap dbus-user-session $extra" ;;
    *) echo "Install: podman, passt, nftables, acl, iproute2, curl, ssh-keygen $extra" ;;
  esac
}

version_ok() {
  [ "$(printf '%s\n%s\n' "$MIN_PODMAN" "$1" | sort -V | head -n 1)" = "$MIN_PODMAN" ]
}

# Programs the host runs for the role, beyond the base system (coreutils, awk, sed, util-linux).
# ip reads the host addresses for the firewall, curl and ssh-keygen fetch and verify a self-update.
# Arguments: extra tools the role needs.
doctor() {
  bad=0
  for tool in podman pasta nft setfacl getfacl ip curl ssh-keygen "$@"; do
    if ! command -v "$tool" >/dev/null; then
      echo "FAIL  missing $tool"
      bad=1
    fi
  done
  if command -v podman >/dev/null; then
    version=$(podman --version | awk '{print $NF}')
    if version_ok "$version"; then
      echo "OK    Podman $version"
    else
      echo "FAIL  Podman $version, need at least $MIN_PODMAN"
      bad=1
    fi
  fi
  if ! grep -q "^$(id -un):" /etc/subuid 2>/dev/null; then
    echo "FAIL  user $(id -un) has no entry in /etc/subuid"
    bad=1
  fi
  [ "$bad" -eq 0 ] || return 1
  echo "OK    all requirements met"
}
