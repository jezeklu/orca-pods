#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Lukáš Ježek <https://github.com/jezeklu>
# Runs as dev inside the test server.
set -eu
pass() { echo "OK    $1"; }
fail() { echo "FAIL  $1"; exit 1; }
wait_ready() { # version
  for _ in $(seq 60); do
    [ "$(orca-ide status --json 2>/dev/null | jq -r '.result.runtime.appVersion + " " + .result.runtime.state')" = "$1 ready" ] && return 0
    sleep 2
  done
  fail "Orca $1 did not start"
}

wait_ready 1.4.241; pass "Orca 1.4.241 runs through orca-serve"
mkdir -p ~/proj && cd ~/proj
git init -q 2>/dev/null
git -c user.name=t -c user.email=t@t commit -q --allow-empty -m i
orca-ide repo add --path ~/proj --json >/dev/null 2>&1 || true
T=$(orca-ide terminal create --worktree path:/home/dev/proj --command bash --json | jq -r .result.terminal.handle)
orca-ide terminal send --terminal "$T" --text 'echo SHELL=$$; sleep 3000 &' --enter --json >/dev/null
sleep 3
shell=$(orca-ide terminal read --terminal "$T" --json | jq -r '.result.terminal.tail[]' | sed -n 's/^SHELL=\([0-9]*\)$/\1/p' | tail -n 1)
[ -n "$shell" ] || fail "the terminal did not answer"
pass "terminal running, shell $shell"

orca-update | tail -n 1
new=$(readlink ~/.local/share/orca-server/current)
wait_ready "$new"; pass "updated to $new"
orca-ide terminal send --terminal "$T" --text 'echo AFTER=$$' --enter --json >/dev/null
sleep 2
after=$(orca-ide terminal read --terminal "$T" --json | jq -r '.result.terminal.tail[]' | sed -n 's/^AFTER=\([0-9]*\)$/\1/p' | tail -n 1)
[ "$after" = "$shell" ] || fail "the terminal did not survive the update: '$after' vs '$shell'"
pgrep -x sleep >/dev/null || fail "the terminal process did not survive"
pass "the terminal survived the update"
set -- ~/.local/share/orca-server/[0-9]*
[ "$#" = 2 ] || fail "number of versions: $#"
pass "the old version stays for a rollback"

# Skills of the running Orca, not from the host, and a removed one stays removed.
for skill in orca-cli orchestration; do
  [ -f ~/.agents/skills/$skill/SKILL.md ] && [ -f ~/.claude/skills/$skill/SKILL.md ] || fail "Orca skill $skill"
done
[ "$(orca-ide skills get orca-cli 2>/dev/null | head -c 200)" != "" ] || fail "orca skills get"
pass "Orca skills of $new installed for the agents"
rm -rf ~/.agents/skills/orchestration ~/.claude/skills/orchestration
orca-skills
[ ! -e ~/.agents/skills/orchestration ] && [ -f ~/.agents/skills/orca-cli/SKILL.md ] || fail "orca-skills brought back a removed skill"
pass "a removed Orca skill stays removed"

if orca-update 0.0.1 2>/dev/null; then fail "a nonexistent version was accepted"; fi
[ "$(readlink ~/.local/share/orca-server/current)" = "$new" ] || fail "the version changed after a failure"
pass "a nonexistent version changed nothing"

