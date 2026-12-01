#!/usr/bin/env bash
# The CHANGELOG step of Start Release: bash tests/test-changelog-section.sh
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
failures=0

check() {
    if [ "$2" -eq 0 ]; then printf "  ok   %s\n" "$1"
    else printf "  FAIL %s\n" "$1"; failures=$((failures + 1)); fi
}

run() { # CHANGELOG.md content -> the file after the step, for 2.1.0 on 2026-12-01
    rm -rf "$WORK/case"; mkdir -p "$WORK/case"
    printf '%b' "$1" > "$WORK/case/CHANGELOG.md"
    printf '%b' "$1" > "$WORK/case/CHANGELOG_EN.md"
    (cd "$WORK/case" && NEW_VERSION=2.1.0 CHANGELOG_SECTION=Fixed CHANGELOG_ENTRY="Исправлено то" \
        CHANGELOG_ENTRY_EN="Fixed that" RELEASE_DATE=2026-12-01 \
        python3 -I "$ROOT/.github/scripts/changelog_section.py" >/dev/null)
    cat "$WORK/case/CHANGELOG.md"
}

echo "Start Release and the CHANGELOG"
out="$(run '# Changelog\n\n## [2.1.0]\n\n### Fixed\n\n- written by hand\n\n## [2.0.1] - 2026-09-30\n')"
check "a section written by hand gets the release date" \
    "$(printf '%s' "$out" | grep -qx '## \[2.1.0\] - 2026-12-01'; echo $?)"
check "and keeps its entries, with no TODO section added" \
    "$(printf '%s' "$out" | grep -q 'written by hand' && [ "$(printf '%s' "$out" | grep -c '^## \[2.1.0\]')" -eq 1 ]; echo $?)"
check "and the older section is left alone" \
    "$(printf '%s' "$out" | grep -qx '## \[2.0.1\] - 2026-09-30'; echo $?)"

out="$(run '# Changelog\n\n## [2.1.0] - 2026-11-27\n\n- x\n')"
check "a dated section is redated, not duplicated" \
    "$(printf '%s' "$out" | grep -qx '## \[2.1.0\] - 2026-12-01' && [ "$(printf '%s' "$out" | grep -c '^## \[2.1.0\]')" -eq 1 ]; echo $?)"

out="$(run '# Changelog\n\n## [2.0.1] - 2026-09-30\n\n- y\n')"
check "no section: one is added above the previous release, under the RU heading" \
    "$(printf '%s' "$out" | tr '\n' '|' | grep -q '## \[2.1.0\] - 2026-12-01||### Исправлено||- Исправлено то||## \[2.0.1\]'; echo $?)"
check "and the English file gets the English entry" \
    "$(grep -q '^- Fixed that$' "$WORK/case/CHANGELOG_EN.md"; echo $?)"

out="$(run '# Changelog\n\n## [2.1.10] - 2026-12-20\n')"
check "2.1.10 is not taken for 2.1.0" "$([ "$(printf '%s' "$out" | grep -c '^## \[2.1.0\]')" -eq 1 ] && printf '%s' "$out" | grep -qx '## \[2.1.10\] - 2026-12-20'; echo $?)"

echo
if [ "$failures" -eq 0 ]; then echo "all checks passed"; else echo "$failures check(s) failed"; exit 1; fi
