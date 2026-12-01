#!/usr/bin/env bash
# make update and the version guard of run/restart: bash tests/test-update-path.sh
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
    rm -rf "$WORK/case"; mkdir -p "$WORK/case/scripts" "$WORK/case/upgrade/2.1.0"
    cp "$ROOT/Makefile" "$ROOT/.env.example" "$WORK/case/"
    cp "$ROOT/scripts/env.sh" "$ROOT/scripts/update.sh" "$WORK/case/scripts/"
    cp "$ROOT/upgrade/2.1.0/logins-differ-only-by-case.sql" "$WORK/case/upgrade/2.1.0/"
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
echo "make update from 2.0.1"
# Line of the first call matching $1 in the log, 0 when there is none.
at() { grep -n -m1 -e "$1" "$CALLS" | cut -d: -f1 | grep . || echo 0; }
in_order() { # patterns in the order the calls must come
    local prev=0 n
    for p in "$@"; do
        n="$(at "$p")"
        [ "$n" -gt "$prev" ] || return 1
        prev="$n"
    done
}
update() { PATH="$FAKE:$PATH" UPDATE_FILES_PULLED=1 SERVICES_SETTLE=0 make update MAKE="$FAKE/fake-make" 2>&1; }
first_pass() { PATH="$FAKE:$PATH" make update MAKE="$FAKE/fake-make" 2>&1; }

setup 2.1.0
out="$(first_pass)"; rc=$?
check "on a branch: git pull --ff-only, then make update of the pulled files" \
    "$([ $rc -eq 0 ] && in_order 'git pull --ff-only' 'make update (files pulled)'; echo $?)"
check "and nothing else in the first pass" "$(grep -Eq 'compose (pull|down|up)|make backup' "$CALLS" && echo 1 || echo 0)"
setup 2.1.0
out="$(FAKE_GIT_FAIL=1 first_pass)"; rc=$?
check "a failed git pull stops the update" "$([ $rc -ne 0 ] && echo 0 || echo 1)"
check "before any change" "$(grep -Eq 'make update|compose|make backup' "$CALLS" && echo 1 || echo 0)"
setup 2.1.0
out="$(FAKE_DETACHED=1 first_pass)"; rc=$?
check "a checked-out tag: no git pull, updates to the tag" \
    "$([ $rc -eq 0 ] && ! grep -q 'git pull' "$CALLS" && grep -q 'make update (files pulled)' "$CALLS"; echo $?)"

setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.1)" update)"; rc=$?
check "exits zero" $rc
check "checks logins, then env, certs, pull, backup, stop, Grafana duplicates, start, metrics schema" \
    "$(in_order 'exec -T postgres psql' 'make generate-env' 'make check-certs' 'compose pull' 'make backup' \
        'compose down --remove-orphans' 'delete_duplicate_grafana_orgs --apply' \
        'compose up -d --build --remove-orphans' 'inspect' \
        'make check-metrics-schema'; echo $?)"
check "checks the logins again right before the stop" \
    "$([ "$(grep -c 'exec -T postgres psql' "$CALLS")" -eq 2 ] &&
       [ "$(grep -n 'exec -T postgres psql' "$CALLS" | tail -1 | cut -d: -f1)" -gt "$(at 'make backup')" ] &&
       [ "$(grep -n 'exec -T postgres psql' "$CALLS" | tail -1 | cut -d: -f1)" -lt "$(at 'compose down')" ] && echo 0 || echo 1)"
check "shows the Grafana cleanup plan before applying it" \
    "$(in_order 'manage.py delete_duplicate_grafana_orgs$' 'delete_duplicate_grafana_orgs --apply'; echo $?)"
check "prunes images" "$(in_order 'compose down' 'image prune -f' 'compose up -d --build'; echo $?)"
check "leaves the stopped containers of other projects alone" "$(grep -q 'container prune' "$CALLS" && echo 1 || echo 0)"
check "refuses 1.x before anything else" "$(in_order 'make check-not-1x' 'compose ps'; echo $?)"
check "removes Grafana duplicates with the new backend image alone, its database and Grafana up" \
    "$(in_order 'compose up -d --wait postgres clients-grafana' \
        'compose run --rm --no-deps backend uv run --no-dev ./manage.py delete_duplicate_grafana_orgs --apply'; echo $?)"
