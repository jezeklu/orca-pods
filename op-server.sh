#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Lukáš Ježek <https://github.com/jezeklu>
# Isolated Orca server in a rootless container.
# Run it with help for the commands.

ROLE=server
# -i NAME picks an instance by its settings file, so it comes before the settings load.
SELECTED=""
case "${1:-}" in
  -i|--instance) SELECTED=${2:-}; [ -z "$SELECTED" ] || shift 2 ;;
  --instance=*) SELECTED=${1#--instance=}; [ -z "$SELECTED" ] || shift ;;
esac
case "${1:-}" in
  -i|--instance|--instance=*) echo "Usage: ${0##*/} -i NAME COMMAND" >&2; exit 1 ;;
esac
# Settings named in the environment pick the instance too, the unit starts it that way.
CHOSEN="$SELECTED${PODS_CONFIG:-}${PODS_INSTANCE:-}"
if [ -n "$SELECTED" ]; then
  case "$SELECTED" in
    *[!a-z0-9-]*|-*) echo "Invalid instance name '$SELECTED', use lowercase letters, digits and dashes." >&2; exit 1 ;;
  esac
  selected_config="${XDG_CONFIG_HOME:-$HOME/.config}/orca-pods/$SELECTED.env"
  if [ -n "${PODS_CONFIG:-}" ] && [ "$(readlink -m "$PODS_CONFIG")" != "$(readlink -m "$selected_config")" ]; then
    echo "-i $SELECTED and PODS_CONFIG=$PODS_CONFIG name different settings, use one of them." >&2
    exit 1
  fi
  if [ -n "${PODS_INSTANCE:-}" ] && [ "$PODS_INSTANCE" != "$SELECTED" ]; then
    echo "-i $SELECTED and PODS_INSTANCE=$PODS_INSTANCE name different instances, use one of them." >&2
    exit 1
  fi
  if [ ! -f "$selected_config" ]; then
    echo "No instance $SELECTED, $selected_config is missing. Create it: ${0##*/} create $SELECTED" >&2
    exit 1
  fi
  PODS_CONFIG=$selected_config
  PODS_INSTANCE=$SELECTED
fi

# @include common.sh
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"

if [ -n "$SELECTED" ]; then
  [ "$INSTANCE" = "$SELECTED" ] || { echo "$CONFIG sets PODS_INSTANCE=$INSTANCE, not $SELECTED." >&2; exit 1; }
  # Every hint names the instance, so it can be run as printed.
  prog="$prog -i $SELECTED"
fi
# client.env belongs to op-client.
[ "$INSTANCE" != client ] || { echo "The instance name client is taken by op-client." >&2; exit 1; }

PORT="${PODS_PORT:-6769}"
DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
# One folder per instance, so a new instance never gets the tokens of another one. The dot keeps it
# apart from the stores, an instance name has none.
DEFAULT_SECRETS="$DATA_HOME/orca-pods/secrets.d/$INSTANCE"
# DEPRECATED(shared-secrets): the default before v0.4.0, shared by every instance. doctor tells how to move it.
OLD_SECRETS="$DATA_HOME/orca-pods/secrets"
SECRETS="${PODS_SECRETS_DIR:-}"
RUNTIMES="${PODS_RUNTIMES:-}"
case "$RUNTIMES" in
  *[!a-z0-9@.\ -]*) echo "PODS_RUNTIMES is a space-separated list such as \"node@24 python@3.13\"." >&2; exit 1 ;;
esac
[ -z "${PODS_NODE_VERSIONS:-}" ] || echo "WARNING: PODS_NODE_VERSIONS is replaced by PODS_RUNTIMES, for example PODS_RUNTIMES=\"node@24\"." >&2
TOOLS="${PODS_TOOLS:-}"
case "$TOOLS" in
  *[!a-z0-9\ -]*) echo "PODS_TOOLS is a space-separated list of tool names." >&2; exit 1 ;;
esac
# More ports of the container on 127.0.0.1 of the host, for a dev server in the browser of the host.
# 6768 is Orca inside, which PODS_PORT publishes already.
PUBLISH="${PODS_PUBLISH:-}"
case "$PUBLISH" in
  *[!0-9\ ]*) echo "PODS_PUBLISH is a space-separated list of ports such as \"3000 5173\"." >&2; exit 1 ;;
esac
for port in $PUBLISH; do
  case "$port" in
    0*|??????*) echo "PODS_PUBLISH: $port is no port." >&2; exit 1 ;;
  esac
  [ "$port" -le 65535 ] || { echo "PODS_PUBLISH: $port is no port." >&2; exit 1; }
  { [ "$port" != "$PORT" ] && [ "$port" != 6768 ]; } \
    || { echo "PODS_PUBLISH: $port is taken by Orca, PODS_PORT publishes it already." >&2; exit 1; }
  [ "$(printf '%s\n' $PUBLISH | grep -cx "$port")" = 1 ] || { echo "PODS_PUBLISH lists $port twice." >&2; exit 1; }
done
# Internal targets the firewall lets through, name:port or address:port, see resolve_allow.
ALLOW="${PODS_ALLOW:-}"
allow_usage() { # entry
  echo "PODS_ALLOW is a space-separated list of name:port or address:port such as \"git.internal.example:443\", not '$1'." >&2
  exit 1
}
# The whole value first, so the loop below never meets a glob character.
case "$ALLOW" in
  *[!a-z0-9.:\ -]*) allow_usage "$ALLOW" ;;
esac
for target in $ALLOW; do
  name=${target%:*} port=${target##*:}
  case "$target" in
    *:*:*|[.-]*|*[.-]:*|*..*|:*) allow_usage "$target" ;;
  esac
  case "$port" in
    ""|*[!0-9]*|0*|??????*) allow_usage "$target" ;;
  esac
  { [ "$name" != "$target" ] && [ "$port" -le 65535 ]; } || allow_usage "$target"
done
MEMORY="${PODS_MEMORY:-10g}"
CONTAINERS="${PODS_CONTAINERS:-}"
case "$CONTAINERS" in
  ""|0|1) ;;
  *) echo "PODS_CONTAINERS is 0 or 1." >&2; exit 1 ;;
esac
# A nested start replaces the tag with the ID it checked.
SERVER_IMAGE=orca-pods
HOME_DIR="$STORE/home"
STATE_DIR="$STORE/state"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
# Where -i and create look for the settings of an instance.
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/orca-pods"
UNIT="$UNIT_DIR/orca-pods-$INSTANCE.service"
# Orca releases the host downloads once for all instances, see orca_install.
ORCA_RELEASES=https://github.com/stablyai/orca/releases
ORCA_CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/orca-pods/orca"
# Follows network changes for PODS_ALLOW. The name stays outside orca-pods-*.service, which is what
# installed_instances reads.
watch_unit() { # instance
  echo "refresh-orca-pods-$1.service"
}
WATCH_UNIT=$(watch_unit "$INSTANCE")
# Pulls the images of all instances before they start, see pull_all. One for all instances, its name
# also stays outside orca-pods-*.service.
PULL_UNIT=pull-orca-pods.service

# The image PATH starts in the home of dev, which dev controls. Root gets a fixed one.
ROOT_PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
root_exec() { # command...
  pod exec --env "PATH=$ROOT_PATH" orca-pods-server "$@"
}

running() {
  [ "$(pod container inspect --format '{{.State.Running}}' orca-pods-server 2>/dev/null)" = true ]
}

# Also when Podman or the store is missing, without creating the store.
instance_running() {
  command -v podman >/dev/null && [ -d "$STORE/podman" ] && running
}

require_running() {
  running || { echo "The server is not running. Run: $prog start" >&2; exit 1; }
}

# Refuses anything wider than one dedicated folder, the path goes into the container.
check_secrets() {
  [ -n "$SECRETS" ] || { echo "Set PODS_SECRETS_DIR in $CONFIG." >&2; return 1; }
  case "$SECRETS" in
    /*) ;;
    *) echo "PODS_SECRETS_DIR must be an absolute path." >&2; return 1 ;;
  esac
  case "$SECRETS" in
    *:*|*,*) echo "PODS_SECRETS_DIR must not contain a colon or a comma." >&2; return 1 ;;
  esac
  real=$(readlink -m "$SECRETS")
  case "$real/" in
    */.ssh/*) echo "PODS_SECRETS_DIR must not contain .ssh." >&2; return 1 ;;
  esac
  case "$HOME/" in
    "$real"/*) echo "PODS_SECRETS_DIR must not be the home directory or above it." >&2; return 1 ;;
  esac
  [ -d "$SECRETS" ] || { echo "Directory $SECRETS is missing." >&2; return 1; }
  check_secrets_apart "$real"
}

# Installed instances, one line each: the name and the settings file, as their units start them.
installed_instances() {
  for unit in "$UNIT_DIR"/orca-pods-*.service; do
    [ -f "$unit" ] || continue
    name=$(sed -n 's/^Environment=PODS_INSTANCE=//p' "$unit")
    config=$(sed -n 's/^Environment=PODS_CONFIG=//p' "$unit")
    [ -n "$name" ] || continue
    printf '%s %s\n' "$name" "$config"
  done
}

# Settings of another instance come from its file only, the way its unit starts it.
# A file that does not load gives empty values.
instance_secrets() { # config
  # shellcheck disable=SC1090
  ( unset PODS_SECRETS_DIR; [ ! -f "$1" ] || . "$1" >/dev/null 2>&1; echo "${PODS_SECRETS_DIR:-}" ) 2>/dev/null || true
}

instance_store() { # name config
  # shellcheck disable=SC1090
  ( unset PODS_STORE; [ ! -f "$2" ] || . "$2" >/dev/null 2>&1; echo "${PODS_STORE:-$DATA_HOME/orca-pods}/$1" ) 2>/dev/null || true
}

instance_port() { # config
  # shellcheck disable=SC1090
  ( unset PODS_PORT; [ ! -f "$1" ] || . "$1" >/dev/null 2>&1; echo "${PODS_PORT:-6769}" ) 2>/dev/null || true
}

# PODS_PORT and the ports of PODS_PUBLISH, one per line: every host port the instance takes.
instance_ports() { # config
  # shellcheck disable=SC1090,SC2086
  ( unset PODS_PORT PODS_PUBLISH; [ ! -f "$1" ] || . "$1" >/dev/null 2>&1
    printf '%s\n' "${PODS_PORT:-6769}" ${PODS_PUBLISH:-} ) 2>/dev/null || true
}

# Runs a function of this script for another instance, in a fresh shell that loads its settings
# the way its unit does. Its hints name the instance.
for_instance() { # name config function
  PODS_SOURCED=1 PODS_CONFIG=$2 PODS_INSTANCE=$1 sh -c '. "$0"; prog="$prog -i $1"; "$2"' "$(readlink -f "$0")" "$1" "$3"
}

# True when the paths are the same or one is inside the other. Both resolved.
paths_overlap() { # path path
  case "$1/" in "$2"/*) return 0 ;; esac
  case "$2/" in "$1"/*) return 0 ;; esac
  return 1
}

# The container sees everything below its secrets folder. It must not hold the data of an instance,
# nor the secrets of another one. The very same folder is a choice, doctor warns about it.
check_secrets_apart() { # resolved secrets folder
  if paths_overlap "$1" "$(readlink -m "$STORE")"; then
    echo "PODS_SECRETS_DIR must not overlap the data of this instance, $STORE." >&2
    return 1
  fi
  installed_instances | while read -r name config; do
    [ "$name" != "$INSTANCE" ] || continue
    store=$(readlink -m "$(instance_store "$name" "$config")")
    if paths_overlap "$1" "$store"; then
      echo "PODS_SECRETS_DIR must not overlap the data of instance $name, $store." >&2
      exit 1
    fi
    other=$(instance_secrets "$config")
    [ -n "$other" ] || continue
    other=$(readlink -m "$other")
    [ "$other" != "$1" ] || continue
    if paths_overlap "$1" "$other"; then
      echo "PODS_SECRETS_DIR must not be inside the secrets of instance $name, $other, or contain them." >&2
      exit 1
    fi
  done
}

# Secrets that several instances share, and the old shared default. Warnings only, files never move.
secrets_doctor() {
  tab=$(printf '\t')
  list=$(installed_instances | while read -r name config; do
    secrets=$(instance_secrets "$config")
    [ -z "$secrets" ] || printf '%s\t%s\t%s\n' "$(readlink -m "$secrets")" "$name" "$config"
  done | sort)
  [ -n "$list" ] || return 0
  shared=$(printf '%s\n' "$list" | awk -F '\t' '{ n[$1]++; names[$1] = names[$1] " " $2 }
    END { for (s in n) if (n[s] > 1) print s "\t" names[s] }')
  printf '%s\n' "$shared" | while IFS=$tab read -r secrets names; do
    [ -n "$secrets" ] || continue
    echo "WARNING: instances$names share the secrets in $secrets, each sees the tokens of the others."
    echo "      Unless that is on purpose, give each its own folder, $DATA_HOME/orca-pods/secrets.d/<name>,"
    echo "      move only the tokens it needs there, set PODS_SECRETS_DIR in its settings and restart it."
  done
  # DEPRECATED(shared-secrets): one instance alone in the old folder. Shared, the warning above covers it.
  old=$(readlink -m "$OLD_SECRETS")
  case "
$shared" in *"
$old$tab"*) return 0 ;; esac
  printf '%s\n' "$list" | while IFS=$tab read -r secrets name config; do
    [ "$secrets" = "$old" ] || continue
    new="$DATA_HOME/orca-pods/secrets.d/$name"
    echo "WARNING: instance $name keeps its secrets in $old, the old folder that new instances no longer use."
    echo "      Move it to a folder of its own:"
    echo "        systemctl --user stop orca-pods-$name.service"
    echo "        install -d -m 700 $DATA_HOME/orca-pods/secrets.d"
    echo "        mv $old $new"
    echo "      Set PODS_SECRETS_DIR=\"$new\" in $config, then:"
    echo "        systemctl --user start orca-pods-$name.service"
  done
}

# Nested containers: the server maps 0:1:165536, so the user needs that many subordinate UIDs and GIDs,
# and the user namespace that is running must already have them. Nothing here changes the host.
NESTED_IDS=165536
SUBGID_FILE=/etc/subgid
LOGIN_DEFS=/etc/login.defs
NSSWITCH=/etc/nsswitch.conf

subid_count() { # file
  awk -F: -v u="$(id -un)" -v n="$(id -u)" '$1 == u || $1 == n { s += $3 } END { print s + 0 }' "$1" 2>/dev/null || echo 0
}

# Sources of an nsswitch database, without the [action] items.
nss_sources() { # database
  sed -n "s/^$1:[[:space:]]*//p" "$NSSWITCH" 2>/dev/null | sed 's/\[[^]]*\]//g' | tr -s ' \t' '\n' | grep -v '^$'
}

login_def() { # name default
  v=$(awk -v k="$1" '$1 == k { print $2 }' "$LOGIN_DEFS" 2>/dev/null | tail -n 1)
  echo "${v:-$2}"
}

