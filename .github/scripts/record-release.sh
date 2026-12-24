#!/bin/sh
# Commit the newest released version to lan_dhcp/config.yaml, and a changelog entry for each release
# since the version it names, so a run also catches up after an interrupted one. Prints the version,
# or nothing when config.yaml already names it. Needs the full history and the tags.
#   .github/scripts/record-release.sh
set -eu

cd "$(dirname "$0")/../.."
config=lan_dhcp/config.yaml
changelog=lan_dhcp/CHANGELOG.md

current=$(sed -n 's/^version:[[:space:]]*"\([^"]*\)"$/\1/p' "$config")
tags=$(git tag --list --merged HEAD --no-merged "v$current" --sort=version:refname)
version=
for version in $(printf '%s\n' "$tags" | sed -n 's/^v\([0-9]*\.[0-9]*\.[0-9]*\)$/\1/p'); do
    entry="## $version\n\n- [Release notes](https://github.com/lipkau/lan-dhcp/releases/tag/v$version)\n"
    awk -v entry="$entry" '!done && /^## / { print entry; done = 1 } { print }' "$changelog" >"$changelog.new"
    mv "$changelog.new" "$changelog"
done
[ -n "$version" ] || exit 0

sed -i "s/^version:.*/version: \"$version\"/" "$config"
.github/scripts/check-release.sh >&2
git commit -q -m "chore(release): $version" "$config" "$changelog"
echo "$version"