check "records the version it started" "$([ "$(cat .last-run-version 2>/dev/null)" = 2.1.0 ] && echo 0 || echo 1)"

setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.1)" FAKE_PSQL='5 Admin\n6 admin\n' update)"; rc=$?
check "refuses logins that differ only by case" "$([ $rc -ne 0 ] && echo 0 || echo 1)"
check "lists them" "$(printf '%s' "$out" | grep -qx '6 admin'; echo $?)"
check "before any change" "$(grep -Eq 'make (generate-env|backup)|compose (pull|down|up)' "$CALLS" && echo 1 || echo 0)"

setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.1)" FAKE_FAIL='exec -T postgres' update)"; rc=$?
check "refuses when the login check cannot run" "$([ $rc -ne 0 ] && echo 0 || echo 1)"
check "and changes nothing" "$(grep -Eq 'make (generate-env|backup)|compose (pull|down|up)' "$CALLS" && echo 1 || echo 0)"

setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.1)" FAKE_FAIL='compose pull' update)"; rc=$?
check "a failed pull fails the update" "$([ $rc -ne 0 ] && echo 0 || echo 1)"
check "and leaves 2.0.1 running, with no dump taken" "$(grep -Eq 'compose (down|up)|make backup' "$CALLS" && echo 1 || echo 0)"

setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.1)" FAKE_PSQL_AFTER_PULL='5 Admin\n6 admin\n' update)"; rc=$?
check "refuses a pair of logins created while the images were pulling" "$([ $rc -ne 0 ] && echo 0 || echo 1)"
check "and leaves 2.0.1 running" "$(grep -Eq 'compose (down|up)' "$CALLS" && echo 1 || echo 0)"

setup 2.1.0
mkdir backups
for t in 20261101-000000 20261102-000000; do : > "backups/pg-$t.sql.gz"; done
for t in 20261103-000000 20261104-000000 20261105-000000; do : > "backups/pg-update-2.0.1-$t.sql.gz"; done
: > backups/keep-me.txt
out="$(FAKE_IMAGES="$(img 2.0.1)" FAKE_DUMP_TIME=20261126-130000 update)"; rc=$?
check "names its dump after the version it holds and keeps the last 3 of that version" \
    "$([ "$(find backups -maxdepth 1 -type f -exec basename {} \; | sort | tr '\n' ' ')" = "keep-me.txt pg-20261101-000000.sql.gz pg-20261102-000000.sql.gz pg-update-2.0.1-20261104-000000.sql.gz pg-update-2.0.1-20261105-000000.sql.gz pg-update-2.0.1-20261126-130000.sql.gz " ] && echo 0 || echo 1)"
check "and leaves the dumps of make backup alone" "$([ -e backups/pg-20261101-000000.sql.gz ] && echo 0 || echo 1)"
printf '2.1.0\n' > VERSION
for t in 20261127-100000 20261127-110000 20261127-120000 20261127-130000; do
    FAKE_IMAGES="$(img 2.1.0-testing)" FAKE_DUMP_TIME=$t update >/dev/null
done
FAKE_IMAGES="$(img 2.1.0)" FAKE_DUMP_TIME=20261128-100000 update >/dev/null
check "the release keeps its fresh dump next to the dumps of its -testing builds" \
    "$([ -s backups/pg-update-2.1.0-20261128-100000.sql.gz ] && [ "$(find backups -maxdepth 1 -name 'pg-update-2.1.0-testing-*' | wc -l | tr -d ' ')" -eq 3 ] && echo 0 || echo 1)"
check "rebuilds of the new version keep the last dump of the old one" \
    "$([ -e backups/pg-update-2.0.1-20261126-130000.sql.gz ] && [ "$(find backups -maxdepth 1 -name 'pg-update-2.1.0-testing-*' | wc -l | tr -d ' ')" -eq 3 ] && echo 0 || echo 1)"

setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.1)" FAKE_DUMP_TIME=20261126-130000 FAKE_ADMIN_DUMP=pg-20261126-130005.sql.gz update)"
check "an admin's dump finishing at the same time is neither renamed nor taken for the update's" \
    "$([ "$(cat backups/pg-20261126-130005.sql.gz)" = admin ] && [ "$(cat backups/pg-update-2.0.1-20261126-130000.sql.gz)" = dump ] && echo 0 || echo 1)"

setup 2.1.0
cat > "$WORK/no-dump-make" <<'SH'
#!/usr/bin/env bash
printf 'make %s\n' "$*" >> "$CALLS"
SH
chmod +x "$WORK/no-dump-make"
out="$(PATH="$FAKE:$PATH" UPDATE_FILES_PULLED=1 FAKE_IMAGES="$(img 2.0.1)" make update MAKE="$WORK/no-dump-make" 2>&1)"; rc=$?
check "a backup that wrote no dump stops the update" \
    "$([ $rc -ne 0 ] && ! grep -Eq 'compose (down|up)' "$CALLS" && printf '%s' "$out" | grep -q 'dump was not written'; echo $?)"

setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.1)" FAKE_FAIL='delete_duplicate_grafana_orgs' update)"; rc=$?
check "goes on when the Grafana cleanup fails" "$rc"
check "and tells how to run it later" "$(printf '%s' "$out" | grep -q 'delete_duplicate_grafana_orgs \[--apply\]'; echo $?)"

setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.1)" FAKE_FAIL='up -d --build' FAKE_BACKEND_UP=1 update)"; rc=$?
check "an up that gives up on services waiting for a migrating backend waits for it, then starts them" \
    "$([ $rc -eq 0 ] && in_order 'up -d --build' 'inspect' 'compose up -d --remove-orphans' 'make check-metrics-schema'; echo $?)"
setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.1)" FAKE_FAIL='up -d --build' update)"; rc=$?
check "a failed start fails the update" "$([ $rc -ne 0 ] && echo 0 || echo 1)"
check "and names the dump to roll back to" "$(printf '%s' "$out" | grep -q 'backups/pg-update-2.0.1-20261126-120000.sql.gz'; echo $?)"
check "and tells to start the new containers with make run, which make update refuses" \
    "$(printf '%s' "$out" | grep -q "fix the cause and start them with 'make run'"; echo $?)"
check "records no version" "$([ -e .last-run-version ] && echo 1 || echo 0)"

setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.1)" FAKE_BACKEND_STATE='restarting unhealthy 2' update)"; rc=$?
check "a backend that restarts, e.g. on a failed migration, fails the update" "$([ $rc -ne 0 ] && echo 0 || echo 1)"
check "with no success line and no version recorded" \
    "$(printf '%s' "$out" | grep -q 'The cloud runs' || [ -e .last-run-version ] && echo 1 || echo 0)"
check "and tells to fix the cause and run make update again" "$(printf '%s' "$out" | grep -q "run 'make update' again"; echo $?)"
setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.1)" FAKE_BACKEND_STATE='running unhealthy 0' BACKEND_WAIT=0 update)"; rc=$?
check "a backend still migrating when the wait ends fails the update with no version recorded" \
    "$([ $rc -ne 0 ] && [ ! -e .last-run-version ] && echo 0 || echo 1)"
check "and tells not to run make update while it migrates" \
    "$(printf '%s' "$out" | grep -q "do not run 'make update' until it ends"; echo $?)"

setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.1)" FAKE_CONTAINERS='/backend running 0 0\n/frontend restarting 3 1\n/worker running 2 0\n/branding-init exited 0 0\n' update)"; rc=$?
check "a service crashing next to a healthy backend fails the update" "$([ $rc -ne 0 ] && echo 0 || echo 1)"
check "and names the crashing ones, not the finished one-shot" \
    "$(printf '%s' "$out" | grep -q 'unhealthy or crash: frontend worker\.' && ! printf '%s' "$out" | grep -q 'branding-init'; echo $?)"