image=$(/opt/node/bin/node --version)
# An interactive shell on a terminal, as in Orca and in the subshell of mc. Prints all it shows.
shell_in() { # folder command
  printf 'cd %s\n%s\nexit\n' "$1" "$2" | timeout 60 script -qc "bash -i" /dev/null 2>&1 | tr -d '\r'
}
last_version() { grep -o 'v[0-9][0-9.]*' | tail -n 1; }
no_question() { # output label
  case "$1" in *"[y/n]"*|*"[y/N]"*|*"[Y/n]"*|*trust*) fail "$2 asks a question: $1" ;; esac
}
mkdir -p ~/n26 ~/n24 ~/nonode ~/m24
echo "${image%%.*}" >~/n26/.nvmrc
echo 24 >~/n24/.nvmrc
printf '[tools]\nnode = "24"\n' >~/m24/mise.toml
out=$(shell_in ~/n26 'node --version; readlink -f "$(mise which node)"'); no_question "$out" ".nvmrc"
[ "$(last_version <<<"$out")" = "$image" ] && grep -qx /opt/node/bin/node <<<"$out" || fail ".nvmrc with the image version: $out"
pass ".nvmrc with the image version downloads nothing"
out=$(shell_in ~/n24 'node --version'); no_question "$out" ".nvmrc 24"
case "$(last_version <<<"$out")" in v24.*) pass "PODS_RUNTIMES: Node 24 in the home directory" ;; *) fail "Node 24: $out" ;; esac
out=$(shell_in ~/m24 'node --version'); no_question "$out" "mise.toml"
case "$(last_version <<<"$out")" in v24.*) pass "a project mise.toml needs no trust prompt" ;; *) fail "mise.toml: $out" ;; esac
# Agents run commands without the mise hook, the shims pick the version there.
case "$(bash -lc 'cd ~/n24 && node --version')" in v24.*) pass "shims pick the version without the mise hook" ;; *) fail "bash -lc in a Node 24 project" ;; esac
[ "$(bash -lc 'cd ~/nonode && node --version')" = "$image" ] || fail "bash -lc without a version file"
# A question here would hang the subshell of mc.
out=$(shell_in ~/nonode 'node --version'); no_question "$out" "cd without a version file"
[ "$(last_version <<<"$out")" = "$image" ] || fail "cd without a version file: $out"
pass "cd without a version file uses the image Node without asking"
# After a new image the link of the old image Node points at /opt/node with another version.
nodes=~/.local/share/mise/installs/node
ln -sfn /opt/node "$nodes/26.0.0"
orca-runtimes >/dev/null 2>&1 || true
[ ! -e "$nodes/26.0.0" ] && [ "$(readlink "$nodes/${image#v}")" = /opt/node ] || fail "stale link of an older image Node"
pass "the link to the image Node follows a new image"

cred() { printf 'protocol=https\nhost=%s\npath=%s\n\n' "$1" "$2" | git-credential-pods get; }
[ "$(cred github.com example-user/x.git | sed -n 's/^password=//p')" = token-user ] || fail "user token"
[ "$(cred github.com Example-Org/app.git | sed -n 's/^password=//p')" = token-org ] || fail "org token"
[ -z "$(cred github.com someone-else/x.git)" ] || fail "another owner got a token"
[ -z "$(cred example.com example-user/x.git)" ] || fail "another host got a token"
[ -z "$(cred github.com ../etc/x)" ] || fail "path escape"
pass "git picks the token by owner"
[ "$(cred git.internal.example group/app.git | tr '\n' ' ')" = "username=oauth2 password=token-internal " ] || fail "token of another host"
[ "$(cred GIT.internal.example group/app.git | sed -n 's/^password=//p')" = token-internal ] || fail "host name in capitals"
[ "$(cred git.internal.example:8443 group/app.git | tr '\n' ' ')" = "username=example-user password=token-port " ] || fail "host with a port and its own user"
[ -z "$(cred other.internal.example group/app.git)" ] || fail "a host without a token got one"
[ -z "$(cred ../github/example-user group/app.git)" ] || fail "host escape"
pass "git picks the token of another host"
[ "$(git config --system credential.useHttpPath)" = true ] || fail "useHttpPath"
[ "$(git config commit.gpgsign)" = false ] || fail "gpgsign"
[ "$(git config --get url.https://github.com/.insteadOf | head -n 1)" != "" ] || fail "insteadOf"
pass "gitconfig"
[ ! -s /etc/orca-pods/host.gitconfig ] || fail "a git config of the host is mounted"
[ "$(git config user.name)" = "Example User" ] && [ "$(git config user.email)" = example-user@example.com ] \
  || fail "identity copied from the host"
[ "$(git config alias.co)" = checkout ] || fail "alias copied from the host"
[ -z "$(git config pull.rebase)" ] || fail "a declined section was copied"
[ -z "$(git config --global --get-all credential.helper)" ] || fail "a credential helper of the host"
[ "$(git config --get-all credential.helper | tail -n 1)" = /usr/local/bin/git-credential-pods ] || fail "credential helper"
git config --get-all url.https://github.com/.insteadOf | grep -qx 'git@github.com:' || fail "HTTPS rewrite"
for shell in "bash -lc" "bash -ic"; do
  rewrite=$($shell 'git config --get-all url.https://git.internal.example/.insteadOf' 2>/dev/null | tr '\n' ' ')
  [ "$rewrite" = "git@git.internal.example: ssh://git@git.internal.example/ " ] || fail "HTTPS rewrite of another host in $shell: $rewrite"
  # Compared, never printed.
  [ "$($shell 'printf %s "${EXAMPLE_TOKEN:-}"' 2>/dev/null)" = token-env ] || fail "variable from /secrets/env in $shell"
  [ -z "$($shell 'printf %s "${lower_case:-}"' 2>/dev/null)" ] || fail "a lowercase name was exported in $shell"
  case ":$($shell 'printf %s "$PATH"' 2>/dev/null):" in *:/nowhere:*) fail "/secrets/env changed PATH in $shell" ;; esac
  [ "$($shell 'printf %s "$SSL_CERT_FILE $NODE_EXTRA_CA_CERTS $GIT_SSL_CAINFO"' 2>/dev/null)" = \
    "$HOME/.local/state/orca-pods/ca-bundle.crt $HOME/.local/state/orca-pods/ca-bundle.crt $HOME/.local/state/orca-pods/ca-bundle.crt" ] \
    || fail "CA variables in $shell"
done
# /proc/PID/environ holds what a process started with, so the running Orca shows what orca-serve exported.
orca=$(pgrep -u dev -o -x orca-ide)
tr '\0' '\n' <"/proc/$orca/environ" | grep -q '^EXAMPLE_TOKEN=' || fail "Orca lacks the variables"
pass "secrets: HTTPS rewrite of other hosts and variables in every shell and in Orca"
# An SSH remote without a token ends soon and says why, instead of waiting for the dropped port 22.
start=$(date +%s)
out=$(git ls-remote git@192.0.2.1:example-org/app.git 2>&1) && fail "SSH through the firewall"
[ $(($(date +%s) - start)) -lt 40 ] || fail "SSH waited for the timeout"
case "$out" in *"SSH to 192.0.2.1 failed. Put a token into the secrets folder on the host as git/192.0.2.1.token"*) ;; *) fail "SSH hint: $out" ;; esac
pass "SSH remote without a token ends with a hint"
bundle=$HOME/.local/state/orca-pods/ca-bundle.crt
[ "$(grep -c 'BEGIN CERTIFICATE' "$bundle")" = $(($(grep -c 'BEGIN CERTIFICATE' /etc/ssl/certs/ca-certificates.crt) + 1)) ] \
  || fail "the bundle holds the system CAs and the own one"