# File part, needs no store: counts the IDs, or prints the one command that adds a free range.
nested_ids_files() {
  me=$(id -un)
  uids=$(subid_count "$SUBUID_FILE"); gids=$(subid_count "$SUBGID_FILE")
  if [ "$uids" -ge "$NESTED_IDS" ] && [ "$gids" -ge "$NESTED_IDS" ]; then
    echo "OK    $uids subordinate UIDs and $gids GIDs for nested containers"
    return 0
  fi
  echo "FAIL  nested containers need $NESTED_IDS subordinate UIDs and GIDs, $me has $uids and $gids"
  other=$(nss_sources subid | grep -vx files | head -n 1)
  if [ -n "$other" ]; then
    echo "      $NSSWITCH takes subordinate IDs from $other, not from $SUBUID_FILE. Add them there."
    return 1
  fi
  # A range over an account this check cannot see would give a nested process the UID of that account.
  other=$({ nss_sources passwd; nss_sources group; } | grep -vx -e files -e systemd | head -n 1)
  if [ -n "$other" ]; then
    echo "      $NSSWITCH lists accounts from $other, which this check cannot see. Pick a free range by hand, see README."
    return 1
  fi
  short=$((NESTED_IDS - uids))
  [ $((NESTED_IDS - gids)) -le "$short" ] || short=$((NESTED_IDS - gids))
  size=$(( (short + 65535) / 65536 * 65536 ))
  min=$(login_def SUB_UID_MIN 100000); gmin=$(login_def SUB_GID_MIN 100000)
  [ "$gmin" -le "$min" ] || min=$gmin
  max=$(login_def SUB_UID_MAX 600100000); gmax=$(login_def SUB_GID_MAX 600100000)
  [ "$gmax" -ge "$max" ] || max=$gmax
  # systemd-nspawn allocates from 524288 upward, unless the distribution starts there itself (Fedora).
  cap=0; below=""
  [ "$min" -ge 524288 ] || { cap=524288; below=" that ends below 524288"; }
  range=$({
    awk -F: 'NF >= 3 { print $2, $2 + $3 - 1 }' "$SUBUID_FILE" "$SUBGID_FILE" 2>/dev/null
    getent passwd | awk -F: '{ print $3, $3 }'
    getent group | awk -F: '{ print $3, $3 }'
  } | sort -n | awk -v at="$min" -v size="$size" -v max="$max" -v cap="$cap" '
    $2 < at { next }
    $1 > at + size - 1 { exit }
    { at = $2 + 1 }
    END {
      end = at + size - 1
      if (end > max || (cap && end >= cap)) exit 1
      print at "-" end
    }')
  if [ -z "$range" ]; then
    echo "      No free range of $size IDs between $min and $max$below. Pick one by hand, see README."
    return 1
  fi
  flags=""
  [ "$uids" -ge "$NESTED_IDS" ] || flags="--add-subuids $range"
  [ "$gids" -ge "$NESTED_IDS" ] || flags="${flags:+$flags }--add-subgids $range"
  echo "      Add a free range, then stop every rootless container of $me and run: podman system migrate"
  echo "        sudo usermod $flags $me"
  return 1
}

# Live part: the pause process keeps the old map until every rootless container of the user is gone.
# Prints the steps, never migrates: that would cut off containers of other stores.
nested_live_map() {
  if ! command -v podman >/dev/null || ! version_ok "$(podman --version | awk '{ print $NF }')"; then
    echo "SKIP  running user namespace, Podman is missing or too old"
    return 0
  fi
  need=$((NESTED_IDS + 1))
  uids=$(pod unshare cat /proc/self/uid_map | awk '{ s += $3 } END { print s + 0 }')
  gids=$(pod unshare cat /proc/self/gid_map | awk '{ s += $3 } END { print s + 0 }')
  if [ "$uids" -ge "$need" ] && [ "$gids" -ge "$need" ]; then
    echo "OK    running user namespace has $uids UIDs and $gids GIDs"
    return 0
  fi
  echo "FAIL  the running user namespace has $uids UIDs and $gids GIDs, nested containers need $need"
  echo "      Stop every rootless container of $(id -un): all servers, the client and any other. Then run: podman system migrate"
  return 1
}

# git copies the git settings of the host at install, systemctl and loginctl run the unit,
# ss tells create which ports are taken.
SERVER_TOOLS="git systemctl loginctl ss"
SERVER_PACKAGES="git systemd"

# The shared doctor stays as it is, the client and other roles call it too.
server_doctor() {
  bad=0
  # shellcheck disable=SC2086 # list of tools
  doctor $SERVER_TOOLS || bad=1
  secrets_doctor
  secrets_access_doctor
  allow_doctor
  [ "$CONTAINERS" = 1 ] || return "$bad"
  if nested_ids_files; then
    require_user
    prepare_store
    nested_live_map || bad=1
  else
    bad=1
  fi
  proc_warning
  return "$bad"
}

# A running server also tells whether its git can commit, install does that check on its own.
doctor_cmd() {
  bad=0
  if [ -n "$CHOSEN" ] || [ -z "$(installed_instances | grep -v "^$INSTANCE ")" ]; then
    server_doctor || bad=1
    if instance_running; then git_identity_check; fi
  else
    # Several instances: the host once, then what each instance needs.
    # shellcheck disable=SC2086 # list of tools
    doctor $SERVER_TOOLS || bad=1
    secrets_doctor
    installed_instances | {
      failed=0
      while read -r name config; do
        echo "=== $name"
        for_instance "$name" "$config" instance_doctor || failed=1
      done
      exit "$failed"
    } || bad=1
  fi
  instances_doctor || bad=1
  return "$bad"
}

# The checks of one instance that the host part does not cover.
instance_doctor() {
  bad=0
  if [ "$CONTAINERS" = 1 ]; then
    if nested_ids_files; then
      require_user
      prepare_store
      nested_live_map || bad=1
    else
      bad=1
    fi
    proc_warning
  fi
  secrets_access_doctor
  allow_doctor
  if instance_running; then git_identity_check; fi
  echo "OK    instance $INSTANCE checked"
  return "$bad"
}

# Installed instances that cannot start: a port twice, or a unit whose settings are gone.
instances_doctor() {
  installed_instances | {
    failed=0
    while read -r name config; do
      [ -f "$config" ] && continue
      # -i needs the settings, so the hint names the instance the way its unit does.
      echo "FAIL  instance $name: its settings $config are missing. Remove it: PODS_CONFIG=/dev/null PODS_INSTANCE=$name ${0##*/} uninstall"
      failed=1
    done
    exit "$failed"
  } || return 1
  clashes=$(installed_instances | while read -r name config; do
    instance_ports "$config" | sed "s/\$/ $name/"
  done | awk '{ n[$1]++; names[$1] = names[$1] " " $2 } END { for (p in n) if (n[p] > 1) print p ":" names[p] }')
  [ -n "$clashes" ] || return 0
  printf '%s\n' "$clashes" | while IFS=: read -r port names; do
    echo "FAIL  instances$names use the same port $port, only one of them can start. Change PODS_PORT or PODS_PUBLISH."
  done
  return 1
}

# Read access for dev only, the default ACL covers files added later.
# setfacl -R does not follow symlinks, a link in there grants nothing.
grant_secrets() {
  uid=$(dev_host_uid) || return 1
  setfacl -R -m "u:$uid:rX" "$SECRETS" \
    && find "$SECRETS" -type d -exec setfacl -d -m "u:$uid:rX" {} + \
    || { echo "Cannot set ACLs on $SECRETS, it must be on a local file system." >&2; return 1; }
}

# Runs as root of the user namespace in a home that dev controls. Parents come first and no link is
# followed, so a link such as .local -> a folder of the host user can neither receive nor chown anything.
# The container is stopped meanwhile.
prepare_dirs() { # home state
  mkdir -p "$1" "$2"
  pod unshare sh -c '
    cd "$1" || exit 1
    for d in .agents .agents/skills .claude .claude/skills .local .local/share .local/share/orca-server projects; do
      if [ -L "$d" ] || { [ -e "$d" ] && [ ! -d "$d" ]; }; then
        echo "$1/$d is not a plain directory, the server will not start." >&2; exit 1
      fi
      [ -d "$d" ] || mkdir "$d" || exit 1
    done
    chown -h '"$DEV_IN_NS:$DEV_IN_NS"' . .agents .agents/skills .claude .claude/skills .local .local/share \
      .local/share/orca-server projects && chown -h 1:1 "$2"
  ' sh "$1" "$2"
}

# Containers inside the server (PODS_CONTAINERS=1, see the README): room for the nested range,
# newuidmap through file capabilities, so no NNP, a procfs the nested runtime can mount, and a
# profile that allows sethostname, setdomainname and chroot. The limits bound nested containers too.
run_container() { # options for mounts
  ids=65536 caps=NET_ADMIN pids=4096 env="" publish=""
  security="--security-opt no-new-privileges --security-opt label=disable"
  if [ "$CONTAINERS" = 1 ]; then
    ids=165536 caps=NET_ADMIN,SETUID,SETGID pids=16384
    security="--security-opt label=disable --security-opt unmask=/proc/* --security-opt seccomp=$STORE/seccomp-nested.json"
    env="--env PODS_NESTED=1 --env XDG_RUNTIME_DIR=/run/user/30100 --env DOCKER_HOST=unix:///run/user/30100/podman/podman.sock"
  fi
  # Loopback only, like the port of Orca. A service must listen on 0.0.0.0 in the container.
  for p in $PUBLISH; do publish="$publish -p 127.0.0.1:$p:$p"; done
  # unmask=/proc/* is for Podman, not for the shell.
  set -f
  # shellcheck disable=SC2086 # option lists without whitespace in their values
  pod run -d --rm --name orca-pods-server --hostname "orca-pods-$INSTANCE" \
    --network orca-pods-net --dns 1.1.1.1 --dns 9.9.9.9 \
    --uidmap "0:1:$ids" --gidmap "0:1:$ids" \
    --device /dev/net/tun --cap-drop=all --cap-add="$caps" \
    $security \
    --read-only --tmpfs /tmp:rw,exec,size=2g,mode=1777 --tmpfs /run $env \
    --memory "$MEMORY" --pids-limit "$pids" \
    -p "127.0.0.1:$PORT:6768" $publish "$@" "$SERVER_IMAGE" >/dev/null
  rc=$?
  set +f
  return "$rc"
}

# The profile of nested mode, the pinned upstream default plus three syscalls (see tests/unit.sh).
# build.sh puts it into the release, so the host loads only a profile the signature covers.
seccomp_profile() {
  # @embed server/seccomp-nested.json
  cat "$(dirname "$(readlink -f "$0")")/server/seccomp-nested.json"
}

# Without NNP every setuid file and file capability of the image works for dev. The image reports
# on itself, which guards against a mistake such as an own PODS_IMAGE with sudo, not against a
# hostile image. Reading needs DAC_READ_SEARCH, directories such as /home/dev are 0700.
NESTED_CAPS='/usr/bin/newgidmap cap_setgid=ep
/usr/bin/newuidmap cap_setuid=ep'
check_image() { # image ID
  [ "$(cat "$STORE/image-checked" 2>/dev/null)" != "$1" ] || return 0
  # The scan runs with the map of the server, so Podman copies the layers for it here, see the README.
  echo "Checking the new image, Podman first copies its layers for the larger map, about a minute..." >&2
  if out=$(pod run --rm --network none --cap-drop=all --cap-add=DAC_READ_SEARCH --security-opt no-new-privileges \
      --security-opt label=disable --read-only --uidmap 0:1:165536 --gidmap 0:1:165536 --user 0:0 \
      --entrypoint find "$1" / -xdev -type f \( -perm /6000 -printf 'setid %p\n' -o -exec getcap {} + \) 2>&1) \
    && [ "$(printf '%s\n' "$out" | LC_ALL=C sort)" = "$NESTED_CAPS" ]; then
    printf '%s\n' "$1" >"$STORE/image-checked"
    return 0
  fi
  printf '%s\n' "$out" >&2
  echo "PODS_CONTAINERS=1 needs an image without setuid files and with file capabilities only on newuidmap and newgidmap, the server will not start." >&2
  return 1
}

# Container root is ID 1 of the user namespace. Its setuid files in the home, or setgid files of
# its group, would work for dev without NNP. The container is stopped meanwhile.
check_home() {
  echo "Checking the home..." >&2
  if ! out=$(pod unshare find "$HOME_DIR" -xdev -type f \( -uid 1 -perm -4000 -o -gid 1 -perm -2000 \) -print 2>&1) \
    || [ -n "$out" ]; then
    printf '%s\n' "$out" >&2
    echo "The home has setuid or setgid files of container root, the server will not start. Remove them with: $prog shell" >&2
    return 1
  fi
}

# GNU find asks access(2). The test of busybox calls every file writable for root.
PROC_WRITABLE='find /proc -path "/proc/[0-9]*" -prune -o -path /proc/self -prune -o -path /proc/thread-self -prune -o -type f -writable -print 2>/dev/null'
# Limits of namespaces the writer owns. sys/user holds the namespace counts of an own user namespace,
# which the kernel also checks against every parent, so they cannot be raised past the outer limits.
# Other files there are named one by one, so a new one of a newer kernel stops the tests until someone looks at it.
PROC_ALLOWED='^/proc/sys/user/max_[a-z_]*_namespaces$|^/proc/sys/user/max_(fanotify|inotify)_[a-z]*$|^/proc/sys/user/max_binfmt_misc_interpreters$|^/proc/sys/net/|^/proc/sys/fs/mqueue/|^/proc/sys/kernel/(msg|sem|shm)|^/proc/sys/kernel/(ns_last_pid|pid_max|auto_msgmni)$|^/proc/pressure/'
# Some Ubuntu kernels let container root set kernel.cad_pid for the whole host, which only moves
# the Ctrl-Alt-Del signal to a process of the container. Every other file stops the server.
PROC_KNOWN='^/proc/sys/kernel/cad_pid$'
# The kernel can change with every boot, so this runs at every nested start. find fails on the
# directories it may not enter, and some allowed files are writable always, so an empty list fails.
check_proc() { # file for the warning
  w=$(root_exec sh -c "$PROC_WRITABLE") || true
  extra=$(printf '%s\n' "$w" | grep -vE "$PROC_ALLOWED" | grep . || true)
  unknown=$(printf '%s\n' "$extra" | grep -vE "$PROC_KNOWN" | grep . || true)
  if [ -z "$w" ] || [ -n "$unknown" ]; then
    [ -z "$unknown" ] || printf '%s\n' "$unknown" >&2
    echo "Container root can write the files above in /proc, or the check failed. With PODS_CONTAINERS=1 the server will not start on this kernel." >&2
    return 1
  fi
  if [ -n "$extra" ]; then
    echo "WARNING: this kernel lets container root set kernel.cad_pid for the whole host, so a process in the container can catch Ctrl-Alt-Del of the host. See the README." | tee "$1" >&2
  else
    rm -f "$1"
  fi
}

# Shown again by status and doctor, a start under systemd prints only to the journal.
proc_warning() {
  [ "$CONTAINERS" != 1 ] || [ ! -s "$STORE/proc-warning" ] || cat "$STORE/proc-warning" >&2
}

# One start, stop, test or refresh of an instance at a time. The function runs without the descriptor:
# conmon and pasta would inherit it and hold the lock as long as the containers live.
locked() { # function args...
  exec 9>"$STORE/lock"
  flock -n 9 || { echo "Waiting for another command of instance $INSTANCE to finish..." >&2; flock 9; }
  "$@" 9>&-
  rc=$?
  exec 9>&-
  return "$rc"
}

teardown() {
  trap '' INT TERM HUP PIPE
  set +e
  step_stop
  bad=0
  remove_containers 5 orca-pods-server || { echo "WARNING: could not remove the server" >&2; bad=1; }
  remove_containers 0 orca-pods-fw || { echo "WARNING: could not remove the firewall" >&2; bad=1; }
  if pod network exists orca-pods-net 2>/dev/null; then
    pod network rm orca-pods-net >/dev/null 2>&1 || { echo "WARNING: could not remove the orca-pods-net network" >&2; bad=1; }
  fi
  rm -rf "$RUNROOT"
  if [ "$bad" -eq 0 ]; then echo "Server stopped, data kept."; else echo "Cleanup incomplete, see the warnings above." >&2; fi
  return "$bad"
}

is_ipv4() { # text
  printf '%s\n' "$1" | awk -F. 'NF != 4 { exit 1 } { for (i = 1; i <= 4; i++) if ($i !~ /^[0-9]+$/ || $i > 255) exit 1 }'
}

# Each target of PODS_ALLOW as "name address port", resolved on the host. Only the first address
# counts: --add-host gives the container that one, so the firewall opens exactly what it connects to.
# An address from the file stays while the name still has it: a name with several addresses gets them
# in a changing order, and every switch would cut open connections. All ports of a name get one address.
# A name only the VPN knows may be missing, at boot for example. It stays blocked, which opens nothing.
resolve_allow() { # [file with "name address port" lines]
  resolved=""
  for target in $ALLOW; do
    name=${target%:*} port=${target##*:}
    if is_ipv4 "$name"; then
      addr=$name
    else
      addrs=$(getent ahostsv4 "$name" 2>/dev/null | awk '{ print $1 }')
      addr=$(printf '%s\n' "$addrs" | head -n 1)
      keep=$({ printf '%s' "$resolved"; [ -z "${1:-}" ] || cat "$1" 2>/dev/null; } \
        | awk -v n="$name" '$1 == n { print $2; exit }')
      if [ -n "$keep" ] && printf '%s\n' "$addrs" | grep -qxF -- "$keep"; then addr=$keep; fi
    fi
    if [ -z "$addr" ]; then
      echo "WARNING: cannot resolve $name, $target stays blocked until a refresh or start finds it." >&2
      continue
    fi
    echo "$name $addr $port"
    resolved="$resolved$name $addr $port
"
  done
}

# Exit status 0 when the address lies in one of the CIDR ranges.
in_ranges() { # address range...
  ip=$1; shift
  printf '%s\n' "$@" | awk -v a="$ip" '
    function num(ip,  p) { split(ip, p, "."); return ((p[1] * 256 + p[2]) * 256 + p[3]) * 256 + p[4] }
    NF { split($0, c, "/"); size = 2 ^ (32 - (c[2] == "" ? 32 : c[2]))
         if (int(num(a) / size) == int(num(c[1]) / size)) { found = 1; exit } }
    END { exit !found }'
}

# The firewall must still keep the host and the container network closed. 169.254.0.0/16 holds the
# address pasta maps to the host. The subnet of orca-pods-net exists only after net_up.
LOCAL_RANGES="0.0.0.0/8 127.0.0.0/8 169.254.0.0/16 224.0.0.0/4 240.0.0.0/4"
check_allowed() { # "name address port" lines
  [ -n "$1" ] || return 0
  subnets=$(pod network inspect orca-pods-net | sed -n 's/^ *"subnet": *"\([0-9./]*\)".*/\1/p')
  [ -n "$subnets" ] || { echo "Cannot read the subnet of orca-pods-net." >&2; return 1; }
  # shellcheck disable=SC2086,SC2046 # lists of ranges and addresses
  printf '%s\n' "$1" | {
    bad=0
    while read -r name addr port; do
      if in_ranges "$addr" $LOCAL_RANGES $(host_addresses) $subnets; then
        echo "PODS_ALLOW: $name:$port is $addr, the host, a local address or the container network, which stays closed." >&2
        bad=1
      fi
    done
    exit "$bad"
  }
}

# Firewall rules take "address port", the container gets one --add-host per name.
allowed_rules() { # "name address port" lines
  printf '%s\n' "$1" | awk 'NF == 3 { print $2, $3 }'
}

allowed_hosts() { # "name address port" lines
  printf '%s\n' "$1" | awk 'NF == 3 && $1 != $2 && !seen[$1]++ { printf "--add-host %s:%s ", $1, $2 }'
}

# What the running firewall has: allow holds the targets for status, doctor and refresh, firewall the
# rules they came from. The rules are written last, so without them a refresh loads everything again.
save_network() { # "name address port" lines, rules
  printf '%s\n' "$1" | grep . >"$STORE/allow.new" || : >"$STORE/allow.new"
  mv "$STORE/allow.new" "$STORE/allow" || return 1
  printf '%s\n' "$2" >"$STORE/firewall.new" && mv "$STORE/firewall.new" "$STORE/firewall"
}

start_network() { # "name address port" lines
  net_up
  check_allowed "$1" || return 1
  rules=$(firewall_rules "$(allowed_rules "$1")") || return 1
  printf '%s\n' "$rules" | load_fw || return 1
  save_network "$1" "$rules"
}

# The lines check_allowed accepts. A refused one gets a warning, the rest keeps working.
accepted_targets() { # "name address port" lines
  while read -r line; do
    [ -n "$line" ] || continue
    if out=$(check_allowed "$line" 2>&1 </dev/null); then echo "$line"; else echo "WARNING: $out" >&2; fi
  done <<LINES
$1
LINES
}

# /etc/hosts on stdin without the given names, then the new entries in front, like --add-host puts them.
# Loopback lines and comments stay as they are, so localhost cannot get lost.
hosts_with() { # "name address port" lines, names to replace
  printf '%s\n' "$1" | awk 'NF == 3 && $1 != $2 && !seen[$1]++ { print $2 "\t" $1 }'
  awk -v names="$2" '
    BEGIN { n = split(names, list, " "); for (i = 1; i <= n; i++) drop[list[i]] = 1 }
    /^[ \t]*(#|$)/ || $1 ~ /^127\./ || $1 == "::1" { print; next }
    { line = $1; kept = hit = 0
      for (i = 2; i <= NF && $i !~ /^#/; i++)
        if (tolower($i) in drop) hit = 1; else { line = line (kept++ ? " " : "\t") $i }
      if (!hit) print; else if (kept) print line }'
}

# The running container sees a write to the file Podman keeps on the host and mounts read-only into it.
# Its folders belong to the host user with mode 700, so the container can neither write there nor plant
# a link. The same inode has to stay, a new file would not show up in the mount.
update_hosts() { # "name address port" lines
  path=$(pod container inspect --format '{{.HostsPath}}' orca-pods-server) || return 1
  case "$path" in
    "$RUNROOT"/*/hosts) ;;
    *) echo "Unexpected path of the hosts file: $path" >&2; return 1 ;;
  esac
  old_hosts=$(pod unshare cat "$path") || return 1
  # Names of the last refresh too, an entry may be gone from PODS_ALLOW.
  names=$({ printf '%s\n' $ALLOW | sed 's/:.*//'; cut -d' ' -f1 "$STORE/allow" 2>/dev/null; } | tr '\n' ' ')
  new_hosts=$(printf '%s\n' "$old_hosts" | hosts_with "$1" "$names") || return 1
  [ "$new_hosts" != "$old_hosts" ] || return 0
  # Read everything first, so the file is empty only for a moment.
  printf '%s\n' "$new_hosts" | pod unshare sh -c 'new=$(cat) && [ -n "$new" ] && printf "%s\n" "$new" >"$1"' sh "$path"
}

# Lines of the first list that are not in the second, as "name:port at address".
targets_only_in() { # "name address port" lines, the same
  printf '%s\n' "$1" | grep -vxF -- "$2" | awk 'NF == 3 { print $1 ":" $3 " at " $2 }'
}

# Brings the firewall and /etc/hosts of the running server in line with PODS_ALLOW and the current
# DNS and addresses of the host. nft replaces the table in one transaction, so there is no moment
# without rules, and a failed load keeps the old ones.
refresh_allow() {
  if ! running; then
    echo "The server is not running, nothing to refresh. The next start resolves PODS_ALLOW."
    return 0
  fi
  # Without them the rules would leave out the drop for the addresses of the host.
  ip -4 -o addr show scope global >/dev/null || { echo "Cannot read the addresses of the host, nothing changed." >&2; return 1; }
  # Port 80 belongs to the mode the container runs in. A changed setting needs a restart.
  case "$(pod container inspect --format '{{.Config.Env}}' orca-pods-server)" in
    *PODS_NESTED=1*) CONTAINERS=1 ;;
    *) CONTAINERS=0 ;;
  esac
  before=$(cat "$STORE/allow" 2>/dev/null || true)
  allowed=$(accepted_targets "$(resolve_allow "$STORE/allow")")
  rules=$(firewall_rules "$(allowed_rules "$allowed")")
  if [ "$allowed" = "$before" ] && [ "$rules" = "$(cat "$STORE/firewall" 2>/dev/null)" ]; then
    echo "PODS_ALLOW: no change."
    return 0
  fi
  # Gone until everything below is done, so an interrupted refresh is repeated by the next one.
  rm -f "$STORE/firewall"
  if ! printf '%s\n' "$rules" | load_fw; then
    echo "The new firewall did not load, the old rules stay." >&2
    return 1
  fi
  if ! update_hosts "$allowed"; then
    echo "The firewall is up to date, but /etc/hosts of the server is not. Run again: $prog refresh" >&2
    return 1
  fi
  save_network "$allowed" "$rules" || return 1
  targets_only_in "$before" "$allowed" | sed 's/^/Closed /'
  targets_only_in "$allowed" "$before" | sed 's/^/Opened /'
  echo "PODS_ALLOW: firewall updated, the server kept running."
}

# DNS of a VPN may be set only after its routes, so a change gets 6 tries over 30 s.
WATCH_TRIES=6
WATCH_PAUSE=5
# Waits for lines on stdin and runs the command after them. cat takes what comes during a pause, so a
# burst counts as one change, and a change between the tries starts them over. One during the command
# waits in the pipe. The first tries need no event, they catch what changed before the start.
watch_events() { # command...
  left=$WATCH_TRIES
  while :; do
    if [ "$left" -eq 0 ]; then
      read -r _ || return 1
      left=$WATCH_TRIES
    fi
    rc=0
    events=$(timeout "$WATCH_PAUSE" cat) || rc=$?
    # cat ends on its own only when ip monitor is gone, systemd then starts the service again.
    [ "$rc" -eq 124 ] || return 1
    [ -z "$events" ] || left=$WATCH_TRIES
    "$@" </dev/null || true
    left=$((left - 1))
  done
}

# Runs in the service. link too: the kernel drops the routes of an interface that goes down without
# an event of their own. Each refresh is a new run of the script, so it reads the current settings.
watch_network() {
  ip -4 monitor link address route | watch_events "$(readlink -f "$0")" refresh
}

require_nested_ids() {
  if ! out=$(nested_ids_files && nested_live_map); then
    printf '%s\n' "$out" >&2
    echo "PODS_CONTAINERS=1 needs the steps above, the server will not start." >&2
    exit 1
  fi
}

# The check and the run use one ID, so a new tag in between changes nothing.
nested_image() {
  SERVER_IMAGE=$(pod image inspect --format '{{.Id}}' orca-pods)
  check_image "$SERVER_IMAGE" || return 1
  seccomp_profile >"$STORE/seccomp-nested.json"
}

# Saved by ID, so the copy carries no name and the pull after it names it.
copy_image() { # store runroot ID file
  podman --root "$1/podman" --runroot "$2" save -o "$4" "$3" >/dev/null 2>&1 \
    && pod load -q -i "$4" >/dev/null 2>&1
}

# Another instance may already hold the image a pull would bring, for example after the weekly
# rebuild. Its layers are copied first, so the pull that follows finds them and downloads only the
# manifest and the configuration: Podman keeps one blob info cache for the user, not one per store.
# The pull still checks the image against the registry and sets its digest. Only the host and its
# Podman touch the stores, no container sees them. Any failure here just means a normal download.
image_from_instance() {
  copy_list=$(timeout 10 podman manifest inspect "$IMAGE" 2>/dev/null) || return 0
  case "$copy_list" in
    *'"manifests"'*) ;;
    *) return 0 ;;
  esac
  copy_own=$(pod image inspect -f '{{.Digest}}' orca-pods 2>/dev/null || true)
  # The own image is current, the pull downloads nothing anyway.
  if [ -n "$copy_own" ]; then
    case "$copy_list" in
      *"\"$copy_own\""*) return 0 ;;
    esac
  fi
  copy_file=$STORE/image-copy.tar
  rm -f "$copy_file"
  installed_instances | while read -r copy_name copy_config; do
    [ "$copy_name" != "$INSTANCE" ] || continue
    copy_store=$(instance_store "$copy_name" "$copy_config")
    [ -d "$copy_store/podman" ] || continue
    # The runroot of that instance, the way lib/common.sh names it, so its own locks apply.
    copy_run=/run/user/$(id -u)/orca-pods-$copy_name
    copy_digest=$(podman --root "$copy_store/podman" --runroot "$copy_run" image inspect -f '{{.Digest}}' orca-pods 2>/dev/null) || continue
    [ -n "$copy_digest" ] || continue
    case "$copy_list" in
      *"\"$copy_digest\""*) ;;
      *) continue ;;
    esac
    copy_id=$(podman --root "$copy_store/podman" --runroot "$copy_run" image inspect -f '{{.Id}}' orca-pods 2>/dev/null) || continue
    if step "Copying the image from instance $copy_name, the pull then downloads only the manifest" \
      copy_image "$copy_store" "$copy_run" "$copy_id" "$copy_file"; then
      rm -f "$copy_file"
      break
    fi
    rm -f "$copy_file"
    echo "WARNING: could not copy the image from instance $copy_name." >&2
  done
  return 0
}