check "with no success line" "$(printf '%s' "$out" | grep -q 'The cloud runs' && echo 1 || echo 0)"
setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.1)" FAKE_CONTAINERS='/backend running 0 0\n/timescale-init exited 0 1\n' update)"; rc=$?
check "a one-shot that failed fails the update" "$([ $rc -ne 0 ] && printf '%s' "$out" | grep -q 'crash: timescale-init'; echo $?)"
setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.1)" FAKE_CONTAINERS='/backend running 0 0 healthy\n/frontend running 0 0 unhealthy\n/worker created 0 0\n' update)"; rc=$?
check "an unhealthy service or one left created fails the update" \
    "$([ $rc -ne 0 ] && printf '%s' "$out" | grep -q 'crash: frontend worker'; echo $?)"
setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.1)" FAKE_CONTAINERS='/backend running 0 0\n/timescale-init exited 0 0\n' update)"; rc=$?
check "finished one-shots and running services pass" "$rc"

setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.1) redis:7.4.12" FAKE_NEW_IMAGES="$(img 2.1.0) redis:7.4.12" update)"; rc=$?
check "removes the images of the version it updated from once the new one runs" \
    "$([ $rc -eq 0 ] && in_order 'make check-metrics-schema' 'rmi .*wbc-backend:2.0.1' &&
       grep 'rmi' "$CALLS" | grep -q 'wbc-frontend:2.0.1'; echo $?)"
check "and keeps the images the new version still lists" \
    "$(grep 'rmi' "$CALLS" | grep -Eq 'redis|:2\.1\.0' && echo 1 || echo 0)"
setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.1)" FAKE_NEW_IMAGES="$(img 2.1.0)" FAKE_BACKEND_STATE='running starting 2' update)"; rc=$?
check "a failed update keeps them for a rollback" "$([ $rc -ne 0 ] && ! grep -q 'rmi' "$CALLS"; echo $?)"
setup 2.1.0
FAKE_IMAGES="$(img 2.0.1)" FAKE_NEW_IMAGES="$(img 2.1.0)" BACKEND_WAIT=1 FAKE_BACKEND_STATE='running starting 0' update >/dev/null
: > "$CALLS"
out="$(FAKE_IMAGES="$(img 2.1.0)" FAKE_NEW_IMAGES="$(img 2.1.0)" update)"; rc=$?
check "a rerun that finishes a failed update removes the images of the version before it" \
    "$([ $rc -eq 0 ] && grep 'rmi' "$CALLS" | grep -q 'wbc-backend:2.0.1' && [ ! -e .update-old-images ]; echo $?)"
setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.1)" FAKE_NEW_IMAGES="$(img 2.1.0)" FAKE_FAIL='rmi' update)"; rc=$?
check "an image that cannot be removed does not fail the update" "$rc"

setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.1)" FAKE_FAIL='prune' update)"; rc=$?
check "a failed prune does not stop the update halfway" "$(in_order 'compose down' 'compose up -d --build'; echo $?)"

setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.1) ghcr.io/wirenboard/on-premise/wbc-timescale-guard:pg17.11-ts2.30.2" update)"; rc=$?
check "the guard image tagged after Timescale is not a version" "$rc"

setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.1)" FAKE_FAIL='info' update)"; rc=$?
check "Docker that does not answer is named so, not taken for a stopped cloud" \
    "$([ $rc -ne 0 ] && printf '%s' "$out" | grep -q 'Docker does not answer' && ! printf '%s' "$out" | grep -q 'not running'; echo $?)"
setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.1)" FAKE_FAIL='config -q' update)"; rc=$?
check "a compose file that does not parse is named so" \
    "$([ $rc -ne 0 ] && printf '%s' "$out" | grep -q 'cannot read docker-compose.yml'; echo $?)"
setup 2.1.0
out="$(FAKE_NO_GIT=1 first_pass)"; rc=$?
check "files that are not a git clone: no git pull, updates to them" \
    "$([ $rc -eq 0 ] && ! grep -q 'git pull' "$CALLS" && printf '%s' "$out" | grep -q 'not a git clone'; echo $?)"
setup 2.1.0
out="$(FAKE_NO_GIT=1 FAKE_OUTER_REPO="$WORK" first_pass)"; rc=$?
check "files unpacked inside another git work tree: that repository is not pulled" \
    "$([ $rc -eq 0 ] && ! grep -q 'git pull' "$CALLS" && printf '%s' "$out" | grep -q 'not a git clone'; echo $?)"