openssl verify -CAfile "$bundle" /secrets/ca/example.pem >/dev/null || fail "the own CA in the bundle"
pass "own CA bundled with the system ones"
[ -z "$(git config --global --get-all url.git@github.com:.insteadOf)" ] || fail "the SSH rewrite of the host"
git commit -q --allow-empty -m "identity from the host" && [ "$(git log -1 --format=%an)" = "Example User" ] \
  || fail "commit with the copied identity"
pass "git settings copied from the host, the rules of the server kept"
cd ~/proj
git remote remove origin 2>/dev/null || true
git remote add origin git@github.com:example-org/app.git
printf '#!/bin/sh\necho "$GH_TOKEN"\n' >/tmp/fake-gh
chmod +x /tmp/fake-gh
sed 's#/usr/bin/gh#/tmp/fake-gh#' "$(command -v gh)" >/tmp/gh-test
[ "$(bash /tmp/gh-test pr list)" = token-org ] || fail "gh by origin"
[ "$(bash /tmp/gh-test pr list --repo example-user/x)" = token-user ] || fail "gh by --repo"
[ "$(bash /tmp/gh-test pr list -R example-user/x)" = token-user ] || fail "gh by -R"
[ "$(bash /tmp/gh-test pr list -R someone-else/x)" = token-default ] || fail "gh unknown owner"
[ "$(bash /tmp/gh-test repo view example-user/x)" = token-user ] || fail "gh repo view owner/name"
[ "$(bash /tmp/gh-test repo clone https://github.com/Example-User/x.git)" = token-user ] || fail "gh repo clone URL"
# origin belongs to example-org, so token-user can come only from the arguments.
for repo in example-user/x github.com/example-user/x https://github.com/example-user/x https://github.com/Example-User/x.git \
  GitHub.com/example-user/x git@github.com:example-user/x.git; do
  [ "$(bash /tmp/gh-test pr merge 1 --repo "$repo")" = token-user ] || fail "gh by --repo $repo"
  [ "$(bash /tmp/gh-test pr merge 1 "--repo=$repo")" = token-user ] || fail "gh by --repo=$repo"
  [ "$(bash /tmp/gh-test pr merge 1 -R "$repo")" = token-user ] || fail "gh by -R $repo"
  [ "$(bash /tmp/gh-test repo view "$repo")" = token-user ] || fail "gh repo view $repo"