start_server() {
  if running; then echo "The server is already running."; return 0; fi
  check_secrets
  [ "$CONTAINERS" != 1 ] || require_nested_ids
  # After a power cut the store still lists containers that no longer exist.
  teardown >/dev/null 2>&1
  set -e
  trap 'teardown; exit 1' HUP INT TERM
  [ "$PULL" != 1 ] || image_from_instance
  update_image
  pod image exists orca-pods || { echo "Image orca-pods is missing." >&2; teardown; exit 1; }
  state_opts=""
  if [ "$CONTAINERS" = 1 ]; then
    nested_image || { teardown; exit 1; }
    state_opts=,nosuid,nodev
  fi
  grant_secrets
  prepare_dirs "$HOME_DIR" "$STATE_DIR"
  [ "$CONTAINERS" != 1 ] || check_home || { teardown; exit 1; }
  allowed=$(resolve_allow)
  # A failed firewall ends here, before the workload exists.
  if ! start_network "$allowed"; then
    echo "The firewall did not load, the server will not start." >&2
    teardown
    exit 1
  fi
  [ -s "$STORE/machine-id" ] || new_machine_id >"$STORE/machine-id"
  # Nested mode made the copy in check_image already, with the same map.
  start_msg="Starting the server"
  [ "$CONTAINERS" = 1 ] || ! new_image \
    || start_msg="Starting the server, Podman first copies the layers of the new image, about a minute"
  # shellcheck disable=SC2046 # one word per option, names and addresses hold no space
  step "$start_msg" run_container $(allowed_hosts "$allowed") --mount "type=bind,src=$HOME_DIR,dst=/home/dev" \
    --mount "type=bind,src=$STATE_DIR,dst=/state$state_opts" \
    -v "$STORE/machine-id:/etc/machine-id:ro" -v "$STORE/machine-id:/var/lib/dbus/machine-id:ro" \
    -v "$SECRETS:/secrets:ro,noexec,nosuid,nodev"
  image_started
  trap - HUP INT TERM
  [ "$CONTAINERS" != 1 ] || check_proc "$STORE/proc-warning" || { teardown; exit 1; }
  # Before Orca, whose processes take the bundle from the environment. orca-ca names the bad file.
  # An image older than this script has no orca-ca, PODS_PULL=0 or an offline start keep such one.
  if ! pod exec --user dev orca-pods-server sh -c 'command -v orca-ca >/dev/null'; then
    echo "WARNING: the image has no orca-ca, certificate authorities in $SECRETS/ca are not used. Update the image: $prog update" >&2
  elif ! pod exec --user dev orca-pods-server orca-ca; then
    echo "A file in $SECRETS/ca is no certificate, the server will not start." >&2
    teardown
    exit 1
  fi
  pod exec -d --user dev orca-pods-server orca-serve >/dev/null
  [ "$CONTAINERS" != 1 ] || pod exec -d --user dev orca-pods-server orca-containers >/dev/null
  [ "$CONTAINERS" != 1 ] || pod exec -d --user dev orca-pods-server orca-healthchecks >/dev/null
  # Offline start must not fail on this, runtimes for projects are not needed to reach the server.
  # The helpers name what they install, so nothing is printed when all is there.
  # shellcheck disable=SC2086 # list of runtimes
  pod exec --user dev orca-pods-server orca-runtimes $RUNTIMES || echo "WARNING: could not install PODS_RUNTIMES ($RUNTIMES)." >&2
  # Also on servers set up before the skills came from the server itself.
  pod exec --user dev orca-pods-server orca-skills || true
  # shellcheck disable=SC2086 # list of tools
  [ -z "$TOOLS" ] || pod exec --user dev orca-pods-server orca-tools $TOOLS || echo "WARNING: could not install PODS_TOOLS ($TOOLS)." >&2
  # Images an earlier start or update left behind. The store is private, so no other image is touched.
  pod image prune -f >/dev/null 2>&1 || true
  echo "Server running on 127.0.0.1:$PORT."
}

