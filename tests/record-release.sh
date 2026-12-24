#!/bin/sh
# Test .github/scripts/record-release.sh in a throwaway repository.
#   tests/record-release.sh
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"

expect() { # <case> <version or nothing> <versions in the changelog>
    got=$(.github/scripts/record-release.sh 2>/dev/null)
    versions=$(sed -n 's/^## //p' lan_dhcp/CHANGELOG.md | xargs)
    if [ "$got" != "$2" ] || [ "$versions" != "$3" ] || [ -n "$(git status --porcelain)" ]; then
        echo "FAIL: $1: printed '$got', changelog has '$versions'" >&2
        exit 1
    fi
}

mkdir -p lan_dhcp .github/scripts
cp "$root/.github/scripts/record-release.sh" "$root/.github/scripts/check-release.sh" .github/scripts/
printf 'version: "1.0.0"\nschema:\n  version: str\n' >lan_dhcp/config.yaml
printf '# Changelog\n\n## 1.0.0\n\n- First release.\n' >lan_dhcp/CHANGELOG.md
git init -q -b main
git config user.name test
git config user.email test@example.invalid
git config commit.gpgSign false
git config tag.gpgSign false
git add -A
git commit -q -m "feat: first release"
git tag v1.0.0

expect "nothing released" "" "1.0.0"

git commit -q --allow-empty -m "fix: a change"
git tag v1.0.9
git commit -q --allow-empty -m "fix: another change"
git tag v1.0.10
git commit -q --allow-empty -m "feat: a pre-release"
git tag v1.1.0-rc.1
expect "two releases, one left out by an interrupted run" 1.0.10 "1.0.10 1.0.9 1.0.0"
printf 'version: "1.0.10"\nschema:\n  version: str\n' | diff - lan_dhcp/config.yaml
expect "a second run" "" "1.0.10 1.0.9 1.0.0"
echo "record-release.sh: all cases pass"
