#!/bin/bash
# modules.sha256 (the checksums of the published kernel modules) and the
# scripts that keep it: lint-pins and kernel-release.
set -uo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/gu-pins.XXXXXX")
pins="$REPO/modules.sha256"
out="$tmp/out.txt"
h1=$(printf 'a%.0s' $(seq 1 64))
h2=$(printf 'b%.0s' $(seq 1 64))

echo "pins: the repository's list"
assert_rc "lint-pins accepts modules.sha256" 0 "$REPO/scripts/lint-pins"
assert_rc "and it has what a release needs" 0 "$REPO/scripts/lint-pins" --release

echo "pins: what lint-pins refuses"
list() { printf '# a comment\n\n%s\n' "$@" >"$tmp/list"; }
list "$h1  gpu_unlock-$MV-6.18.58-Unraid.ko" "$h2  gpu_unlock-$MV-6.18.60-Unraid.ko"
assert_rc "a well-formed list passes" 0 "$REPO/scripts/lint-pins" "$tmp/list"
list "$h1  gpu_unlock-$MV-6.18.60-Unraid.ko" "$h2  gpu_unlock-$MV-6.18.58-Unraid.ko"
assert_rc "lines out of kernel order" 1 "$REPO/scripts/lint-pins" "$tmp/list"
list "$h1  gpu_unlock-$MV-6.18.58-Unraid.ko" "$h2  gpu_unlock-$MV-6.18.58-Unraid.ko"
assert_rc "a kernel listed twice" 1 "$REPO/scripts/lint-pins" "$tmp/list"
list "$h1  gpu_unlock-0.0.1-6.18.58-Unraid.ko"
assert_rc "a module of another gpu_unlock version" 1 "$REPO/scripts/lint-pins" "$tmp/list"
list "${h1%a}  gpu_unlock-$MV-6.18.58-Unraid.ko"
assert_rc "a SHA-256 that is too short" 1 "$REPO/scripts/lint-pins" "$tmp/list"
list "${h1%a}A  gpu_unlock-$MV-6.18.58-Unraid.ko"
assert_rc "an upper-case SHA-256" 1 "$REPO/scripts/lint-pins" "$tmp/list"
list "$h1 gpu_unlock-$MV-6.18.58-Unraid.ko"
assert_rc "one space instead of two" 1 "$REPO/scripts/lint-pins" "$tmp/list"
list "$h1  gpu_unlock-$MV-6.18.58-Unraid.ko.sha256"
assert_rc "a name that is not a module" 1 "$REPO/scripts/lint-pins" "$tmp/list"
list "$h1  gpu_unlock-$MV-6.18.58.ko"
assert_rc "a kernel that is not an Unraid kernel" 1 "$REPO/scripts/lint-pins" "$tmp/list"
printf '%s  gpu_unlock-%s-6.18.58-Unraid.ko\r\n' "$h1" "$MV" >"$tmp/list"
assert_rc "CR line endings" 1 "$REPO/scripts/lint-pins" "$tmp/list"
printf '# nothing yet\n' >"$tmp/list"
assert_rc "an empty list is well formed" 0 "$REPO/scripts/lint-pins" "$tmp/list"
assert_rc "but not enough for a release" 1 "$REPO/scripts/lint-pins" --release "$tmp/list"
# Every kernel in kernels.txt but the last one.
last=$(sed 's/#.*//' "$REPO/kernels.txt" | tr -d ' \t' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+-Unraid$' | tail -n 1)
grep -v -- "-$last\.ko\$" "$pins" >"$tmp/list"
assert_rc "a list without a kernels.txt kernel is well formed" 0 "$REPO/scripts/lint-pins" "$tmp/list"
"$REPO/scripts/lint-pins" --release "$tmp/list" >"$out" 2>&1
assert_rc "but a release needs that kernel" 1 "$REPO/scripts/lint-pins" --release "$tmp/list"
assert_grep "and the message names it" "kernels.txt lists $last" "$out"

echo "pins: the plugin reads the list the way the lint defines it"
setup_root
export GU_KVER=6.18.58-Unraid
cp "$pins" "$PINS"
ctl status --json >"$out" 2>/dev/null
assert_grep "a kernel in the repository's list is fetchable" '"module_pinned":true' "$out"
want=$(awk -v n="gpu_unlock-$MV-6.18.58-Unraid.ko" '$2 == n { print $1 }' "$pins")
got=$(bash -c ". '$ROOT/usr/local/emhttp/plugins/gpu-unlock/scripts/lib.sh'; pinned_sha256 6.18.58-Unraid")
assert "pinned_sha256 returns the listed value" test -n "$want" -a "$got" = "$want"
got=$(bash -c ". '$ROOT/usr/local/emhttp/plugins/gpu-unlock/scripts/lib.sh'; pinned_sha256 6.18.5-Unraid")
assert "a kernel whose name is a prefix of a listed one is not listed" test -z "$got"
printf '# %s  gpu_unlock-%s-6.18.77-Unraid.ko\n' "$h1" "$MV" >>"$PINS"
got=$(bash -c ". '$ROOT/usr/local/emhttp/plugins/gpu-unlock/scripts/lib.sh'; pinned_sha256 6.18.77-Unraid")
assert "a commented-out line lists nothing" test -z "$got"
rm -f "$PINS"
ctl status --json >"$out" 2>/dev/null
assert_grep "without the list nothing is fetchable" '"module_pinned":false' "$out"
assert_rc "and a fetch is refused" 2 ctl fetch
rm -rf "$ROOT"

echo "pins: kernel-release"
cp "$REPO/CHANGELOG.md" "$tmp/CHANGELOG.md"
first=$(grep -m1 '^## \[' "$tmp/CHANGELOG.md")
tag=$("$REPO/scripts/kernel-release" --latest v1.2.3 --date 2027-01-02 --changelog "$tmp/CHANGELOG.md" 6.18.70-Unraid 6.18.71-Unraid)
assert "the next patch version is the tag" test "$tag" = v1.2.4
assert "its section is the first one" test "$(grep -m1 '^## \[' "$tmp/CHANGELOG.md")" = '## [1.2.4] - 2027-01-02'
assert_grep "it names the first kernel" '^- Unraid kernel 6.18.70-Unraid: ' "$tmp/CHANGELOG.md"
assert_grep "and the second" '^- Unraid kernel 6.18.71-Unraid: ' "$tmp/CHANGELOG.md"
assert "the earlier sections follow unchanged" bash -c "awk '/^## \\[/{n++} n>=2' '$tmp/CHANGELOG.md' | cmp -s - <(awk '/^## \\[/{n++} n>=1' '$REPO/CHANGELOG.md')"
assert "the section the previous release had comes next" test "$(grep '^## \[' "$tmp/CHANGELOG.md" | sed -n 2p)" = "$first"
assert "the text before the first section is unchanged" bash -c "cmp -s <(awk '/^## \\[/{exit} {print}' '$tmp/CHANGELOG.md') <(awk '/^## \\[/{exit} {print}' '$REPO/CHANGELOG.md')"
# What the release workflow extracts as the release notes, and what the plg shows.
notes=$(awk -v v=1.2.4 '/^## \[/{p = index($0, "[" v "]") > 0} p' "$tmp/CHANGELOG.md")
assert "the release notes are that section" bash -c "printf '%s' \"\$1\" | grep -q '6.18.71-Unraid'" _ "$notes"
assert_rc "the same version twice is refused" 1 "$REPO/scripts/kernel-release" --latest v1.2.3 --changelog "$tmp/CHANGELOG.md" 6.18.72-Unraid
assert_rc "no kernel is refused" 1 "$REPO/scripts/kernel-release" --latest v1.2.3 --changelog "$tmp/CHANGELOG.md"
assert_rc "a pre-release tag is refused" 1 "$REPO/scripts/kernel-release" --latest v1.2.3-beta.1 --changelog "$tmp/CHANGELOG.md" 6.18.72-Unraid
assert_rc "something that is not a kernel is refused" 1 "$REPO/scripts/kernel-release" --latest v1.2.4 --changelog "$tmp/CHANGELOG.md" '6.18.72; rm -rf /'

rm -rf "$tmp"
finish
