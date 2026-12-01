#!/usr/bin/env bash
# The version guard of run/restart: bash tests/test-update-path.sh
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
failures=0

check() {
    if [ "$2" -eq 0 ]; then printf "  ok   %s\n" "$1"
    else printf "  FAIL %s\n" "$1"; failures=$((failures + 1)); fi
}

FAKE="$WORK/bin"
mkdir -p "$FAKE"
# config mounts the database from $FAKE_PG_BIND when set (folded at a space, as compose does), else from volume $FAKE_PG_VOLUME.
# ps -a: $FAKE_IMAGES, other ps: $FAKE_RUNNING (default $FAKE_IMAGES), volumes: $FAKE_VOLUMES; $FAKE_FAIL fails.
# config --images: $FAKE_NEW_IMAGES. inspect of all containers answers $FAKE_CONTAINERS (name status restarts exit code).
# psql answers $FAKE_PSQL, and $FAKE_PSQL_AFTER_PULL once the images are pulled.
cat > "$FAKE/docker" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CALLS"
if [ -n "${FAKE_FAIL:-}" ]; then case "$*" in *"$FAKE_FAIL"*) : > "$CALLS.up-failed"; exit 1 ;; esac; fi
case "$*" in
    *"exec -T postgres psql"*) cat > /dev/null
        if [ -e "$CALLS.pulled" ]; then printf '%b' "${FAKE_PSQL_AFTER_PULL-${FAKE_PSQL:-}}"
        else printf '%b' "${FAKE_PSQL:-}"; fi ;;
    *"compose pull"*) : > "$CALLS.pulled" ;;
    *"inspect -f {{.Name}}"*) printf '%b' "${FAKE_CONTAINERS:-/backend running 0 0\n}" ;;
    inspect*) echo "${FAKE_BACKEND_STATE:-running healthy 0}" ;;
    *"compose config --images"*) printf '%s\n' ${FAKE_NEW_IMAGES:-} ;;
    *"compose ps -q backend"*) [ -e "$CALLS.up-failed" ] && [ -z "${FAKE_BACKEND_UP:-}" ] || echo backend-id ;;
    *"compose ps -a"*) printf '%s\n' ${FAKE_IMAGES:-} ;;
    *"compose ps"*) printf '%s\n' ${FAKE_RUNNING-${FAKE_IMAGES:-}} ;;
    *"compose config"*) printf 'name: onprem\nservices:\n  postgres:\n    image: postgres:17-alpine\n    volumes:\n      - source: %s\n        target: /var/lib/postgresql/data\n        type: %s\n  timescale:\n    volumes:\n      - source: timescaleData\n        target: /var/lib/postgresql/data\n        type: volume\nvolumes:\n  postgresData:\n    name: %s\n  timescaleData:\n    name: onprem_timescaleData\n' \
        "$(src="${FAKE_PG_BIND:-postgresData}"; printf '%s' "${src/ /$'\n'          }")" "$([ -n "${FAKE_PG_BIND:-}" ] && echo bind || echo volume)" "${FAKE_PG_VOLUME:-onprem_postgresData}" ;;
    "volume inspect "*) case " ${FAKE_VOLUMES:-} " in *" ${3:-} "*) ;; *) exit 1 ;; esac ;;
esac
exit 0
SH
# `backup` writes pg-$BACKUP_TS as migration/upgrade.sh does; $FAKE_ADMIN_DUMP is an admin's dump finishing meanwhile.
cat > "$FAKE/fake-make" <<'SH'
#!/usr/bin/env bash
printf 'make %s%s\n' "$*" "${UPDATE_FILES_PULLED:+ (files pulled)}" >> "$CALLS"
if [ "$1" = backup ]; then
    mkdir -p backups && echo dump > "backups/pg-${BACKUP_TS:-20990101-000000}.sql.gz"
    if [ -n "${FAKE_ADMIN_DUMP:-}" ]; then echo admin > "backups/$FAKE_ADMIN_DUMP"; fi
fi
SH
cat > "$FAKE/date" <<'SH'
#!/usr/bin/env bash
echo "${FAKE_DUMP_TIME:-20261126-120000}"
SH
# git: on a branch unless $FAKE_DETACHED; `pull` fails when $FAKE_GIT_FAIL is set.
cat > "$FAKE/git" <<'SH'
#!/usr/bin/env bash
printf 'git %s\n' "$*" >> "$CALLS"
case "$1" in
    rev-parse) if [ -n "${FAKE_NO_GIT:-}" ]; then echo "${FAKE_OUTER_REPO:-}"; else pwd -P; fi ;;
    symbolic-ref) [ -z "${FAKE_DETACHED:-}" ] ;;
    pull) [ -z "${FAKE_GIT_FAIL:-}" ] ;;
    describe) echo v2.1.0 ;;
