#!/bin/sh
# Commit the newest released version to lan_dhcp/config.yaml, and a changelog entry for each release
# since the version it names. Does nothing when config.yaml already names the newest release, so a run
# also catches up on releases an interrupted run left out. Needs the full history, the tags, `gh` and
# `npm ci`.
#   .github/scripts/record-release.sh
#
# gh-tools' release workflow tags the release and lists its changes in the tag, one per line:
# `PR #24: patch`, or `Commit <sha>: patch` for a commit Renovate pushed without a pull request.
set -eu

cd "$(dirname "$0")/../.."
config=lan_dhcp/config.yaml
changelog=lan_dhcp/CHANGELOG.md

current=$(sed -n 's/^version:[[:space:]]*"\([^"]*\)"$/\1/p' "$config")
if ! git rev-parse -q --verify "refs/tags/v$current" >/dev/null; then
    echo "$config names version '$current', which has no release tag" >&2
    exit 1
fi
versions=$(git tag --list --merged HEAD --no-merged "v$current" --sort=version:refname |
    sed -n 's/^v\([0-9]*\.[0-9]*\.[0-9]*\)$/\1/p')
if [ -z "$versions" ]; then
    echo "$config already names the newest release, $current" >&2
    exit 0
fi

# `fix(scope): wait for the address` becomes `- Wait for the address (#24)`.
entry() { # <title> <level> <suffix>
    TITLE=$1 LEVEL=$2 SUFFIX=$3 awk 'BEGIN {
        title = ENVIRON["TITLE"]
        gsub(/[[:space:]]+/, " ", title)
        sub(/^[a-z]+(\([^)]*\))?!?: ?/, "", title)
        sub(/^ /, "", title)
        sub(/ $/, "", title)
        print "- " (ENVIRON["LEVEL"] == "major" ? "Breaking: " : "") \
            toupper(substr(title, 1, 1)) substr(title, 2) ENVIRON["SUFFIX"]
    }'
}

entries() { # <version>
    git for-each-ref --format='%(contents:body)' "refs/tags/v$1" >"$changes"
    found=
    while IFS=': ' read -r kind id level; do
        case $kind in
        PR)
            title=$(gh pr view "${id#\#}" --json title --jq .title </dev/null)
            entry "$title" "$level" " ($id)"
            ;;
        Commit)
            title=$(git log -1 --format=%s "$id")
            entry "$title" "$level" ""
            ;;
        *) continue ;;
        esac
        found=1
    done <"$changes"
    # A tag pushed by hand lists no changes.
    [ -n "$found" ] || echo "- See the [release](https://github.com/lipkau/lan-dhcp/releases/tag/v$1)."
}

changes=$(mktemp)
trap 'rm -f "$changes"' EXIT
for version in $versions; do
    lines=$(entries "$version")
    ENTRIES=$lines awk -v version="$version" '
        !done && /^## / { print "## " version "\n\n" ENVIRON["ENTRIES"] "\n"; done = 1 }
        { print }
    ' "$changelog" >"$changelog.new"
    mv "$changelog.new" "$changelog"
done
sed -i "s/^version:.*/version: \"$version\"/" "$config"

npx biome format --write "$changelog" >&2
npx biome ci "$changelog" >&2
.github/scripts/check-release.sh >&2

git add "$config" "$changelog"
git commit -q -m "chore(release): $version"
echo "$version"