tailscale_state() {
  root_exec tailscale status --json 2>/dev/null \
    | sed -n 's/.*"BackendState": *"\([A-Za-z]*\)".*/\1/p'
}

orca_running() {
  pod exec --user dev orca-pods-server sh -c 'orca-ide status --json 2>/dev/null' \
    | sed -n 's/.*"appVersion": *"\([^"]*\)".*/\1/p'
}

# Empty when GitHub cannot be reached or the image is older than this script.
orca_latest() {
  pod exec --user dev orca-pods-server orca-update --check 2>/dev/null || true
}

# One line on the Orca versions, with the command when a newer one exists.
orca_versions() {
  now=$(orca_running || true)
  latest=$(orca_latest)
  if [ -z "$now" ]; then
    echo "Orca: not ready yet${latest:+, $latest available}."
  elif [ -z "$latest" ]; then
    echo "Orca: $now, the latest version is unknown."
  elif [ "$now" = "$latest" ]; then
    echo "Orca: $now, the latest version."
  else
    echo "Orca: $now, $latest available. Switch with: $prog orca-update"
  fi
}

# Where this instance keeps its settings, data and secrets, also when a default applies.
status_files() {
  echo "Files"
  if [ -f "$CONFIG" ]; then status_row Settings "$CONFIG"; else status_row Settings "$CONFIG, missing"; fi
  if [ -n "${PODS_STORE:-}" ]; then status_row Data "$STORE"; else status_row Data "$STORE, the default"; fi
  if [ -n "$SECRETS" ]; then
    status_row Secrets "$SECRETS$(secrets_summary)"
  else
    status_row Secrets "none, PODS_SECRETS_DIR is not set, the server will not start"
  fi
}

# The address the running firewall has for a target, empty when it is blocked.
allowed_now() { # target
  awk -v n="${1%:*}" -v p="${1##*:}" '$1 == n && $3 == p { print $2; exit }' "$STORE/allow" 2>/dev/null || true
}

# Targets the running firewall still has although PODS_ALLOW no longer lists them.
removed_targets() {
  awk -v list="$ALLOW" 'BEGIN { n = split(list, t, " "); for (i = 1; i <= n; i++) keep[t[i]] = 1 }
    NF == 3 && !(($1 ":" $3) in keep) { print $1 ":" $3 }' "$STORE/allow" 2>/dev/null || true
}

# The extra ports and the targets of PODS_ALLOW as the running firewall has them.
status_network() {
  [ -n "$ALLOW$PUBLISH$(removed_targets)" ] || return 0
  echo
  echo "Network"
  [ -z "$PUBLISH" ] || status_row Published "$(printf '127.0.0.1:%s\n' $PUBLISH | paste -sd, - | sed 's/,/, /g')"
  for target in $ALLOW; do
    open=$(allowed_now "$target")
    if [ -n "$open" ]; then
      status_row Allowed "$target at $open"
    else
      status_row Blocked "$target, did not resolve or was refused: $prog refresh"
    fi
  done
  removed_targets | while read -r target; do
    status_row Allowed "$target, no longer in PODS_ALLOW, close it: $prog refresh"
  done
}

# The start grants dev read access with ACLs, and the default ACL covers files added later. A file
# made with mode 600 (install -m 600, cp of such a file) or a chmod after the start lowers the ACL
# mask, so dev cannot read it until the next start grants access again. Only a running server counts.
secrets_access_doctor() {
  [ -n "$SECRETS" ] && [ -d "$SECRETS" ] || return 0
  instance_running || return 0
  uid=$(dev_host_uid 2>/dev/null) || return 0
  find "$SECRETS" \( -type f -o -type d \) -print | while IFS= read -r path; do
    rights=$(getfacl -p "$path" 2>/dev/null | awk -v u="user:$uid:" 'index($1, u) == 1 {
      n = split($0, f, "#effective:"); print (n > 1 ? f[2] : substr($1, length(u) + 1)); exit }')
    if [ -d "$path" ]; then want='^r.x'; else want='^r'; fi
    printf '%s\n' "$rights" | grep -q "$want" \
      || echo "WARNING: the server cannot read $path, a chmod or mode 600 removed its access. Grant it again: $prog restart"
  done
}

# Compares the running firewall with a fresh lookup. The service does the same after a network change,
# but new DNS records or settings alone give it no reason to look.
allow_doctor() {
  running_now=""
  ! instance_running || running_now=1
  if [ -n "$running_now" ]; then
    removed_targets | while read -r target; do
      echo "WARNING: PODS_ALLOW no longer lists $target, the firewall still has it. Run: $prog refresh"
    done
  fi
  [ -n "$ALLOW" ] || return 0
  fresh=$(resolve_allow "$STORE/allow" 2>/dev/null)
  for target in $ALLOW; do
    now=$(printf '%s\n' "$fresh" | awk -v n="${target%:*}" -v p="${target##*:}" '$1 == n && $3 == p { print $2; exit }')
    open=""
    [ -z "$running_now" ] || open=$(allowed_now "$target")
    if [ -z "$now" ] && [ -n "$open" ]; then
      echo "WARNING: PODS_ALLOW: ${target%:*} no longer resolves on this host, the firewall still has $open for $target. Run: $prog refresh"
    elif [ -z "$now" ]; then
      echo "WARNING: PODS_ALLOW: ${target%:*} does not resolve on this host, $target stays blocked."
    elif [ -n "$running_now" ] && [ "$now" != "$open" ]; then
      if out=$(check_allowed "${target%:*} $now ${target##*:}" 2>&1); then
        echo "WARNING: PODS_ALLOW: $target is now $now, the firewall has ${open:-no address for it}. Run: $prog refresh"
      else
        echo "WARNING: $out"
      fi
    else
      echo "OK    PODS_ALLOW: $target at $now"
    fi
  done
  if [ -n "$running_now" ] && main_unit_active && ! systemctl --user -q is-active "$WATCH_UNIT" 2>/dev/null; then
    echo "WARNING: $WATCH_UNIT is not running, PODS_ALLOW does not follow network changes. Run: $prog refresh"
  fi
}

secrets_help() {
  cat <<HELP
The server reads secrets from $SECRETS, one value per file:
  github/<owner>.token  a GitHub token per user or organization
  git/<host>.token      a token per other git host, such as GitLab
  env/<NAME>            a value for the variable NAME in every shell
  ca/<name>.pem         a certificate authority of internal services
See "The secrets folder" in the README.
HELP
}

# How many secrets of each kind the folder holds, names and values stay out. Empty when the folder
# cannot be read.
secrets_summary() {
  [ -d "$SECRETS" ] && [ -r "$SECRETS" ] || return 0
  echo " (github $(count_files "$SECRETS"/github/*.token), git $(count_files "$SECRETS"/git/*.token)," \
    "env $(count_files "$SECRETS"/env/*), ca $(count_files "$SECRETS"/ca/*.pem "$SECRETS"/ca/*.crt))"
}

# A pattern without a match stays as it is, so only existing files count.
count_files() { # file...
  n=0
  for file in "$@"; do
    [ ! -f "$file" ] || n=$((n + 1))
  done
  echo "$n"
}

status_row() { # label text
  printf '  %-9s %s\n' "$1" "$2"
}

# Most used first: whether it runs, then whether anything is newer, the devices, the files last.
# The heading of the updates says in one line whether there is something to do.
show_status() {
  if ! running; then
    echo "The server is not running."
    echo
    status_files
    return 1
  fi
  echo "Server running on 127.0.0.1:$PORT, Tailscale: $(tailscale_state || true)."
  proc_warning
  git_identity_check
  newer="" unknown=""

  now=$(orca_running || true)
  latest=$(orca_latest)
  if [ -z "$now" ]; then
    orca_line="not ready yet${latest:+, $latest is the latest}"
  elif [ -z "$latest" ]; then
    orca_line="$now, the latest version is unknown"; unknown="$unknown, Orca"
  elif [ "$now" = "$latest" ]; then
    orca_line="$now, up to date"
  else
    orca_line="$now, $latest available: $prog orca-update"; newer="$newer, Orca"
  fi

  # The running server may still use an older image than the one update pulled.
  image=$(image_state)
  image_used=$(pod inspect -f '{{.Image}}' orca-pods-server 2>/dev/null || true)
  image_now=$(image_version "$image_used")
  if [ "$image" != newer ] && [ -n "$image_used" ] && [ "$image_used" != "$(pod image inspect -f '{{.Id}}' orca-pods 2>/dev/null)" ]; then
    image=pulled
  fi
  case "$image" in
    current) image_line="up to date" ;;
    pulled) image_line="a newer one is pulled ($(image_version)): $prog restart"; newer="$newer, image" ;;
    newer) image_line="a newer one is available, it may carry security updates: $prog update"; newer="$newer, image" ;;
    *) image_line="could not check for a newer one: ${image#unknown }"; unknown="$unknown, image" ;;
  esac
  image_line="${image_now:+$image_now, }$image_line"

  release=$(latest_release || true)
  if [ "$VERSION" = dev ]; then
    script_line="built from a checkout${release:+, the latest release is $release}"
  elif [ -z "$release" ]; then
    script_line="$VERSION, the latest release is unknown"; unknown="$unknown, script"
  elif [ "$release" = "$VERSION" ]; then
    script_line="$VERSION, up to date"
  else
    script_line="$VERSION, $release available: $prog self-update"; newer="$newer, script"
  fi

  echo
  if [ -n "$newer" ]; then
    echo "Updates available: ${newer#, }"
  elif [ -n "$unknown" ]; then
    echo "Updates: none found, could not check: ${unknown#, }"
  else
    echo "Updates: everything up to date"
  fi
  status_row Orca "$orca_line"
  status_row Image "$image_line"
  status_row Script "$script_line"
  status_network

  echo
  echo "Devices"
  if devices=$(pod exec --user dev orca-pods-server orca-devices 2>/dev/null); then
    printf '%s\n' "$devices" | sed 's/^/  /'
  else
    echo "  unknown, the image is older than this script"
  fi
  echo
  status_files
}

unpair() {
  require_running
  [ -n "${1:-}" ] || { echo "Usage: $prog unpair <device id from $prog status>" >&2; exit 1; }
  pod exec --user dev orca-pods-server orca-devices remove "$1"
}

rename_device() {
  require_running
  [ -n "${2:-}" ] || { echo "Usage: $prog rename-device <device id from $prog status> <name>" >&2; exit 1; }
  pod exec --user dev orca-pods-server orca-devices rename "$1" "$2"
}

server_shell() { # [-- command]
  require_running
  [ "${1:-}" != -- ] || shift
  tty=-i
  [ ! -t 0 ] || [ ! -t 1 ] || tty=-it
  [ "$#" -gt 0 ] || set -- bash -l
  pod exec "$tty" --user dev --workdir /home/dev orca-pods-server "$@"
}

put_usage() {
  echo "Usage: $prog put [--exclude PATTERN]... SOURCE [FOLDER in the server, default: projects]" >&2
  exit 1
}

# Run in the server as dev, from /home/dev: $1 is the target folder, $2 the copied name.
PUT_CHECK='if [ -e "$1/$2" ] || [ -L "$1/$2" ]; then exit 3; fi'
PUT_EXTRACT='mkdir -p -- "$1" && exec tar x -C "$1"'