esac
SH
chmod +x "$FAKE"/*
export CALLS="$WORK/calls"

setup() { # VERSION of the files
    rm -rf "$WORK/case"; mkdir -p "$WORK/case/scripts"
    cp "$ROOT/Makefile" "$ROOT/.env.example" "$WORK/case/"
    cp "$ROOT/scripts/env.sh" "$WORK/case/scripts/"
    printf '%s\n' "$1" > "$WORK/case/VERSION"
    printf 'ABSOLUTE_SERVER=cloud.example.com\nEMAIL_ENABLED=False\n' > "$WORK/case/.env"
    cp "$WORK/case/.env" "$WORK/env.before"
    : > "$CALLS"; rm -f "$CALLS.pulled" "$CALLS.up-failed"
    cd "$WORK/case" || exit 1
}

img() { printf 'ghcr.io/wirenboard/on-premise/wbc-%s:%s ' backend "$1" frontend "$1"; }

echo "run, restart and run-no-cert-check refuse while another version runs"
for target in run restart run-no-cert-check; do
    setup 2.1.0
    out="$(PATH="$FAKE:$PATH" FAKE_IMAGES="$(img 2.0.1) redis:7.4.12" make "$target" 2>&1)"; rc=$?
    check "make $target exits non-zero" "$([ $rc -ne 0 ] && echo 0 || echo 1)"
    check "make $target names both versions and make update" \
        "$(printf '%s' "$out" | tr '\n' ' ' | grep -q '2\.0\.1.*2\.1\.0.*make update'; echo $?)"
    check "make $target neither stops nor starts containers" \
        "$(grep -Eq 'compose (up|down)' "$CALLS" && echo 1 || echo 0)"
    check "make $target leaves .env alone" "$(cmp -s .env "$WORK/env.before"; echo $?)"
done

echo
echo "the version guard"
setup 2.1.0
PATH="$FAKE:$PATH" FAKE_IMAGES="$(img 2.1.0)" make check-running-version >/dev/null 2>&1
check "passes the stack of the files' version" $?
setup 2.1.0
PATH="$FAKE:$PATH" FAKE_IMAGES="$(img 2.1.0) ghcr.io/wirenboard/on-premise/wbc-timescale-guard:pg17.11-ts2.30.2" \
    make check-running-version >/dev/null 2>&1
check "the one-shot wbc-timescale-guard, tagged after Timescale, is not a version" $?
setup 2.1.0
PATH="$FAKE:$PATH" FAKE_IMAGES="$(img 2.1.0) ghcr.io/wirenboard/on-premise/wbc-timescale-guard:17.11-ts2.30.2" \
    make check-running-version >/dev/null 2>&1
check "nor is a guard tag that starts with a digit" $?
setup 2.1.0
PATH="$FAKE:$PATH" FAKE_IMAGES="$(img 2.1.0)" FAKE_RUNNING="" make check-running-version >/dev/null 2>&1
check "passes a stopped stack of the files' version" $?
setup 2.1.0
PATH="$FAKE:$PATH" FAKE_IMAGES="" make check-running-version >/dev/null 2>&1
check "passes a fresh installation: no containers, no database volume" $?
setup 2.1.0
out="$(PATH="$FAKE:$PATH" FAKE_IMAGES="" FAKE_VOLUMES="onprem_postgresData" make check-running-version 2>&1)"; rc=$?
check "refuses a database with no containers and no record of the version that ran" \
    "$([ $rc -ne 0 ] && echo 0 || echo 1)"
check "tells to start the previous version with its files, then make update" \
    "$(printf '%s' "$out" | tr '\n' ' ' | grep -q 'git checkout.*make run.*make update'; echo $?)"
check "with no made-up version in the command" "$(printf '%s' "$out" | grep -q '<previous>' && echo 1 || echo 0)"
setup 2.1.0
out="$(PATH="$FAKE:$PATH" FAKE_IMAGES="" FAKE_PG_VOLUME=customer_pgdata FAKE_VOLUMES="customer_pgdata" \
    make check-running-version 2>&1)"; rc=$?
check "finds the database volume renamed in an override" "$([ $rc -ne 0 ] && echo 0 || echo 1)"
setup 2.1.0
mkdir -p "$WORK/my pg" "$WORK/pg-locked" "$WORK/pg-empty" && touch "$WORK/my pg/PG_VERSION"
out="$(PATH="$FAKE:$PATH" FAKE_IMAGES="" FAKE_PG_BIND="$WORK/my pg" make check-running-version 2>&1)"; rc=$?
check "finds a database in a host directory mounted by an override, its path folded by compose" \
    "$([ $rc -ne 0 ] && printf '%s' "$out" | grep -qF "($WORK/my pg)" && echo 0 || echo 1)"
chmod 000 "$WORK/pg-locked"
PATH="$FAKE:$PATH" FAKE_IMAGES="" FAKE_PG_BIND="$WORK/pg-locked" make check-running-version >/dev/null 2>&1; rc=$?
chmod 755 "$WORK/pg-locked"
check "and in one only postgres can read" "$([ $rc -ne 0 ] && echo 0 || echo 1)"
PATH="$FAKE:$PATH" FAKE_IMAGES="" FAKE_PG_BIND="$WORK/pg-empty" make check-running-version >/dev/null 2>&1
check "passes an empty host directory, a fresh installation" $?
PATH="$FAKE:$PATH" FAKE_IMAGES="" FAKE_PG_BIND="$WORK/pg-none" FAKE_VOLUMES="onprem_postgresData" \
    make check-running-version >/dev/null 2>&1
check "and a missing one, whatever volumes are left" $?
setup 2.1.0
printf '2.0.1\n' > .last-run-version
out="$(PATH="$FAKE:$PATH" FAKE_IMAGES="" FAKE_VOLUMES="onprem_postgresData" make check-running-version 2>&1)"; rc=$?
check "refuses a database whose last run was another version" "$([ $rc -ne 0 ] && echo 0 || echo 1)"
check "names the version that ran last and the files' version" \
    "$(printf '%s' "$out" | tr '\n' ' ' | grep -q '2\.0\.1.*2\.1\.0'; echo $?)"
setup 2.1.0
printf '2.1.0\n' > .last-run-version
PATH="$FAKE:$PATH" FAKE_IMAGES="" FAKE_VOLUMES="onprem_postgresData" make check-running-version >/dev/null 2>&1
check "passes a database whose last run was the files' version" $?
setup 2.1.0
out="$(PATH="$FAKE:$PATH" FAKE_IMAGES="$(img 2.0.1)" FAKE_RUNNING="" make check-running-version 2>&1)"; rc=$?
check "refuses a stopped stack of another version" "$([ $rc -ne 0 ] && echo 0 || echo 1)"
check "tells to start the stopped stack with its own files before make update" \
    "$(printf '%s' "$out" | grep -qF 'git checkout v2.0.1 && make run && git checkout - && make update'; echo $?)"
setup 2.1.0
out="$(PATH="$FAKE:$PATH" FAKE_IMAGES="$(img 2.0.1-testing)" FAKE_RUNNING="" make check-running-version 2>&1)"
check "names the release tag, not a -testing one" \
    "$(printf '%s' "$out" | grep -qF 'git checkout v2.0.1 &&'; echo $?)"
setup 2.1.0
PATH="$FAKE:$PATH" FAKE_IMAGES="redis:7.4.12 grafana/grafana:12.4.14" make check-running-version >/dev/null 2>&1
check "ignores images that are not wbc-*" $?
setup 2.1.0
check "refuses a stack with mixed versions" "$(PATH="$FAKE:$PATH" \
    FAKE_IMAGES="$(img 2.1.0) ghcr.io/wirenboard/on-premise/wbc-webssh:2.0.1" \
    make check-running-version >/dev/null 2>&1 && echo 1 || echo 0)"
setup 2.1.0-testing
check "refuses a release stack under -testing files (a redeploy is make update)" \
    "$(PATH="$FAKE:$PATH" FAKE_IMAGES="$(img 2.1.0)" make check-running-version >/dev/null 2>&1 && echo 1 || echo 0)"

echo
echo "a start records its version"
for target in run run-no-cert-check restart; do
    setup 2.1.0
    PATH="$FAKE:$PATH" make "$target" MAKE=true >/dev/null 2>&1
    check "make $target records the version it started" \
        "$([ "$(cat .last-run-version 2>/dev/null)" = 2.1.0 ] && echo 0 || echo 1)"
done
setup 2.1.0
printf '#!/usr/bin/env bash\nexit 1\n' > "$WORK/case/docker"; chmod +x "$WORK/case/docker"
PATH="$WORK/case:$FAKE:$PATH" make run MAKE=true >/dev/null 2>&1
check "a failed start records nothing" "$([ -e .last-run-version ] && echo 1 || echo 0)"
check "the record is ignored by git" \
    "$(git -C "$ROOT" check-ignore -q .last-run-version; echo $?)"

echo
echo "make stop keeps the containers for the version guard"
setup 2.1.0
PATH="$FAKE:$PATH" FAKE_IMAGES="$(img 2.0.1)" FAKE_RUNNING="" make stop >/dev/null 2>&1
check "stops the services without removing them" \
    "$(grep -q 'compose stop' "$CALLS" && ! grep -q 'compose down' "$CALLS"; echo $?)"
setup 2.1.0
PATH="$FAKE:$PATH" FAKE_RUNNING="minio-id minio-client-id" make stop >/dev/null 2>&1
check "also stops what is left running: the 2.0.x MinIO the files no longer list" \
    "$(grep -qx 'stop minio-id minio-client-id' "$CALLS"; echo $?)"

echo
if [ "$failures" -eq 0 ]; then echo "all checks passed"; else echo "$failures check(s) failed"; exit 1; fi
