#!/usr/bin/env bash
# upgrade.sh under METRICS_ENABLED: the secrets check, the orphan list and the
# profile sync. docker is a stub that records its calls.
#
#     bash migration/tests/test-upgrade-metrics.sh
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
failures=0
check() {
    if [ "$2" -eq 0 ]; then printf "  ok   %s\n" "$1"
    else printf "  FAIL %s\n" "$1"; failures=$((failures + 1)); fi
}

setup() {
    rm -rf "$WORK/case"; mkdir -p "$WORK/case/scripts" "$WORK/case/migration" "$WORK/bin"
    cp "$ROOT/Makefile" "$ROOT/.env.example" "$ROOT/VERSION" "$WORK/case/"
    cp "$ROOT/scripts/env.sh" "$WORK/case/scripts/"
    cp "$ROOT/migration/"*.sh "$WORK/case/migration/"
    mkdir -p "$WORK/case/jwt"; printf '#!/bin/sh\nexit 0\n' > "$WORK/case/jwt/update_keys.sh"
    # A metrics volume exists and every other docker call succeeds silently.
    cat > "$WORK/bin/docker" <<'STUB'
#!/usr/bin/env bash
echo "docker $*" >> "$STUB_LOG"
exit 0
STUB
    chmod +x "$WORK/bin/docker"
    : > "$WORK/calls.log"
    cd "$WORK/case" || exit 1
}
run_check() { # runs check_upgrade only, returns its output
    STUB_LOG="$WORK/calls.log" PATH="$WORK/bin:$PATH" bash -c \
        '. ./migration/upgrade.sh; check_upgrade' ./migration/runner 2>&1 </dev/null
}
export STUB_LOG="$WORK/calls.log"

# A rolled-back 2.x .env without metrics passwords next to an existing volume.
base_env() { printf 'ABSOLUTE_SERVER=cloud.example.com\nEMAIL_ENABLED=False\n'; }

setup; base_env > .env
out="$(run_check)"
check "metrics on: missing passwords + existing volume stop the check" \
    "$(printf '%s' "$out" | grep -q "metrics store volume"; echo $?)"

for off in False false off 0; do
    setup; { base_env; echo "METRICS_ENABLED=$off"; } > .env
    out="$(run_check)"
    check "METRICS_ENABLED=$off: the volume check does not ask for passwords" \
        "$(printf '%s' "$out" | grep -q "metrics store volume"; echo $((1 - $?)))"
    check "METRICS_ENABLED=$off: no passwords were generated" \
        "$(grep -q '^TIMESCALE_PASSWORD=' .env; echo $((1 - $?)))"
done

# COMPOSE_PROFILES follows the flag after the configuration step.
full_env() { grep -v '^#' "$ROOT/.env.example" | grep .; }
setup; { full_env; echo "METRICS_ENABLED=False"; } > .env
run_check >/dev/null
check "off: COMPOSE_PROFILES is written empty" "$(grep -qx 'COMPOSE_PROFILES=' .env; echo $?)"
setup; { full_env; printf 'TIMESCALE_PASSWORD=a\nTELEGRAF_TIMESCALE_PASSWORD=b\nGRAFANA_TIMESCALE_PASSWORD=c\n'; } > .env
run_check >/dev/null
check "on: COMPOSE_PROFILES=metrics is written" "$(grep -qx 'COMPOSE_PROFILES=metrics' .env; echo $?)"

# The orphan list must see the metrics services, or a running timescale would be
# removed as a 1.x leftover when metrics are switched off.
check "orphans are matched against all profiles" \
    "$(grep -q "compose --profile '\*' config --services" "$ROOT/migration/upgrade.sh"; echo $?)"
check "metrics services are stopped by name after up when off" \
    "$(grep -q 'make stop-metrics-if-disabled' "$ROOT/migration/upgrade.sh"; echo $?)"

[ "$failures" -eq 0 ] && echo "all passed" || { echo "$failures failed"; exit 1; }
