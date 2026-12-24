#!/bin/sh
# Test .github/scripts/record-release.sh in throwaway repositories with a stub `gh`. Needs git and
# `npm ci`.
#   tests/record-release.sh
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0
n=0

fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

# `gh pr view <number> …` prints the title in $work/titles/<number>.
mkdir -p "$work/bin" "$work/titles"
cat >"$work/bin/gh" <<EOF
#!/bin/sh
cat "$work/titles/\$3"
EOF
chmod +x "$work/bin/gh"
PATH="$work/bin:$PATH"

# A repository whose config.yaml names its newest release, 1.0.0.
repo() {
    n=$((n + 1))
    dir="$work/repo$n"
    mkdir -p "$dir/lan_dhcp" "$dir/.github/scripts"
    cp "$root/.github/scripts/record-release.sh" "$root/.github/scripts/check-release.sh" "$dir/.github/scripts/"
    cp "$root/biome.json" "$root/.editorconfig" "$root/.gitignore" "$dir/"
    ln -s "$root/node_modules" "$dir/node_modules"
    printf 'name: LAN DHCP\nversion: "1.0.0"\nschema:\n  version: str\n' >"$dir/lan_dhcp/config.yaml"
    printf '# Changelog\n\n## 1.0.0\n\n- First release.\n' >"$dir/lan_dhcp/CHANGELOG.md"
    cd "$dir"
    git init -q -b main
    git config user.name test
    git config user.email test@example.invalid
    git config commit.gpgSign false
    git config tag.gpgSign false
    git add -A
    git commit -q -m "feat: first release"
    git tag -a v1.0.0 -m v1.0.0
}

change() { # <subject>
    git commit -q --allow-empty -m "$1"
}

release() { # <version> [change line ...], as gh-tools' release workflow tags it
    version=$1
    shift
    git tag -a "v$version" -m "v$version" -m "$(printf '%s\n' "$@")"
}

expect() { # <case> <version or nothing> [changelog line after "# Changelog" ...]
    name=$1 want=$2
    shift 2
    head=$(git rev-parse HEAD)
    status=0
    got=$(.github/scripts/record-release.sh 2>"$work/stderr") || status=$?
    if [ "$status" != 0 ]; then
        fail "$name: exited $status: $(tail -n 3 "$work/stderr")"
        return
    fi
    [ "$got" = "$want" ] || fail "$name: version '$got', want '$want'"
    if [ -z "$want" ]; then
        [ "$(git rev-parse HEAD)" = "$head" ] || fail "$name: made a commit"
        return
    fi
    [ -z "$(git status --porcelain)" ] || fail "$name: left uncommitted changes"
    [ "$(git log -1 --format=%s)" = "chore(release): $want" ] || fail "$name: wrong commit subject"
    printf 'name: LAN DHCP\nversion: "%s"\nschema:\n  version: str\n' "$want" |
        cmp -s - lan_dhcp/config.yaml || fail "$name: wrong config.yaml"
    entries=$(sed -n '/^## 1\.0\.0$/q; /^[#-]/p' lan_dhcp/CHANGELOG.md | tail -n +2)
    lines=$(printf '%s\n' "$@")
    [ "$entries" = "$lines" ] || fail "$name: changelog
$entries
want
$lines"
}

repo
change "docs: no release"
expect "no new release" ""
# The backticks and backslashes are the point: they must reach the changelog unchanged.
# shellcheck disable=SC2016
printf '%s\n' 'fix(app):  keep `seed`  and \back\slashes ' >"$work/titles/5"
echo "Rename the option" >"$work/titles/6"
change "fix: keep the seed (#5)"
change "Rename the option (#6)"
release 2.0.0 "PR #5: patch" "PR #6: major"
# shellcheck disable=SC2016
first='- Keep `seed` and \back\slashes (#5)'
expect "a release of two pull requests" 2.0.0 "## 2.0.0" "$first" "- Breaking: Rename the option (#6)"
expect "a second run" ""

change "fix(deps): update alpine"
release 2.0.1 "Commit $(git rev-parse --short=12 HEAD): patch"
change "feat: tagged by hand"
git tag -a v2.0.10 -m v2.0.10
change "fix: a pre-release"
git tag -a v2.1.0-rc.1 -m rc
expect "releases an interrupted run left out" 2.0.10 \
    "## 2.0.10" "- See the [release](https://github.com/lipkau/lan-dhcp/releases/tag/v2.0.10)." \
    "## 2.0.1" "- Update alpine" \
    "## 2.0.0" "$first" "- Breaking: Rename the option (#6)"

repo
change "fix: a pull request gh can't read"
release 1.0.1 "PR #404: patch"
if .github/scripts/record-release.sh >/dev/null 2>&1; then
    fail "an unreadable pull request: succeeded"
fi

repo
sed -i 's/1\.0\.0/1.0.5/' lan_dhcp/config.yaml
if .github/scripts/record-release.sh >/dev/null 2>&1; then
    fail "a version nobody released: succeeded"
fi

if [ "$failures" != 0 ]; then
    echo "$failures failed" >&2
    exit 1
fi
echo "record-release.sh: all cases pass"
