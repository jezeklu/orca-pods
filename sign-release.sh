#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Lukáš Ježek <https://github.com/jezeklu>
# On the host, after reviewing the code of a tag: signs the release CI drafted for it and publishes it.
# The key never leaves the host, so neither CI nor a container can release code to the hosts.
# The key is the release key in allowed_signers, see Release signing in the README, not a personal one.
#   git checkout v1.2.3 && ./sign-release.sh path/to/release-key
set -eu
cd "$(dirname "$(readlink -f "$0")")"
[ "$#" -eq 1 ] || { echo "Usage: $0 path/to/release-key" >&2; exit 1; }
[ -f allowed_signers ] || { echo "allowed_signers with the release key is missing." >&2; exit 1; }
tag=$(git describe --tags --exact-match 2>/dev/null) || { echo "Check out the release tag first." >&2; exit 1; }
[ -z "$(git status --porcelain --untracked-files=no)" ] || { echo "The checkout has uncommitted changes." >&2; exit 1; }

PODS_VERSION=$tag ./build.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
gh release download "$tag" -p op-client -p op-server -D "$work"
# What gets signed is the reviewed checkout, the files from CI only have to be the same.
for name in op-client op-server; do
  cmp -s "dist/$name" "$work/$name" || { echo "$name of release $tag differs from this checkout, nothing signed." >&2; exit 1; }
  rm -f "dist/$name.sig"
  ssh-keygen -q -Y sign -f "$1" -n orca-pods "dist/$name"
  # Checked as self-update checks it, so no host ever gets a signature it rejects.
  if ! ssh-keygen -Y verify -f allowed_signers -I orca-pods -n orca-pods -s "dist/$name.sig" \
    <"dist/$name" >/dev/null 2>&1; then
    # The key that signed comes from the signature, so this works for keys in an agent or on hardware too.
    signed=$(ssh-keygen -Y check-novalidate -n orca-pods -s "dist/$name.sig" <"dist/$name" 2>&1 \
      | sed -n 's/.* key \(SHA256:[^ ]*\).*/\1/p')
    expected=$(ssh-keygen -lf allowed_signers | cut -d ' ' -f 2)
    rm -f dist/op-client.sig dist/op-server.sig
    echo "The key does not match allowed_signers, nothing uploaded." >&2
    echo "Signed with: ${signed:-unknown}" >&2
    echo "Release key: $expected" >&2
    exit 1
  fi
done
gh release upload "$tag" dist/op-client.sig dist/op-server.sig --clobber
gh release edit "$tag" --draft=false --latest
echo "Release $tag signed and published. Its images are built and pushed now."