done
for repo in ghe.example.com/example-user/x https://ghe.example.com/example-user/x git@ghe.example.com:example-user/x.git \
  https://github.com.example.com/example-user/x; do
  [ "$(bash /tmp/gh-test pr list --repo "$repo")" = token-default ] || fail "gh by the owner on another host, --repo $repo"
  [ "$(bash /tmp/gh-test repo view "$repo")" = token-default ] || fail "gh by the owner on another host, repo view $repo"
done
[ "$(bash /tmp/gh-test api 'repos/{owner}/{repo}/pulls')" = token-org ] || fail "gh api with placeholders by origin"
[ "$(bash /tmp/gh-test api graphql -f query=x)" = token-org ] || fail "gh api without a repository by origin"
cd /tmp
[ "$(bash /tmp/gh-test pr list)" = token-default ] || fail "gh default"
[ "$(bash /tmp/gh-test pr merge 1 --repo github.com/example-user/x)" = token-user ] || fail "gh by --repo outside a repository"
for path in repos/example-user/x/pulls/1 /repos/Example-User/x https://api.github.com/repos/example-user/x; do
  [ "$(bash /tmp/gh-test api "$path")" = token-user ] || fail "gh api $path"
  [ "$(bash /tmp/gh-test api --hostname github.com -X PUT "$path" -f a=b)" = token-user ] || fail "gh api --hostname github.com $path"
  [ "$(bash /tmp/gh-test api --hostname ghe.example.com "$path")" = token-default ] || fail "gh api by the owner on another host, $path"
done
[ "$(bash /tmp/gh-test api --input repos/example-org/x.json repos/example-user/x/pulls)" = token-user ] || fail "gh api took the value of an option for the path"
[ "$(bash /tmp/gh-test api user)" = token-default ] || fail "gh api without a repository"
pass "gh picks the token"
# glab: the token of the host of origin or of GITLAB_HOST, the host goes along.
printf '#!/bin/sh\necho "$GITLAB_HOST $GITLAB_TOKEN"\n' >/tmp/fake-glab
chmod +x /tmp/fake-glab
sed 's#/usr/bin/glab#/tmp/fake-glab#' "$(command -v glab)" >/tmp/glab-test
cd ~/proj
for url in git@git.internal.example:group/app.git https://git.internal.example/group/app.git ssh://git@git.internal.example/group/app.git; do
  git remote set-url origin "$url"
  [ "$(bash /tmp/glab-test mr list)" = "git.internal.example token-internal" ] || fail "glab by origin $url"
done
git remote set-url origin https://git.internal.example:8443/group/app.git
[ "$(bash /tmp/glab-test mr list)" = "git.internal.example:8443 token-port" ] || fail "glab by origin with a port"
git remote set-url origin https://other.internal.example/group/app.git
[ "$(bash /tmp/glab-test mr list)" = " " ] || fail "glab got a token for a host without one"
[ "$(GITLAB_HOST=https://git.internal.example bash /tmp/glab-test mr list)" = "git.internal.example token-internal" ] || fail "glab by GITLAB_HOST"
git remote set-url origin git@github.com:example-org/app.git
cd /tmp
pass "glab picks the token of the GitLab host"
