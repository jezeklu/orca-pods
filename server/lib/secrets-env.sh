# shellcheck shell=sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Lukáš Ježek <https://github.com/jezeklu>
# Settings from the secrets folder, sourced by login and interactive shells and by orca-serve, so
# Orca, its terminals and the agents get the same. Read at every shell: a new or renewed value
# needs no restart. Values are never printed.

# /secrets/env/NAME becomes the variable NAME, for tools that take a token from the environment,
# such as an .npmrc with ${NAME}. Names the server sets itself and names that change how programs
# start or find their code stay out.
for orca_pods_f in /secrets/env/*; do
  [ -f "$orca_pods_f" ] && [ -r "$orca_pods_f" ] || continue
  orca_pods_n=${orca_pods_f##*/}
  case "$orca_pods_n" in
    [!A-Z]*|*[!A-Z0-9_]*) continue ;;
    PATH|HOME|USER|LOGNAME|SHELL|ENV|BASH_ENV|IFS|PS4|PROMPT_COMMAND|LD_*|LANG|LC_*) continue ;;
    NODE_OPTIONS|NODE_PATH|NODE_EXTRA_CA_CERTS|PYTHONPATH|PYTHONSTARTUP|PERL5LIB|PERL5OPT|RUBYLIB|RUBYOPT) continue ;;
    GIT_*|SSL_*|CURL_CA_BUNDLE|REQUESTS_CA_BUNDLE|DOCKER_HOST|XDG_*|PODS_*|MISE_*|PNPM_HOME|DISPLAY) continue ;;
  esac
  export "$orca_pods_n=$(cat "$orca_pods_f")"
done

# A token in /secrets/git/<host>.token also rewrites SSH remotes of that host to HTTPS, where the
# token helper answers, submodules included. GitHub keeps its own rule in /etc/gitconfig. Through
# the environment and not a file, because git stops on an include it may not read, and root of the
# container cannot read the home of dev. These variables belong to the server, set none of your own.
orca_pods_i=0
for orca_pods_f in /secrets/git/*.token; do
  [ -f "$orca_pods_f" ] || continue
  orca_pods_n=${orca_pods_f##*/}
  orca_pods_n=${orca_pods_n%.token}
  case "$orca_pods_n" in
    ""|*[!a-z0-9.-]*|[.-]*|*..*|github.com) continue ;;
  esac
  export "GIT_CONFIG_KEY_$orca_pods_i=url.https://$orca_pods_n/.insteadOf" "GIT_CONFIG_VALUE_$orca_pods_i=git@$orca_pods_n:"
  orca_pods_i=$((orca_pods_i + 1))
  export "GIT_CONFIG_KEY_$orca_pods_i=url.https://$orca_pods_n/.insteadOf" "GIT_CONFIG_VALUE_$orca_pods_i=ssh://git@$orca_pods_n/"
  orca_pods_i=$((orca_pods_i + 1))
done
[ "$orca_pods_i" = 0 ] || export GIT_CONFIG_COUNT="$orca_pods_i"

# Own certificate authorities from /secrets/ca, bundled with the system ones by orca-ca at start.
orca_pods_f=/home/dev/.local/state/orca-pods/ca-bundle.crt
if [ -f "$orca_pods_f" ]; then
  export SSL_CERT_FILE="$orca_pods_f" GIT_SSL_CAINFO="$orca_pods_f" CURL_CA_BUNDLE="$orca_pods_f" \
    REQUESTS_CA_BUNDLE="$orca_pods_f" NODE_EXTRA_CA_CERTS="$orca_pods_f"
fi
unset orca_pods_f orca_pods_n orca_pods_i