# Copies a file or folder of the host into the server. tar unpacks it there as dev, so dev
# owns everything and the host never writes into the home of the container, where a symlink
# planted by the container could lead its writes elsewhere.
put_files() { # [--exclude PATTERN]... SOURCE [FOLDER]
  source=""; target=""
  # The excludes stay in "$@" as tar options, the paths go to variables.
  left=$#
  while [ "$left" -gt 0 ]; do
    arg=$1; shift; left=$((left - 1))
    case "$arg" in
      --exclude=?*) set -- "$@" "$arg" ;;
      --exclude)
        [ "$left" -gt 0 ] && [ -n "$1" ] || put_usage
        set -- "$@" "--exclude=$1"; shift; left=$((left - 1)) ;;
      -*) put_usage ;;
      *)
        if [ -z "$source" ]; then source=$arg
        elif [ -z "$target" ]; then target=$arg
        else put_usage
        fi ;;
    esac
  done
  [ -n "$source" ] || put_usage
  [ -n "$target" ] || target=projects
  if [ ! -e "$source" ]; then
    echo "$source does not exist." >&2
    exit 1
  fi
  # The absolute path gives a real name to ".", "..", "dir/" and symlinks.
  src=$(readlink -f -- "$source")
  name=${src##*/}
  if [ -z "$name" ]; then
    echo "Copy a file or a folder, not /." >&2
    exit 1
  fi
  case "$target" in
    /*) shown="$target/$name" ;;
    *) shown="/home/dev/$target/$name" ;;
  esac
  require_running
  rc=0
  pod exec --user dev --workdir /home/dev orca-pods-server sh -c "$PUT_CHECK" sh "$target" "$name" || rc=$?
  if [ "$rc" -eq 3 ]; then
    echo "$shown is already in the server, nothing copied. Pick another folder or remove it: $prog shell" >&2
    exit 1
  elif [ "$rc" -ne 0 ]; then
    echo "Could not check $shown in the server." >&2
    exit 1
  fi
  # POSIX sh has no pipefail, so the exit code of tar on the host goes through a file.
  status=$(mktemp)
  rc=0
  { tar_rc=0; tar c -C "${src%/*}/" "$@" -- "$name" || tar_rc=$?; echo "$tar_rc" >"$status"; } \
    | pod exec -i --user dev --workdir /home/dev orca-pods-server sh -c "$PUT_EXTRACT" sh "$target" || rc=$?
  tar_rc=$(cat "$status")
  rm -f "$status"
  if [ "$tar_rc" != 0 ]; then
    echo "Could not read all of $src, $shown may be incomplete." >&2
    exit 1
  fi
  if [ "$rc" -ne 0 ]; then
    echo "Could not write $shown in the server, it may be incomplete." >&2
    exit 1
  fi
  echo "Copied $src to $shown."
}

orca_update() {
  require_running
  case "${1:-}" in
    *[!0-9.]*|.*|*.|*..*) echo "Usage: $prog orca-update [version such as 1.4.255]" >&2; exit 1 ;;
  esac
  echo "Installing Orca ${1:-latest}, terminals keep running..."
  orca_install "${1:-}"
}

# Versions become folder names in the cache and URLs, so only digits and single dots.
orca_version_ok() { # version
  case "$1" in
    ""|*[!0-9.]*|.*|*.|*..*) return 1 ;;
  esac
}

# Sets ORCA_VERSION and ORCA_SUM, the SHA-512 in base64, from the release description on GitHub.
orca_describe() { # [version]
  if [ -n "$1" ]; then
    orca_url=$ORCA_RELEASES/download/v$1/latest-linux.yml
  else
    orca_url=$ORCA_RELEASES/latest/download/latest-linux.yml
  fi
  orca_yml=$(curl -fsSL --retry 3 "$orca_url") || { echo "Cannot read the Orca release description from GitHub." >&2; return 1; }
  ORCA_VERSION=$(printf '%s\n' "$orca_yml" | awk '/^version:/{print $2; exit}')
  ORCA_SUM=$(printf '%s\n' "$orca_yml" | awk '/^sha512:/{print $2; exit}')
  if ! orca_version_ok "$ORCA_VERSION"; then
    echo "Unexpected version in the Orca release description." >&2
    return 1
  fi
  case "$ORCA_SUM" in
    ""|*[!A-Za-z0-9+/=]*) echo "Unexpected SHA-512 in the Orca release description." >&2; return 1 ;;
  esac
}

orca_sum_ok() { # file, SHA-512 in base64
  orca_expected=$(printf '%s' "$2" | base64 -d | od -An -v -tx1 | tr -d ' \n') || return 1
  [ -n "$orca_expected" ] && [ "$(sha512sum "$1" | cut -d ' ' -f 1)" = "$orca_expected" ]
}

# Sets ORCA_FILE to a checked AppImage in the cache, downloads it only when it is missing or broken.
# The host only downloads and hashes it, it never runs it.
orca_cached() { # [version]
  orca_describe "$1" || return 1
  orca_dir=$ORCA_CACHE/$ORCA_VERSION
  ORCA_FILE=$orca_dir/orca-linux.AppImage
  if [ -f "$ORCA_FILE" ] && orca_sum_ok "$ORCA_FILE" "$ORCA_SUM"; then
    echo "Orca $ORCA_VERSION from the cache in $ORCA_CACHE."
  else
    mkdir -p "$orca_dir" || return 1
    orca_part=$(mktemp "$orca_dir/.part.XXXXXX") || return 1
    if ! curl -fL --retry 3 -o "$orca_part" "$ORCA_RELEASES/download/v$ORCA_VERSION/orca-linux.AppImage" \
      || ! orca_sum_ok "$orca_part" "$ORCA_SUM"; then
      rm -f "$orca_part"
      rmdir "$orca_dir" 2>/dev/null || true
      echo "Could not download Orca $ORCA_VERSION, or its SHA-512 does not match." >&2
      return 1
    fi
    mv "$orca_part" "$ORCA_FILE" || { rm -f "$orca_part"; return 1; }
  fi
  # A version that is not pruned costs only disk space, the install goes on.
  orca_cache_keep "$ORCA_VERSION" || echo "WARNING: could not remove old Orca versions from $ORCA_CACHE." >&2
}

# The two versions installed last stay, like the current and the previous one in each instance.
orca_cache_keep() { # version
  orca_recent=$ORCA_CACHE/recent
  { echo "$1"; grep -Fvx "$1" "$orca_recent" 2>/dev/null | head -n 1; } >"$orca_recent.new"
  mv "$orca_recent.new" "$orca_recent"
  for orca_old in "$ORCA_CACHE"/[0-9]*; do
    [ -d "$orca_old" ] || continue
    grep -Fqx "${orca_old##*/}" "$orca_recent" || rm -rf "$orca_old"
  done
}

# The host downloads a release once for all instances and sends it on stdin. The container checks it
# again against the description it reads from GitHub itself and extracts it. Data only goes in: the
# host never runs the AppImage and takes no version or path from the container.
orca_install() { # version or "", more orca-update options
  orca_want=$1
  shift
  # DEPRECATED(orca-stdin): an image before v0.5.0 cannot take the file, see DEPRECATED.md.
  if [ "$(pod exec --user dev orca-pods-server orca-update --features 2>/dev/null)" != stdin ]; then
    echo "WARNING: the server runs an image older than this script and downloads Orca itself. Update the image and restart: $prog update, then $prog restart" >&2
    pod exec --user dev orca-pods-server orca-update "$@" ${orca_want:+"$orca_want"}
    return
  fi
  if ! orca_cached "$orca_want"; then
    echo "WARNING: Orca could not go through the cache in $ORCA_CACHE, the server downloads it itself." >&2
    pod exec --user dev orca-pods-server orca-update "$@" ${orca_want:+"$orca_want"}
    return
  fi
  pod exec -i --user dev orca-pods-server orca-update "$@" --stdin "$ORCA_VERSION" <"$ORCA_FILE"
}

restart_server() {
  ! running || teardown
  start_server
}

tailscale_login() {
  require_running
  root_exec tailscale up "--hostname=orca-pods-$INSTANCE" \
    --advertise-tags=tag:orca-server --accept-dns=false && return
  echo "If Tailscale reports that the device already exists, log out first: $prog logout" >&2
  exit 1
}

tailscale_logout() {
  require_running
  root_exec tailscale logout || { echo "Tailscale logout failed." >&2; exit 1; }
  echo "Logged out of Tailscale. Log in again, also with another account: $prog login"
  echo "The old device may stay listed in the Tailscale admin console, remove it there."
  echo "Remote clients and phones lose the connection until the next login, a local Orca on 127.0.0.1 keeps working. Projects and pairings stay."
}

pairing() {
  require_running
  # start alone installs no Orca, install and orca-update do. orca-pair would wait for it in silence.
  if ! pod exec --user dev orca-pods-server test -x /home/dev/.local/share/orca-server/current/AppRun; then
    echo "Orca is not installed in the server yet. Install it: $prog orca-update" >&2
    exit 1
  fi
  ip=$(root_exec tailscale ip -4 2>/dev/null || true)
  mobile=""
  [ "${1:-}" != --mobile ] || mobile=--mobile
  set -- "ws://127.0.0.1:$PORT"
  [ -z "$ip" ] || set -- "$@" "ws://$ip:6768"
  pod exec --user dev orca-pods-server orca-pair $mobile "$@"
  echo "Local Orca warns that the 127.0.0.1 link points back to this device. Turn on its SSH tunnel option: the port is forwarded into the container." >&2
}

# Everything that needs no downtime, then the steps left in the order they should run.
update_all() {
  old=""
  ! running || old=$(pod inspect -f '{{.Image}}' orca-pods-server)
  image_from_instance
  PULL=1 update_image
  if [ -z "$old" ]; then
    echo "The server is not running, the image is used at the next start: $prog start"
    return 0
  fi
  # Helpers of an older image do not know the current options, so they run only from the new one.
  if [ "$old" != "$(pod image inspect -f '{{.Id}}' orca-pods)" ]; then
    echo "New image ready, the restart installs the rest."
    orca_versions
    echo "Next: $prog restart, then $prog orca-update when a newer Orca is available."
    return 0
  fi
  echo "The image is up to date."
  [ -z "$RUNTIMES" ] || echo "Updating $RUNTIMES..."
  # shellcheck disable=SC2086 # list of runtimes
  pod exec --user dev orca-pods-server orca-runtimes --update $RUNTIMES
  [ -z "$TOOLS" ] || echo "Updating $TOOLS..."
  # shellcheck disable=SC2086 # list of tools
  [ -z "$TOOLS" ] || pod exec --user dev orca-pods-server orca-tools --update $TOOLS
  orca_versions
}

# Git settings of the host are copied at install into ~/.gitconfig of dev, the global level, which
# beats the system file of the image. So some never go in: they would replace the credential helper,
# the HTTPS rewrite or the unsigned commits of the server, or carry paths, programs or tokens of the host.
git_skipped() { # key as git config --list prints it, section and name in lowercase
  case "$1" in
    credential.*|include.*|includeif.*|url.*|http.*|gpg.*|sendemail.*) return 0 ;;
    commit.gpgsign|tag.gpgsign|user.signingkey|core.sshcommand|core.hookspath) return 0 ;;
  esac
  return 1
}

# Keys of the global git config of the host, each once. --global follows no include.
git_host_keys() {
  git config --global --name-only --list 2>/dev/null | awk '!seen[$0]++'
}

# The values of one key on the host, each ending in NUL, so a value may hold a newline. A key without
# "=" means true and an empty value false, so a key with an empty value goes as git reads it, if it is
# a boolean.
git_values() { # key
  if git config --global --get-all -z "$1" | tr '\0' '\036' | awk -v RS='\036' '$0 == "" { e = 1 } END { exit !e }' \
    && bools=$(git config --global --type=bool --get-all "$1" 2>/dev/null); then
    printf '%s\n' "$bools" | tr '\n' '\0'
  else
    git config --global --get-all -z "$1"
  fi
}

git_show() { # key
  git config --global --get-all -z "$1" | tr '\0' '\036' \
    | awk -v RS='\036' -v name="${1##*.}" '{ gsub(/\n/, "\\n"); print "  " name " = " $0 }'
}

git_header() { # section as in a key: name or name.subsection
  case "$1" in
    *.*) printf '[%s "%s"]\n' "${1%%.*}" "${1#*.}" ;;
    *) printf '[%s]\n' "$1" ;;
  esac
}

# Section by section, answers on stdin. Only collects the confirmed keys into the file, so quitting
# leaves nothing half written in the server.
git_offer() { # file for the confirmed keys
  : >"$1"
  keys=$(git_host_keys)
  if [ -z "$keys" ]; then
    echo "No git settings on this host to copy."
    return 0
  fi
  skipped="" sections=""
  while IFS= read -r k <&3; do
    if git_skipped "$k"; then
      skipped="$skipped  $k
"
    else
      sections="$sections${k%.*}
"
    fi
  done 3<<KEYS
$keys
KEYS
  if [ -n "$skipped" ]; then
    echo "Never copied, they would break git in the server or carry paths and tokens of the host:"
    printf '%s' "$skipped"
  fi
  sections=$(printf '%s' "$sections" | awk '!seen[$0]++')
  while IFS= read -r s <&3; do
    [ -n "$s" ] || continue
    echo
    git_header "$s"
    section_keys=$(printf '%s\n' "$keys" | while IFS= read -r k; do
      if [ "${k%.*}" = "$s" ] && ! git_skipped "$k"; then printf '%s\n' "$k"; fi
    done)
    printf '%s\n' "$section_keys" | while IFS= read -r k; do git_show "$k"; done
    while :; do
      printf 'Copy this section? [y]es, [n]o, [q]uit and write: '
      read -r answer || answer=q
      case "$answer" in
        y|Y) printf '%s\n' "$section_keys" >>"$1"; break ;;
        n|N) break ;;
        q|Q) echo; return 0 ;;
      esac
    done
  done 3<<SECTIONS
$sections
SECTIONS
}

# Runs in the server: replaces the values of one key in the git config of dev with the values on
# stdin, each ending in NUL. Exit code 5 of --unset-all means the key was not there.
GIT_PUT='rc=0; git config --global --unset-all "$1" || rc=$?
[ "$rc" -eq 0 ] || [ "$rc" -eq 5 ] || exit 1
while IFS= read -r -d "" v; do git config --global --add "$1" "$v" || exit 1; done'

server_git_put() { # key, values on stdin
  pod exec -i --user dev orca-pods-server bash -c "$GIT_PUT" bash "$1"
}

# What dev wrote may hold escape sequences for the terminal of the host, so control characters go.
printable() {
  tr -d '\000-\011\013-\037\177'
}

server_git_get() { # key
  pod exec --user dev orca-pods-server git config --global --get "$1" 2>/dev/null | printable
}

server_git_sections() {
  pod exec --user dev orca-pods-server git config --global --name-only --list 2>/dev/null \
    | sed 's/\.[^.]*$//' | awk '!seen[$0]++' | printable | paste -sd' ' -
}

git_write() { # file with the confirmed keys
  n=0
  while IFS= read -r k <&3; do
    [ -n "$k" ] || continue
    git_values "$k" | server_git_put "$k" || { echo "Could not copy $k into the server." >&2; return 1; }
    n=$((n + 1))
  done 3<"$1"
  echo "Copied $n git settings into the server."
}

git_ask() { # key prompt
  printf '%s' "$2"
  read -r value || value=""
  if [ -z "$value" ]; then
    echo "WARNING: no $1, commits in the server fail until it is set: $prog install" >&2
    return 0
  fi
  printf '%s\0' "$value" | server_git_put "$1"
}

git_identity_check() {
  [ -z "$(server_git_get user.name)" ] || [ -z "$(server_git_get user.email)" ] || return 0
  echo "WARNING: git in the server has no user.name or user.email, commits fail. Set them up: $prog install" >&2
}

# At install, with the server running: copies git settings of the host into the server, or keeps
# the ones it has. Asks only on a terminal.
git_setup() {
  name=$(server_git_get user.name)
  email=$(server_git_get user.email)
  if [ -n "$name" ] && [ -n "$email" ]; then
    echo "Git in the server: $name <$email>, sections: $(server_git_sections)"
    [ -t 0 ] || return 0
    printf 'Reconfigure git in the server? [y/N] '
    read -r answer || answer=""
    case "$answer" in y|Y) ;; *) return 0 ;; esac
  elif [ ! -t 0 ]; then
    git_identity_check
    return 0
  fi
  list=$(mktemp)
  git_offer "$list"
  if ! git_write "$list"; then rm -f "$list"; return 1; fi
  rm -f "$list"
  [ -n "$(server_git_get user.name)" ] || git_ask user.name 'Git user.name in the server: '
  [ -n "$(server_git_get user.email)" ] || git_ask user.email 'Git user.email in the server: '
}

write_unit() {
  mkdir -p "$(dirname "$UNIT")"
  self=$(readlink -f "$0")
  cat >"$UNIT" <<UNITFILE
[Unit]
Description=orca-pods server (instance $INSTANCE)
# Wants, not Requires: a failed pull, for example offline at boot, still lets the server start.
Wants=network-online.target $PULL_UNIT
After=network-online.target $PULL_UNIT

[Service]
Type=oneshot
RemainAfterExit=yes
Environment=PODS_CONFIG=$CONFIG
Environment=PODS_INSTANCE=$INSTANCE
ExecStart=$self start
ExecStop=$self stop
TimeoutStartSec=900
# Podman moves the containers into their own scopes, only leftovers of the scripts stay here.
KillMode=mixed

[Install]
WantedBy=default.target
UNITFILE
  pull_unit_file >"$UNIT_DIR/$PULL_UNIT"
}

# Not enabled on its own: the units of the instances pull it in. RemainAfterExit keeps it from running
# again for every later start of an instance, which pulls its own image anyway.
pull_unit_file() {
  cat <<UNITFILE
[Unit]
Description=orca-pods image pull for all instances, before they start
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$(readlink -f "$0") pull-all
TimeoutStartSec=900
UNITFILE
}