echo
echo "make update refuses what it cannot switch"
setup 2.1.0
out="$(FAKE_IMAGES="" update)"; rc=$?
check "a stopped cloud" "$([ $rc -ne 0 ] && echo 0 || echo 1)"
check "points a new installation to make run" "$(printf '%s' "$out" | grep -q "'make run'"; echo $?)"
check "and changes nothing" "$(grep -Eq 'make (generate-env|backup)|compose (pull|down|up)' "$CALLS" && echo 1 || echo 0)"
setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.1)" FAKE_RUNNING="" update)"; rc=$?
check "a stopped 2.0.1: tells to start it with its own files" \
    "$([ $rc -ne 0 ] && printf '%s' "$out" | grep -q 'git checkout v2.0.1 && make run'; echo $?)"
setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.1.0)" FAKE_RUNNING="" update)"; rc=$?
check "a stopped 2.1.0, e.g. after a failed start: points to make run and the logs, not to 2.0.1" \
    "$([ $rc -ne 0 ] && printf '%s' "$out" | grep -q "start them with 'make run'" &&
       ! printf '%s' "$out" | grep -q 'git checkout'; echo $?)"
setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.0.0)" update)"; rc=$?
check "2.0.0" "$([ $rc -ne 0 ] && echo 0 || echo 1)"
check "sends it through 2.0.1 first" "$(printf '%s' "$out" | grep -q 'git checkout v2.0.1 && make update'; echo $?)"
check "and changes nothing" "$(grep -Eq 'make (generate-env|backup)|compose (pull|down|up)' "$CALLS" && echo 1 || echo 0)"
setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.2.0)" update)"; rc=$?
check "a newer running version" "$([ $rc -ne 0 ] && printf '%s' "$out" | grep -q 'newer than these files'; echo $?)"
check "and changes nothing" "$(grep -Eq 'make (generate-env|backup)|compose (pull|down|up)' "$CALLS" && echo 1 || echo 0)"
setup 2.1.0
out="$(FAKE_IMAGES="$(img 2.1.0) ghcr.io/wirenboard/on-premise/wbc-webssh:2.0.1" update)"; rc=$?
check "a stack of mixed versions, named so" \
    "$([ $rc -ne 0 ] && printf '%s' "$out" | grep -q 'several versions: 2.0.1 2.1.0'; echo $?)"

echo
echo "make update rebuilds the same release"
for pair in "2.1.0 2.1.0" "2.1.0-testing 2.1.0" "2.1.0 2.1.0-testing"; do
    read -r files running <<< "$pair"
    setup "$files"
    out="$(FAKE_IMAGES="$(img "$running")" update)"; rc=$?
    check "$running running, $files files: exits zero" "$rc"
    check "$running running, $files files: pulls, backs up and restarts" \
        "$(in_order 'compose pull' 'make backup' 'compose down --remove-orphans' 'compose up -d --build'; echo $?)"
    check "$running running, $files files: no login check, no Grafana cleanup" \
        "$(grep -Eq 'psql|delete_duplicate_grafana_orgs' "$CALLS" && echo 1 || echo 0)"
done

echo
echo "make update of a later release"
setup 2.1.1
out="$(FAKE_IMAGES="$(img 2.1.0)" update)"; rc=$?
check "2.1.0 -> 2.1.1: exits zero" "$rc"
check "2.1.0 -> 2.1.1: no login check, no Grafana cleanup of 2.1.0" \
    "$(grep -Eq 'psql|delete_duplicate_grafana_orgs' "$CALLS" && echo 1 || echo 0)"
setup 2.1.1
out="$(FAKE_IMAGES="$(img 2.0.1)" update)"; rc=$?
check "2.0.1 -> 2.1.1: runs the one-time steps of 2.1.0" \
    "$([ $rc -eq 0 ] && grep -q 'psql' "$CALLS" && grep -q 'delete_duplicate_grafana_orgs --apply' "$CALLS"; echo $?)"

echo
if [ "$failures" -eq 0 ]; then echo "all checks passed"; else echo "$failures check(s) failed"; exit 1; fi