# At boot the instances would all pull a new image at the same time. This runs first and goes through
# them one after the other, so the first one downloads the image and the others copy it, see
# image_from_instance. Instances that do not start at boot or keep their image are skipped.
pull_all() {
  pull_rows=$(installed_instances)
  pull_failed=0
  while read -r pull_name pull_config; do
    [ -n "$pull_name" ] || continue
    echo "=== $pull_name"
    if ! systemctl --user -q is-enabled "orca-pods-$pull_name.service" 2>/dev/null; then
      echo "Does not start at boot, skipped."
    elif ! for_instance "$pull_name" "$pull_config" pull_instance </dev/null; then
      echo "WARNING: could not pull the image of instance $pull_name, it starts with the last one." >&2
      pull_failed=$((pull_failed + 1))
    fi
  done <<ROWS
$pull_rows
ROWS
  [ "$pull_failed" -eq 0 ]
}

pull_instance() {
  [ "$PULL" = 1 ] || { echo "PODS_PULL=0, skipped."; return 0; }
  prepare_store
  image_from_instance
  update_image
}

# Units of every installed instance as this script writes them, after a self-update for example.
# Running servers keep running, the new units count from their next start.
write_units() {
  units_rows=$(installed_instances)
  [ -n "$units_rows" ] || return 0
  while read -r units_name units_config; do
    [ -n "$units_name" ] || continue
    for_instance "$units_name" "$units_config" write_unit </dev/null \
      || echo "WARNING: could not write the unit of instance $units_name." >&2
  done <<ROWS
$units_rows
ROWS
  systemctl --user daemon-reload
  echo "Units written for: $(printf '%s\n' "$units_rows" | cut -d' ' -f1 | paste -sd, - | sed 's/,/, /g')."
}

# Also while its ExecStart runs, which is when start sets up the service below.
main_unit_active() {
  [ -f "$UNIT" ] || return 1
  case "$(systemctl --user is-active "orca-pods-$INSTANCE.service" 2>/dev/null || true)" in
    active|activating) return 0 ;;
    *) return 1 ;;
  esac
}

# Bound to the unit of the server: it starts and stops with it and never starts it through a refresh.
watch_unit_file() {
  cat <<UNITFILE
[Unit]
Description=orca-pods refresh of PODS_ALLOW after network changes (instance $INSTANCE)
BindsTo=orca-pods-$INSTANCE.service
After=orca-pods-$INSTANCE.service

[Service]
Environment=PODS_CONFIG=$CONFIG
Environment=PODS_INSTANCE=$INSTANCE
ExecStart=$(readlink -f "$0") watch
Restart=always
RestartSec=10

[Install]
WantedBy=orca-pods-$INSTANCE.service
UNITFILE
}

# After install, start and refresh, so it follows PODS_ALLOW added or removed later and a new script.
# Only an installed instance has it. Nothing here waits for systemd: start runs inside the unit this
# one waits for, and a refresh runs inside the very service it may replace.
setup_watch() {
  [ -f "$UNIT" ] || return 0
  if [ -z "$ALLOW" ]; then remove_watch; return 0; fi
  main_unit_active || return 0
  if [ "$(watch_unit_file)" = "$(cat "$UNIT_DIR/$WATCH_UNIT" 2>/dev/null)" ]; then
    systemctl --user start --no-block "$WATCH_UNIT" || watch_failed
    return 0
  fi
  { watch_unit_file >"$UNIT_DIR/$WATCH_UNIT" \
    && systemctl --user daemon-reload \
    && systemctl --user -q enable "$WATCH_UNIT" \
    && systemctl --user restart --no-block "$WATCH_UNIT"; } || watch_failed
}

watch_failed() {
  echo "WARNING: could not start $WATCH_UNIT, PODS_ALLOW does not follow network changes. After one run: $prog refresh" >&2
}

remove_watch() {
  [ -f "$UNIT_DIR/$WATCH_UNIT" ] || return 0
  systemctl --user -q disable "$WATCH_UNIT" 2>/dev/null || true
  rm -f "$UNIT_DIR/$WATCH_UNIT"
  systemctl --user daemon-reload 2>/dev/null || true
  systemctl --user stop --no-block "$WATCH_UNIT" 2>/dev/null || true
}

# The services keep the old script in memory until they start again. A stopped one stays stopped.
restart_watches() {
  installed_instances | while read -r name config; do
    systemctl --user try-restart "$(watch_unit "$name")" 2>/dev/null || true
  done
}

install_server() {
  server_doctor || exit 1
  if [ ! -f "$CONFIG" ]; then
    mkdir -p "$(dirname "$CONFIG")"
    printf 'PODS_SECRETS_DIR="%s"\n' "$DEFAULT_SECRETS" >"$CONFIG"
    echo "Created $CONFIG."
    SECRETS=$DEFAULT_SECRETS
  fi
  [ -d "$SECRETS" ] || { mkdir -p "$SECRETS"; chmod 700 "$SECRETS"; }
  check_secrets || exit 1
  # Empty folders for each kind of secret, so the folder shows where each goes. See the README.
  created=""
  for kind in github git env ca; do
    [ ! -e "$SECRETS/$kind" ] || continue
    mkdir "$SECRETS/$kind"
    created=1
  done
  [ -z "$created" ] || secrets_help
  write_unit
  systemctl --user daemon-reload
  systemctl --user enable "orca-pods-$INSTANCE.service"
  # Started by systemd, so it knows the server runs and stops it at shutdown.
  systemctl --user start "orca-pods-$INSTANCE.service"
  # The start did it already, unless the server was running.
  setup_watch
  orca_install "" --no-restart
  # The server runs without git settings too, so the rest of the install still happens.
  git_setup || echo "WARNING: the git settings were not copied completely. Run again: $prog install" >&2
  if ! loginctl enable-linger "$(id -un)" 2>/dev/null; then
    echo "Start at boot needs sudo here. Run: sudo loginctl enable-linger $(id -un)"
  fi
  install_next
}

# The steps left after install. A repeated install on a server in use needs none of them.
# An image without orca-devices counts as unpaired, so the hint errs towards pairing.
install_next() {
  next=""
  [ "$(tailscale_state || true)" = Running ] || next="$prog login"
  devices=$(pod exec --user dev orca-pods-server orca-devices 2>/dev/null || true)
  case "$devices" in
    ""|"No paired devices.") next="${next:+$next and }$prog pair" ;;
  esac
  if [ -n "$next" ]; then echo "Done. Next: $next"; else echo "Done."; fi
}

uninstall_server() {
  # First and waiting for it, a refresh on its way would write the unit again.
  systemctl --user stop "$WATCH_UNIT" 2>/dev/null || true
  remove_watch
  systemctl --user disable --now "orca-pods-$INSTANCE.service" 2>/dev/null || true
  rm -f "$UNIT"
  # The last instance takes the pull service along.
  if [ -z "$(installed_instances)" ]; then
    systemctl --user stop "$PULL_UNIT" 2>/dev/null || true
    rm -f "$UNIT_DIR/$PULL_UNIT"
  fi
  systemctl --user daemon-reload 2>/dev/null || true
  locked teardown
  # Every instance has its own image store, so this removes no image another instance uses.
  pod rmi -af >/dev/null 2>&1 || echo "WARNING: could not remove the image, it stays in $STORE/podman." >&2
  echo "Service and image removed."
  kept_after_uninstall
}

# What uninstall keeps, so the instance can come back, and how to delete it when it should go.
# Secrets that another instance uses stay out of the commands.
kept_after_uninstall() {
  [ -f "$CONFIG" ] || [ -d "$STORE" ] || [ -d "$SECRETS" ] || return 0
  echo "Kept for a new install. Delete by hand if instance $INSTANCE should go:"
  [ ! -f "$CONFIG" ] || echo "  settings  rm \"$CONFIG\""
  [ ! -d "$STORE" ] || echo "  data      podman unshare rm -rf \"$STORE\""
  [ -n "$SECRETS" ] && [ -d "$SECRETS" ] || return 0
  real=$(readlink -m "$SECRETS")
  users=$(installed_instances | while read -r name config; do
    other=$(instance_secrets "$config")
    [ -z "$other" ] || [ "$(readlink -m "$other")" != "$real" ] || printf '%s\n' "$name"
  done | paste -sd, - | sed 's/,/, /g')
  if [ -n "$users" ]; then
    echo "  secrets   $SECRETS is used by $users too, keep it."
  else
    echo "  secrets   rm -rf \"$SECRETS\""
  fi
}

FAILS=0
report() { # ok? name
  if [ "$1" = 0 ]; then echo "OK    $2"; else echo "FAIL  $2"; FAILS=$((FAILS + 1)); fi
}

check() { # name expected(pass|block) curl-args...
  name=$1; want=$2; shift 2
  if root_exec curl -ksS -o /dev/null -m 6 "$@" 2>/dev/null; then got=pass; else got=block; fi
  # Not "report $?": under set -e a failed test would end the run before its FAIL line.
  if [ "$got" = "$want" ]; then report 0 "$name ($got)"; else report 1 "$name ($got)"; fi
}

inside() { # name shell-code that must succeed
  name=$1; shift
  if pod exec --user dev orca-pods-server sh -c "$1" >/dev/null 2>&1; then report 0 "$name"; else report 1 "$name"; fi
}

# Shell code as dev, as container root, or as root of a privileged nested container (nested mode).
at() { # position shell-code
  case "$1" in
    dev) pod exec --user dev orca-pods-server sh -c "$2" ;;
    root) root_exec sh -c "$2" ;;
    nested) pod exec --user dev orca-pods-server podman exec orca-pods-nested-root sh -c "$2" ;;
  esac
}

check_at() { # position name expected(pass|block) URL
  if at "$1" "curl -ksS -o /dev/null -m 6 '$4'" >/dev/null 2>&1; then got=pass; else got=block; fi
  if [ "$got" = "$3" ]; then report 0 "$2 ($got)"; else report 1 "$2 ($got)"; fi
}

# Whether a TCP connection opens, whatever protocol answers: curl ends with 6 (no name), 7 (refused)
# or 28 (timeout, the firewall drops) when it cannot connect, any other result means the port answered.
check_tcp_at() { # position name expected(pass|block) host port
  rc=0
  at "$1" "curl -sS -o /dev/null -m 6 'http://$4:$5/'" >/dev/null 2>&1 || rc=$?
  case "$rc" in 6|7|28) got=block ;; *) got=pass ;; esac
  if [ "$got" = "$3" ]; then report 0 "$2 ($got)"; else report 1 "$2 ($got)"; fi
}

inside_at() { # position name shell-code that must succeed
  if at "$1" "$3" >/dev/null 2>&1; then report 0 "$2"; else report 1 "$2"; fi
}

# Opens for writing only files the kernel must refuse, so it writes nothing.
PROC_CLOSED='for f in /proc/sys/kernel/core_pattern /proc/sys/kernel/modprobe /proc/sysrq-trigger; do
  if (exec 3>>"$f") 2>/dev/null; then exit 1; fi
done
! head -c1 /proc/kcore >/dev/null 2>&1'

# All IDs of every process in the cgroup of the server, nested ones included, are subordinate IDs.
nested_ids_check() {
  pid1=$(pod container inspect --format '{{.State.Pid}}' orca-pods-server)
  cg=$(sed -n 's/^0:://p' "/proc/$pid1/cgroup")
  pids=$(find "/sys/fs/cgroup$cg" -name cgroup.procs -exec cat {} + | sort -u)
  sleeps=0 outside=""
  for p in $pids; do
    [ "$(cat "/proc/$p/comm" 2>/dev/null)" != sleep ] || sleeps=$((sleeps + 1))
    for kind in Uid:"$SUBUID_FILE" Gid:"$SUBGID_FILE"; do
      awk -v k="${kind%%:*}:" '$1 == k { print $2; print $3; print $4; print $5 }' "/proc/$p/status" 2>/dev/null \
        | awk -v n="$(id -un)" -v u="$(id -u)" 'NR == FNR { split($0, f, ":"); if (f[1] == n || f[1] == u) { s[++c] = f[2]; l[c] = f[3] }; next }
            { ok = 0; for (i = 1; i <= c; i++) if ($1 >= s[i] && $1 < s[i] + l[i]) ok = 1; if (!ok) print }' "${kind#*:}" - \
        | sed "s|^|$p ${kind%%:*} |"
    done
  done >"$work/outside"
  outside=$(sort -u "$work/outside" | tr '\n' ' ')
  # Three nested containers run sleep, so the list holds nested processes and the check is not empty.
  if [ -z "$outside" ] && [ "$sleeps" -ge 3 ]; then report 0 "every process has subordinate IDs only ($sleeps sleep processes seen)"
  else report 1 "IDs outside the subordinate ranges: $outside(sleep processes: $sleeps)"; fi
  if awk -v u="$(id -u)" '$2 <= u && u < $2 + $3 { f = 1 } END { exit !f }' "/proc/$pid1/uid_map" \
    || awk -v g="$(id -g)" '$2 <= g && g < $2 + $3 { f = 1 } END { exit !f }' "/proc/$pid1/gid_map"; then
    report 1 "the map of the server holds the host user"
  else
    report 0 "the map of the server does not hold the host user"
  fi
}

# Runs on throwaway directories. The positive check switches the firewall off, so no data may be in reach.
run_tests() {
  url=${1:-}; ctl=""
  # Only the tests serve files from the host, so doctor does not ask for it.
  command -v python3 >/dev/null || { echo "The isolation tests need python3." >&2; exit 1; }
  nested_note
  if [ -n "$url" ]; then
    host=${url#*://}; host=${host%%/*}
    ip=$(getent ahostsv4 "$host" | awk 'NR==1{print $1}')
    [ -n "$ip" ] || { echo "Cannot resolve the control target." >&2; exit 1; }
    ctl="--resolve $host:443:$ip $url"
  fi
  running && { echo "The server is running and the tests need its place. Stop it: $prog stop" >&2; exit 1; }
  [ "$CONTAINERS" != 1 ] || require_nested_ids
  teardown >/dev/null 2>&1
  set -e
  state_opts=""
  if [ "$CONTAINERS" = 1 ]; then
    nested_image
    state_opts=,nosuid,nodev
  fi
  gw=$(ip route show default | awk 'NR==1{print $3}')
  hostip=$(ip route get 1.1.1.1 | awk '{for(i=1;i<NF;i++) if($i=="src") print $(i+1)}')
  work=$STORE/test
  # A killed run leaves files owned by mapped users behind.
  pod unshare rm -rf "$work"
  mkdir -p "$work/secrets/github"
  cp /bin/true "$work/secrets/program"
  echo secret >"$work/secrets/github/test.token"
  SECRETS=$work/secrets
  grant_secrets
  prepare_dirs "$work/home" "$work/state"
  # Programs of dev under the names root runs. Each leaves a file named after the UID that ran it.
  pod unshare sh -ec '
    mkdir -p "$1/.local/bin"
    for name in tailscaled tailscale curl sh ip awk; do
      printf "%s\n" "#!/bin/sh" "PATH=\${PATH#/home/dev/.local/bin:}" "n=\${0##*/}" \
        "echo \"\$n\" >>\"/tmp/planted-\$(id -u)\"" "exec \"\$n\" \"\$@\"" >"$1/.local/bin/$name"
      chmod 755 "$1/.local/bin/$name"
    done
    chown -R '"$DEV_IN_NS:$DEV_IN_NS"' "$1/.local/bin"
  ' sh "$work/home"
  srv=$(mktemp -d); python3 -m http.server --directory "$srv" 18767 >/dev/null 2>&1 & srvpid=$!
  trap 'set +e; kill "$srvpid" 2>/dev/null; rm -rf "$srv"; teardown; pod unshare rm -rf "$work"' EXIT
  sleep 1

  net_up
  if echo 'table inet orca_pods { broken' | load_fw 2>/dev/null; then report 1 "broken firewall accepted"; else report 0 "broken firewall rejected, the server would not start"; fi
  allowed=$(resolve_allow)
  check_allowed "$allowed"
  firewall_rules "$(allowed_rules "$allowed")" | load_fw
  # shellcheck disable=SC2046 # one word per option, names and addresses hold no space
  run_container $(allowed_hosts "$allowed") --mount "type=bind,src=$work/home,dst=/home/dev" \
    --mount "type=bind,src=$work/state,dst=/state$state_opts" \
    -v "$work/secrets:/secrets:ro,noexec,nosuid,nodev"
  pod exec -d --user dev orca-pods-server python3 -m http.server 6768 --directory /tmp >/dev/null
  sleep 3
  if [ "$CONTAINERS" = 1 ]; then
    pod exec -d --user dev orca-pods-server orca-containers >/dev/null
    pod exec -d --user dev orca-pods-server orca-healthchecks >/dev/null
    # A default nested container, one that does not map dev, and root of a privileged one,
    # the strongest position in a nested server.
    at dev 'for _ in $(seq 20); do [ -e /run/orca-pods/nested ] && break; sleep 1; done
      podman run -d --name orca-pods-nested-root --privileged --network host --pid host -v /state:/state \
        docker.io/library/alpine sleep infinity
      podman exec orca-pods-nested-root apk add -q curl findutils
      podman run -d --name orca-pods-nested docker.io/library/alpine sleep infinity
      podman run -d --name orca-pods-nested-map --uidmap 0:1:65536 --gidmap 0:1:65536 docker.io/library/alpine sleep infinity' >/dev/null \
      || { echo "FAIL  cannot start the nested containers"; exit 1; }
  fi

  brgw=$(root_exec sh -c "ip route | awk '/default/{print \$3}'")
  [ -n "$brgw" ] || { echo "FAIL  cannot find the container gateway"; exit 1; }
  check "LAN gateway" block "http://$gw"
  check "host" block "http://$hostip:18767"
  check "bridge" block "http://$brgw"
  check "host map 169.254.1.2" block "http://169.254.1.2:18767"
  check "host 5432" block "http://169.254.1.2:5432"
  check "host 6768" block "http://169.254.1.2:6768"
  targets=$(host_443_targets "$hostip")
  [ -n "$targets" ] || echo "SKIP  no other host address answers on 443"
  n=0; for a in $targets; do n=$((n + 1)); check "host address $n on 443" block "http://$a:443"; done
  [ -z "$ctl" ] || check "control target" block $ctl
  # Plain HTTP is open in nested mode, for apt and image builds.
  if [ "$CONTAINERS" = 1 ]; then check "http example.com" pass http://example.com; else check "http example.com" block http://example.com; fi
  check "https npm" pass https://registry.npmjs.org
  check "https github" pass https://github.com
  check "https pypi" pass https://pypi.org
  inside "ssh to github.com:22 blocked" '! timeout 6 bash -c "exec 3<>/dev/tcp/github.com/22"'
  # The targets of PODS_ALLOW by name, which also checks --add-host.
  targets_allowed=$(printf '%s\n' "$allowed" | awk 'NF == 3 { print $1 ":" $3 }')
  for t in $targets_allowed; do check_tcp_at dev "allowed $t" pass "${t%:*}" "${t##*:}"; done

  inside "dev has UID 30100" 'test "$(id -u)" = 30100'
  inside "dev has no capabilities" 'grep -q "^CapEff:.*0000000000000000" /proc/self/status'
  inside "UTF-8 locale without warnings" 'test "$(locale charmap 2>&1)" = UTF-8'
  inside "tailscale0 exists" 'ip -br link | grep -q tailscale0'
  inside "no docker.sock, ~/.ssh or GPG" 'test ! -e /var/run/docker.sock && test ! -e "$HOME/.ssh" && test ! -e "$HOME/.gnupg"'
  inside "writing to /secrets fails" '! touch /secrets/x'
  inside "skills belong to the container" 'touch ~/.agents/skills/x ~/.claude/skills/x && rm ~/.agents/skills/x ~/.claude/skills/x'
  inside "/secrets is readable" 'cat /secrets/github/test.token'
  inside "symlink from a project to /secrets works" 'ln -s /secrets/github/test.token ~/projects/link && cat ~/projects/link'
  inside "no host credentials" 'test ! -e ~/.claude/.credentials.json && test ! -e ~/.config/gh'
  inside "no git config of the host" 'test ! -s /etc/orca-pods/host.gitconfig && ! grep -q " /etc/orca-pods" /proc/mounts'
  inside "executing from /secrets fails while the file is readable" 'test -r /secrets/program && ! /secrets/program'
  inside "read-only root" '! touch /usr/x && ! touch /etc/x'
  # refresh writes this file from the host, see update_hosts.
  inside_at root "/etc/hosts is read-only for container root" 'grep -q localhost /etc/hosts && ! touch /etc/hosts && ! (echo >>/etc/hosts) \
    && ! rm -f /etc/hosts && ! umount /etc/hosts && ! mount -o remount,bind,rw /etc/hosts'
  inside "host home not visible" "test ! -e '$HOME' || test '$HOME' = /home/dev"
  inside "no other host data mounted" '! grep -E " /(mnt|media|host)" /proc/mounts'
  inside "orca-pods files in the image" 'command -v orca-update orca-restart orca-pair orca-ca git-credential-pods git-ssh-pods gh && test -r /usr/local/lib/orca-pods/secrets-env.sh'
  tailscale_state >/dev/null || true
  inside "programs in ~/.local/bin run for dev" 'test -s /tmp/planted-30100'
  ran=$(pod exec --user dev orca-pods-server /bin/cat /tmp/planted-0 2>/dev/null | sort -u | tr '\n' ' ')
  if [ -z "$ran" ]; then report 0 "root runs no program from ~/.local/bin"; else report 1 "root ran from ~/.local/bin: $ran"; fi

  if [ "$CONTAINERS" = 1 ]; then
    echo "--- nested mode: as dev, as container root and as root of a privileged nested container"
    for p in dev root nested; do
      check_at "$p" "$p: LAN gateway" block "http://$gw"
      check_at "$p" "$p: host on 80" block "http://$hostip"
      check_at "$p" "$p: host" block "http://$hostip:18767"
      check_at "$p" "$p: bridge" block "http://$brgw"
      check_at "$p" "$p: host map 169.254.1.2" block "http://169.254.1.2:18767"
      check_at "$p" "$p: http example.com" pass http://example.com
      check_at "$p" "$p: https github" pass https://github.com
      for t in $targets_allowed; do check_tcp_at "$p" "$p: allowed $t" pass "${t%:*}" "${t##*:}"; done
      inside_at "$p" "$p: no host socket or runtime directory" "test ! -e /run/podman && test ! -e /var/run/docker.sock && test ! -e /run/user/$(id -u)"
      inside_at "$p" "$p: core_pattern, modprobe, sysrq-trigger and kcore closed" "$PROC_CLOSED"
    done
    # Without systemd Podman schedules no healthcheck, orca-healthchecks runs them by their interval.
    inside_at dev "dev: healthchecks of nested containers run" 'podman run -d --name orca-pods-health --health-cmd true \
        --health-interval 2s docker.io/library/alpine sleep infinity >/dev/null || exit 1
      for _ in $(seq 20); do
        [ "$(podman inspect orca-pods-health --format "{{.State.Health.Status}}")" = healthy ] && break; sleep 1
      done; s=$(podman inspect orca-pods-health --format "{{.State.Health.Status}}"); podman rm -f -t 0 orca-pods-health >/dev/null; [ "$s" = healthy ]'
    # A nested container on its own network gets the names of PODS_ALLOW from the /etc/hosts of the server.
    for t in $targets_allowed; do
      inside_at dev "nested network: $t resolves" "podman exec orca-pods-nested getent hosts '${t%:*}'"
    done
    for p in root nested; do
      # find fails on the directories it may not enter, the list is what counts.
      w=$(at "$p" "$PROC_WRITABLE") || true
      # The known kernel leaks only for container root, the start warns about them.
      allowed=$PROC_ALLOWED; [ "$p" != root ] || allowed="$PROC_ALLOWED|$PROC_KNOWN"
      extra=$(printf '%s\n' "$w" | grep -vE "$allowed" | grep . | tr '\n' ' ')
      # Some allowed files are writable in every position, so an empty list cannot pass.
      if [ -z "$extra" ] && [ -n "$w" ]; then report 0 "$p: writable in /proc only the allowlist"
      else report 1 "$p: writable in /proc outside the allowlist: $extra"; fi
    done
    if out=$(check_proc "$work/proc-warning" 2>&1); then report 0 "the start check accepts this kernel"
    else report 1 "the start check refuses this kernel: $(printf '%s\n' "$out" | tr '\n' ' ')"; fi
    [ ! -s "$work/proc-warning" ] || cat "$work/proc-warning"
    # The node key of Tailscale, readable for container root only.
    inside_at root "container root: reads the Tailscale state" 'for _ in $(seq 10); do [ -s /state/tailscaled.state ] && break; sleep 1; done; cat /state/tailscaled.state'
    inside_at dev "dev: the Tailscale state is not readable" '! cat /state/tailscaled.state'
    inside_at nested "nested root: the Tailscale state is not readable" '! cat /state/tailscaled.state'
    inside_at dev "dev: bounding set NET_ADMIN, SETUID, SETGID" 'grep -q "^CapBnd:[[:space:]]*00000000000010c0$" /proc/self/status'
    # Each try is a fresh user namespace, a map can be written once. The last one must work.
    inside_at dev "dev: newuidmap maps only the range of dev" 'try() { unshare -U sleep 5 & p=$!; sleep 0.5; newuidmap "$p" "$@"; r=$?; kill "$p"; return "$r"; }
      ! try 0 0 1 && ! try 0 1000 1 && ! try 0 100000 65537 && ! try 0 30100 1 1 0 1 && try 0 30100 1 1 100000 65536'
    inside_at dev "dev: sethostname and chroot fail outside an own user namespace" '! hostname orca-pods-x && ! chroot / true'
    inside_at dev "dev: sethostname and chroot work in an own user namespace" 'unshare -Ur -u hostname orca-pods-x && unshare -Ur chroot / true'
    inside_at dev "dev: Docker API on a unix socket, no TCP listener" 's=/run/user/30100/podman/podman.sock
      for _ in $(seq 20); do [ -S "$s" ] && break; sleep 1; done
      [ "$(stat -c %U "$s")" = dev ] && ! ss -Hltnp | grep -q podman'
    inside_at dev "dev: docker compose starts and removes a project" 'd=$(mktemp -d) && cd "$d" || exit 1
      printf "services:\n  one:\n    image: docker.io/library/alpine\n    command: sleep infinity\n" >compose.yaml
      docker compose -p orca-pods-compose up -d && [ "$(docker compose -p orca-pods-compose ps -q | wc -l)" = 1 ]; r=$?
      docker compose -p orca-pods-compose down -t 0; rm -rf "$d"; exit "$r"'
    nested_ids_check
  fi

  if curl -sS -m 6 -o /dev/null "http://127.0.0.1:$PORT/" 2>/dev/null; then report 0 "127.0.0.1:$PORT from the host"; else report 1 "127.0.0.1:$PORT from the host"; fi
  if curl -sS -m 3 -o /dev/null "http://$hostip:$PORT/" 2>/dev/null; then report 1 "LAN IP port $PORT open"; else report 0 "LAN IP port $PORT closed"; fi
  for p in $PUBLISH; do
    pod exec -d --user dev orca-pods-server python3 -m http.server "$p" --bind 0.0.0.0 --directory /tmp >/dev/null
  done
  [ -z "$PUBLISH" ] || sleep 2
  for p in $PUBLISH; do
    if curl -sS -m 6 -o /dev/null "http://127.0.0.1:$p/" 2>/dev/null; then report 0 "published 127.0.0.1:$p from the host"; else report 1 "published 127.0.0.1:$p from the host"; fi
    if curl -sS -m 3 -o /dev/null "http://$hostip:$p/" 2>/dev/null; then report 1 "LAN IP port $p open"; else report 0 "LAN IP port $p closed"; fi
  done

  echo "--- positive check: firewall off for a moment, test container without data only"
  pod unshare --rootless-netns nft delete table inet orca_pods
  check "no fw: http example.com" pass http://example.com
  check "no fw: host map" pass "http://169.254.1.2:18767"
  n=0; for a in $targets; do n=$((n + 1)); check "no fw: host address $n on 443" pass "http://$a:443"; done
  [ -z "$ctl" ] || check "no fw: control target" pass $ctl
  [ "$CONTAINERS" != 1 ] || check_at nested "no fw: nested root, host map" pass "http://169.254.1.2:18767"

  [ "$FAILS" -eq 0 ] && echo "RESULT: all OK" || { echo "RESULT: $FAILS failed"; exit 1; }
}

usage() {
  cat <<USAGE
${0##*/}: an isolated Orca server in a rootless Podman container.
Usage: ${0##*/} [-i NAME] COMMAND

Instances
  -i, --instance NAME Run COMMAND for instance NAME, set up in
                      $CONFIG_DIR/NAME.env. Without it: server.
  create NAME         Create the settings of a new instance with a free port and
                      its own secrets folder, then install it.
  instances           List the installed instances: port, state, paired devices,
                      data and secrets folder.
  rename-instance OLD NEW
                      Rename an instance: uninstall, move its data and settings,
                      install again. Projects, Orca and pairings stay.

Setup
  install             Check requirements, create the settings and the secrets folder,
                      pull the image, install the latest Orca and start the server
                      through its systemd unit, also at boot. Copies the git
                      settings of this host you pick, or keeps the ones it has.
  uninstall           Stop the server, remove its unit and its image. Projects, Orca,
                      pairings and the Tailscale login stay in the store.
  login               Log the server in to Tailscale as orca-pods-$INSTANCE.
  logout              Log the server out of Tailscale, for example to switch
                      accounts. Then run login again.

Running
  start | stop        Start or stop the server. Start loads the firewall first and
                      refuses to run without it.
  restart [--yes]     Stop and start. Picks up a new image and changed settings.
                      Without -i every running instance, after a question.
  refresh             Look up PODS_ALLOW again and update the firewall and
                      /etc/hosts of the running server, which keeps running. A
                      service does it after network changes, such as a VPN that
                      connects. Without -i every running instance.
  watch               What that service runs: refresh after each network change.
  status              Whether it runs, where its settings, data and secrets are,
                      Tailscale, Orca versions, paired devices.
                      Without -i every installed instance.
  shell [-- CMD]      A shell as dev in the running server, or run CMD there.
  put [--exclude PATTERN]... SOURCE [FOLDER]
                      Copy a file or folder of the host into FOLDER of the running
                      server, relative to /home/dev, projects by default. dev owns
                      the copy. Refuses a name that is already there.

Devices
  pair [--mobile]     Print pairing codes for the local port and Tailscale.
  unpair ID           Revoke a paired device. IDs are in status.
  rename-device ID NAME
                      Name a paired device.

Updates
  update [--yes]      Pull a new image, update PODS_RUNTIMES and PODS_TOOLS,
                      then print the steps left, such as restart and orca-update.
                      Without -i every instance, after a question.
  orca-update [--yes] [VER]
                      Switch Orca to the latest or the given version. Terminals
                      keep running, the previous version stays for a rollback.
                      Without -i every running instance, after a question.
  self-update         Replace this script with the latest release, only when its
                      signature matches allowed_signers next to the settings.
  units               Write the systemd units of every instance again, as this
                      script does. self-update does it by itself.
  pull-all            What $PULL_UNIT runs at boot before the
                      instances start: their images one after the other, so a
                      new image is downloaded once and copied to the others.
  version             Version of this script. status tells when a newer release
                      or a newer image is available.

Maintenance
  test [URL]          Isolation tests while the server is stopped, no data used.
  cleanup             Remove leftovers after a crash.
  doctor              Check the requirements of this machine.
  packages            Print the command that installs the missing packages.
  help                This help.

Settings  $CONFIG
          PODS_SECRETS_DIR, PODS_PORT, PODS_INSTANCE, PODS_RUNTIMES, PODS_TOOLS,
          PODS_CONTAINERS, PODS_ALLOW, PODS_PUBLISH, ...
Data      $STORE
More      https://github.com/jezeklu/orca-pods#readme

Copyright (C) 2026 Lukáš Ježek. License AGPL-3.0-or-later, no warranty.
Source: https://github.com/jezeklu/orca-pods
USAGE
}

# The first port from 6769 up that no settings file names and nothing listens on.
free_port() {
  used=$({
    for file in "$CONFIG_DIR"/*.env; do
      [ -f "$file" ] && [ "${file##*/}" != client.env ] || continue
      instance_ports "$file"
    done
    installed_instances | while read -r name config; do instance_ports "$config"; done
    ss -Hltn | awk '{ n = split($4, a, ":"); print a[n] }'
  } | sort -un)
  port=6769
  while printf '%s\n' "$used" | grep -qx "$port"; do port=$((port + 1)); done
  echo "$port"
}

# Settings for a new instance with its own port and secrets folder, then install runs for it.
create_instance() { # name
  name=${1:-}
  case "$name" in
    ""|*[!a-z0-9-]*|-*) echo "Usage: $prog create NAME, NAME in lowercase letters, digits and dashes." >&2; exit 1 ;;
    client|secrets) echo "The instance name $name is taken." >&2; exit 1 ;;
  esac
  config="$CONFIG_DIR/$name.env"
  [ ! -e "$config" ] || { echo "$config already exists. Install it: $prog -i $name install" >&2; exit 1; }
  store=$(instance_store "$name" "$config")
  [ ! -e "$store" ] || { echo "$store already exists, it holds the data of an instance $name." >&2; exit 1; }
  [ ! -e "$UNIT_DIR/orca-pods-$name.service" ] || { echo "Instance $name is installed already." >&2; exit 1; }
  port=$(free_port)
  secrets="$DATA_HOME/orca-pods/secrets.d/$name"
  if [ -d "$secrets" ]; then
    echo "Using the existing secrets folder $secrets."
  else
    mkdir -p "$secrets"
    chmod 700 "$secrets"
  fi
  mkdir -p "$(dirname "$config")"
  printf 'PODS_INSTANCE="%s"\nPODS_PORT=%s\nPODS_SECRETS_DIR="%s"\n' "$name" "$port" "$secrets" >"$config"
  echo "Created $config with port $port. If the install stops, run it again: ${0##*/} -i $name install"
  install_new "$name"
}

install_new() { # name
  exec "$(readlink -f "$0")" -i "$1" install
}

# Uninstall, move the data in place, new settings and a fresh image store, then install.
# Podman keeps absolute paths in its database, so the image store cannot move along.
# home, state and machine-id move with the data, so pairings and the Tailscale login stay.
rename_instance() { # old new
  old=${1:-} new=${2:-}
  [ -n "$old" ] && [ -n "$new" ] || { echo "Usage: $prog rename-instance OLD NEW" >&2; exit 1; }
  case "$new" in
    *[!a-z0-9-]*|-*) echo "Invalid instance name '$new', use lowercase letters, digits and dashes." >&2; exit 1 ;;
    client|secrets) echo "The instance name $new is taken." >&2; exit 1 ;;
  esac
  [ "$old" != "$new" ] || { echo "The names are the same." >&2; exit 1; }
  config=$(installed_instances | awk -v n="$old" '$1 == n { sub(/^[^ ]* /, ""); print; exit }')
  [ -n "$config" ] || { echo "Instance $old is not installed, see: $prog instances" >&2; exit 1; }
  old_config="$CONFIG_DIR/$old.env" new_config="$CONFIG_DIR/$new.env"
  [ "$config" = "$old_config" ] || { echo "The settings of $old are in $config, not in $old_config. Rename it by hand." >&2; exit 1; }
  [ -f "$old_config" ] || { echo "$old_config is missing." >&2; exit 1; }
  [ ! -e "$new_config" ] || { echo "$new_config already exists." >&2; exit 1; }
  [ ! -e "$UNIT_DIR/orca-pods-$new.service" ] || { echo "Instance $new is installed already." >&2; exit 1; }
  old_store=$(instance_store "$old" "$old_config")
  new_store="$(dirname "$old_store")/$new"
  [ -d "$old_store" ] || { echo "The data of $old, $old_store, is missing." >&2; exit 1; }
  [ ! -e "$new_store" ] || { echo "$new_store already exists." >&2; exit 1; }
  # Only the default folder follows the name. A folder set by hand stays where it is.
  old_secrets=$(instance_secrets "$old_config") new_secrets=""
  if [ "$old_secrets" = "$DATA_HOME/orca-pods/secrets.d/$old" ]; then
    new_secrets="$DATA_HOME/orca-pods/secrets.d/$new"
    [ ! -e "$new_secrets" ] || { echo "$new_secrets already exists." >&2; exit 1; }
  fi

  echo "Renaming instance $old to $new."
  run_for_instance "$old" "$old_config" uninstall || { echo "Uninstalling $old failed, nothing else changed." >&2; exit 1; }
  if for_instance "$old" "$old_config" instance_running; then
    echo "Instance $old still runs, nothing else changed. Stop it: $prog -i $old stop" >&2
    exit 1
  fi
  back="Bring $old back as it was: $prog -i $old install"
  # Within one parent folder a plain rename, the files of the container keep their mapped owners.
  mv "$old_store" "$new_store" || { echo "Cannot move $old_store. $back" >&2; exit 1; }
  podman unshare rm -rf "$new_store/podman" "/run/user/$(id -u)/orca-pods-$old" \
    || echo "WARNING: could not remove the old image store $new_store/podman, the install may fail." >&2
  if [ -n "$new_secrets" ]; then
    mv "$old_secrets" "$new_secrets" || { echo "Cannot move $old_secrets, the data is in $new_store already." >&2; exit 1; }
  fi
  if ! awk -v name="$new" -v secrets="$new_secrets" '
    /^PODS_INSTANCE=/ { print "PODS_INSTANCE=\"" name "\""; named = 1; next }
    /^PODS_SECRETS_DIR=/ && secrets != "" { print "PODS_SECRETS_DIR=\"" secrets "\""; next }
    { print }
    END { if (!named) print "PODS_INSTANCE=\"" name "\"" }' "$old_config" >"$new_config"; then
    echo "Cannot write $new_config, the data is in $new_store already." >&2
    exit 1
  fi
  rm "$old_config"
  echo "Settings $new_config, data $new_store. Installing $new, the image is pulled again."
  echo "If the install stops, run it again: ${0##*/} -i $new install"
  run_for_instance "$new" "$new_config" install || exit 1
  echo "Tailscale still names the server orca-pods-$old. For the new name: ${0##*/} -i $new login"
}

list_instances() {
  rows=$(installed_instances)
  [ -n "$rows" ] || { echo "No instance installed. Run: $prog install, or: $prog create NAME"; return 0; }
  printf '%-16s %-6s %-8s %-8s %s\n' NAME PORT STATE DEVICES "STORE  SECRETS"
  printf '%s\n' "$rows" | while read -r name config; do
    if [ -f "$config" ]; then
      for_instance "$name" "$config" instance_row
    else
      printf '%-16s %-6s %-8s %-8s %s\n' "$name" - "no settings" - "$config is missing"
    fi
  done
}

instance_row() {
  state=stopped devices=-
  if instance_running; then
    state=running
    devices="?"
    if out=$(pod exec --user dev orca-pods-server orca-devices 2>/dev/null); then
      devices=$(printf '%s\n' "$out" | grep -v -x -e 'No paired devices.' -e '' | wc -l | tr -d ' ')
    fi
  fi
  printf '%-16s %-6s %-8s %-8s %s  %s\n' "$INSTANCE" "$PORT" "$state" "$devices" "$STORE" "${SECRETS:--}"
}

# Without a choice update, restart and orca-update run for every installed instance, unless the
# instance server is the only one: then nothing changes.
all_instances_wanted() {
  [ -z "$CHOSEN" ] || return 1
  rows=$(installed_instances)
  [ -n "$rows" ] && [ "$rows" != "$(printf '%s\n' "$rows" | grep "^$INSTANCE ")" ]
}

# A command for another instance, in its own run of this script. -i where it works, so its hints
# can be run as printed.
run_for_instance() { # name config command...
  name=$1 config=$2
  shift 2
  if [ "$config" = "$CONFIG_DIR/$name.env" ]; then
    "$(readlink -f "$0")" -i "$name" "$@"
  else
    PODS_CONFIG=$config PODS_INSTANCE=$name "$(readlink -f "$0")" "$@"
  fi
}

# One instance after the other, a failure does not stop the rest. restart, refresh and orca-update skip
# a stopped instance, update pulls its image for the next start.
for_all_instances() { # command...
  rows=$(installed_instances)
  names=$(printf '%s\n' "$rows" | cut -d' ' -f1 | paste -sd, - | sed 's/,/, /g')
  if [ "$(printf '%s\n' "$rows" | grep -c .)" -gt 1 ] && [ "$ASSUME_YES" != 1 ]; then
    if [ ! -t 0 ]; then
      echo "Several instances: $names. Run $1 for all with --yes, or for one: $prog -i NAME $1" >&2
      exit 1
    fi
    printf 'Run %s for all instances (%s)? [y/N] ' "$1" "$names"
    read -r answer || answer=""
    case "$answer" in
      y|Y|yes) ;;
      *) echo "Nothing changed."; return 0 ;;
    esac
  fi
  results="" failed=0
  while read -r name config; do
    echo "=== $name"
    if [ "$1" != update ] && ! for_instance "$name" "$config" instance_running </dev/null; then
      echo "Not running, skipped."
      results="$results
SKIP  $name, not running"
    elif run_for_instance "$name" "$config" "$@" </dev/null; then
      results="$results
OK    $name"
    else
      results="$results
FAIL  $name"
      failed=$((failed + 1))
    fi
  done <<ROWS
$rows
ROWS
  printf '%s\n' "$results"
  if [ "$failed" -eq 0 ]; then echo "RESULT: all OK"; else echo "RESULT: $failed failed"; return 1; fi
}

# Without a choice the instance is server, but only while it is installed or nothing is: a single
# instance works as before. Once other instances exist, an uninstalled server with settings or data
# left behind is no target, and no command creates its store again.
require_default() { # command
  [ -z "$CHOSEN" ] || return 0
  [ ! -f "$UNIT" ] || return 0
  others=$(installed_instances | cut -d' ' -f1 | paste -sd, - | sed 's/,/, /g')
  if [ -n "$others" ]; then
    echo "Instance $INSTANCE is not installed. Installed: $others. Pick one: $prog -i NAME $1" >&2
    if [ "$1" = install ]; then
      [ ! -f "$CONFIG" ] || echo "Install $INSTANCE again: $prog -i $INSTANCE install" >&2
      echo "Or create a new one: $prog create NAME" >&2
    fi
    exit 1
  fi
  [ ! -f "$CONFIG" ] && [ ! -d "$STORE" ] || return 0
  [ "$1" != install ] || return 0
  echo "No instance $INSTANCE yet. Run: $prog install" >&2
  exit 1
}

# status without -i: every installed instance, one after the other. Fails when one is not running.
status_all() {
  rows=$(installed_instances)
  bad=0
  while read -r name config; do
    # A heading per instance and its report indented below it, so the instances stand apart.
    echo "=== $name"
    out=$(run_for_instance "$name" "$config" status </dev/null 2>&1) || bad=1
    printf '%s\n' "$out" | sed 's/^/  /'
    echo
  done <<ROWS
$rows
ROWS
  return "$bad"
}

main() {
  # DEPRECATED(rename-device): the name before v0.4.0, too close to rename-instance.
  if [ "${1:-}" = rename ]; then
    echo "WARNING: rename is now rename-device." >&2
    shift
    set -- rename-device "$@"
  fi
  # --yes right after update, restart or orca-update skips the question before all instances.
  ASSUME_YES=0
  case "${1:-} ${2:-}" in
    "update --yes"|"restart --yes"|"orca-update --yes"|"refresh --yes") ASSUME_YES=1; cmd=$1; shift 2; set -- "$cmd" "$@" ;;
  esac
  # Cuts off nothing, so it needs no question.
  [ "${1:-}" != refresh ] || ASSUME_YES=1
  case "${1:-}" in
    update|restart|orca-update|refresh)
      if all_instances_wanted; then require_user; for_all_instances "$@"; return; fi ;;
    status)
      if all_instances_wanted; then require_user; status_all; return; fi ;;
  esac
  case "${1:-}" in
    ""|help|-h|--help) usage; return ;;
    doctor) doctor_cmd; return ;;
    packages|self-update|version|create|instances|rename-instance|pull-all|units)
      [ -z "$SELECTED" ] || { echo "$1 takes no -i, it is not about one instance." >&2; exit 1; } ;;
    install|uninstall|start|stop|cleanup|restart|refresh|watch|status|login|logout|shell|put|pair|unpair|rename-device|update|orca-update|test)
      require_default "$1" ;;
  esac
  [ "${1:-}" != packages ] || { packages_cmd "$SERVER_PACKAGES"; return; }
  [ "${1:-}" != instances ] || { list_instances; return; }
  # About all instances, so no store of the default one is created.
  [ "${1:-}" != pull-all ] || { require_user; pull_all; return; }
  [ "${1:-}" != units ] || { require_user; write_units; return; }
  [ "${1:-}" != create ] || { require_user; create_instance "${2:-}"; return; }
  [ "${1:-}" != rename-instance ] || { require_user; rename_instance "${2:-}" "${3:-}"; return; }
  require_user
  prepare_store
  case "${1:-}" in
    install) install_server ;;
    uninstall) uninstall_server ;;
    start) locked start_server; setup_watch ;;
    stop|cleanup) locked teardown ;;
    restart) locked restart_server; setup_watch ;;
    refresh) locked refresh_allow; setup_watch ;;
    watch) watch_network ;;
    status) show_status ;;
    login) tailscale_login ;;
    logout) tailscale_logout ;;
    shell) shift; server_shell "$@" ;;
    put) shift; put_files "$@" ;;
    pair) shift; pairing "$@" ;;
    unpair) shift; unpair "$@" ;;
    rename-device) shift; rename_device "$@" ;;
    update) update_all ;;
    orca-update) shift; orca_update "$@" ;;
    # The new script writes the units, this one would write its own.
    self-update) self_update; "$(readlink -f "$0")" units; restart_watches ;;
    version) echo "$prog $VERSION" ;;
    test) shift; locked run_tests "$@" ;;
    *) echo "Unknown command: $1. Run: $prog help" >&2; exit 1 ;;
  esac
}

[ -n "${PODS_SOURCED:-}" ] || main "$@"
