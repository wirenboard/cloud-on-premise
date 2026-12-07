#!/usr/bin/env bash
# make update and the version guard against a stub docker: what they refuse, and that no refusal stops the cloud.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
failures=0

check() {
    if [ "$2" -eq 0 ]; then printf "  ok   %s\n" "$1"
    else printf "  FAIL %s\n" "$1"; failures=$((failures + 1)); fi
}

mkdir -p "$WORK/bin"
cat > "$WORK/bin/docker" <<'STUB'
#!/usr/bin/env bash
echo "docker $*" >> "$STUB_LOG"
images() { for v in $1; do printf 'ghcr.io/wirenboard/on-premise/wbc-backend:%s\n' "$v"; done; }
[ "$1" = info ] && exit "${STUB_INFO_RC:-0}"
[ "$1" = inspect ] && { echo sha:old; exit 0; }
[ "$1" = image ] && { echo "${STUB_RELEASE_IMAGE:-sha:old}"; exit 0; }
if [ "$1" = volume ]; then
    case "$*" in *"project=case"*"volume=postgresData"*) [ -n "${STUB_VOLUME:-}" ] && echo "$STUB_VOLUME" ;; esac
    exit 0
fi
if [ "$1" = ps ]; then
    case "$*" in *"project=case"*) ;; *) exit 0 ;; esac
    case "$2" in -a) images "${STUB_ALL-${STUB_RUNNING:-}}" ;; *) images "${STUB_RUNNING:-}" ;; esac
    exit 0
fi
[ "$1" = compose ] || exit 0
shift
[ -n "${STUB_CONFIG_RC:-}" ] && [ "$*" != "version --short" ] && exit 1
case "$*" in
    "version --short") [ -n "${STUB_NO_COMPOSE:-}" ] && exit 1; echo "${STUB_COMPOSE:-2.29.7}" ;;
    "ps -aq") [ -n "${STUB_RUNNING:-}" ] && echo cid ;;
    "config --images") images "$STUB_FILES" ;;
    pull*) exit "${STUB_PULL_RC:-0}" ;;
    *preflight*)
        echo x >> "$STUB_LOG.preflight"
        [ "$(wc -l < "$STUB_LOG.preflight")" -ge "${STUB_PREFLIGHT_FAIL_AT:-99}" ] && exit 1 ;;
esac
exit 0
STUB
cat > "$WORK/bin/make-stub" <<'STUB'
#!/usr/bin/env bash
echo "make $*" >> "$STUB_LOG"
if [ "$1" = backup ] && [ -z "${STUB_NO_DUMP:-}" ]; then
    mkdir -p backups && echo dump > "backups/pg-$BACKUP_TS.sql.gz"
fi
exit 0
STUB
chmod +x "$WORK/bin/docker" "$WORK/bin/make-stub"
export PATH="$WORK/bin:$PATH" STUB_LOG="$WORK/calls"

setup() { # files version
    rm -rf "$WORK/case"; mkdir -p "$WORK/case/scripts"
    cp "$ROOT/Makefile" "$ROOT/.env.example" "$WORK/case/"
    cp "$ROOT/scripts/env.sh" "$ROOT/scripts/update.sh" "$WORK/case/scripts/"
    echo "$1" > "$WORK/case/VERSION"
    cd "$WORK/case" || exit 1
    : > "$STUB_LOG"; : > "$STUB_LOG.preflight"
    export STUB_FILES="$1"
    unset STUB_RUNNING STUB_ALL STUB_VOLUME STUB_COMPOSE STUB_PULL_RC STUB_PREFLIGHT_FAIL_AT STUB_NO_DUMP STUB_CONFIG_RC \
        STUB_INFO_RC STUB_NO_COMPOSE STUB_RELEASE_IMAGE
}

update() { out="$(CONFIRM=yes UPDATE_FILES_PULLED=1 MAKE=make-stub bash scripts/update.sh 2>&1)"; rc=$?; }
guard() { out="$(make check-running-version 2>&1)"; rc=$?; }
said() { printf '%s' "$out" | grep -q -- "$1"; }
stopped() { grep -q "compose down" "$STUB_LOG"; }

echo "the version guard of make run and make restart"
setup 2.1.0; export STUB_RUNNING=2.0.1; guard
check "refuses containers of another version" "$([ $rc -ne 0 ] && said "the containers here are 2.0.1"; echo $?)"
setup 2.1.0; export STUB_ALL=2.0.1; guard
check "refuses stopped containers of another version" "$([ $rc -ne 0 ] && said "the containers here are 2.0.1"; echo $?)"
setup 2.1.0; export STUB_RUNNING=2.1.0; guard
check "passes containers of this version" "$rc"
setup 2.1.0; guard
check "passes a new installation" "$rc"
setup 2.1.0; export STUB_VOLUME=test_postgresData; guard
check "refuses a database volume no version is recorded for" "$([ $rc -ne 0 ] && said "unknown version"; echo $?)"
setup 2.1.0; export STUB_VOLUME=test_postgresData; mkdir -p backups; echo 2.0.9 > backups/.cloud-version; guard
check "refuses a volume another version last ran" "$([ $rc -ne 0 ] && said "it last ran 2.0.9"; echo $?)"
setup 2.1.0; export STUB_VOLUME=test_postgresData; mkdir -p backups; echo 2.1.0 > backups/.cloud-version; guard
check "passes a volume this version last ran" "$rc"
setup 2.1.0; export STUB_VOLUME=test_postgresData STUB_CONFIG_RC=1; guard
check "refuses that volume when docker compose cannot read the config" "$([ $rc -ne 0 ] && said "unknown version"; echo $?)"
setup 2.1.0; export STUB_RUNNING=2.0.1 STUB_CONFIG_RC=1; guard
check "refuses other containers when docker compose cannot read the config" "$([ $rc -ne 0 ] && said "the containers here are 2.0.1"; echo $?)"
setup 2.1.0; export STUB_COMPOSE=2.20.3; guard
check "refuses Docker Compose older than 2.21" "$([ $rc -ne 0 ] && said "older than 2.21.0"; echo $?)"
setup 2.1.0; export STUB_NO_COMPOSE=1; guard
check "refuses a server without Docker Compose" "$([ $rc -ne 0 ] && said "(not found)"; echo $?)"
setup 2.1.0; export STUB_VOLUME=test_postgresData STUB_INFO_RC=1; guard
check "refuses when Docker does not answer, not as a new server" "$([ $rc -ne 0 ] && said "Docker does not answer"; echo $?)"

echo
echo "make update refuses before it stops anything"
setup 2.1.0; update
check "a cloud that is not running" "$([ $rc -ne 0 ] && said "not running" && ! stopped; echo $?)"
setup 2.1.0; export STUB_ALL=2.0.1; update
check "a stopped cloud, pointing to its own files" "$([ $rc -ne 0 ] && said "git checkout v2.0.1 && make run" && ! stopped; echo $?)"
setup 2.1.0; export STUB_VOLUME=test_postgresData; update
check "a bare database volume, not as a new installation" "$([ $rc -ne 0 ] && said "without containers" && ! stopped; echo $?)"
setup 2.1.0; export STUB_RUNNING=2.2.0; update
check "a cloud newer than the files" "$([ $rc -ne 0 ] && said "newer than these files" && ! stopped; echo $?)"
setup 2.1.0; export STUB_RUNNING="2.0.1 2.1.0"; update
check "containers of several versions" "$([ $rc -ne 0 ] && said "several versions" && ! stopped; echo $?)"
setup 2.1.0; export STUB_RUNNING=2.0.1 STUB_COMPOSE=2.16.0; update
check "Docker Compose older than 2.21" "$([ $rc -ne 0 ] && said "older than 2.21.0" && ! stopped; echo $?)"
setup 2.1.0; export STUB_RUNNING=2.0.1; out="$(UPDATE_MIN_FREE_MB=999999999 UPDATE_FILES_PULLED=1 MAKE=make-stub bash scripts/update.sh 2>&1)"; rc=$?
check "a disk without room for the new images" \
    "$([ $rc -ne 0 ] && said "make update' needs 999999999 MB" && ! grep -q "compose pull" "$STUB_LOG" && ! stopped; echo $?)"
setup 2.1.0; export STUB_RUNNING=2.0.1; out="$(UPDATE_FILES_PULLED=1 MAKE=make-stub bash scripts/update.sh 2>&1 </dev/null)"; rc=$?
check "an unattended run without CONFIRM=yes, before the dump" \
    "$([ $rc -ne 0 ] && said "make update CONFIRM=yes" && ! grep -q "make backup" "$STUB_LOG" && ! stopped; echo $?)"
setup 2.1.0; export STUB_RUNNING=2.0.1 STUB_PULL_RC=1; update
check "images that did not pull" "$([ $rc -ne 0 ] && said "could not pull" && ! stopped; echo $?)"
setup 2.1.0; export STUB_RUNNING=2.0.1 STUB_PREFLIGHT_FAIL_AT=1; update
check "a failed preflight" "$([ $rc -ne 0 ] && said "preflight check did not pass" && ! stopped; echo $?)"
setup 2.1.0; export STUB_RUNNING=2.0.1 STUB_PREFLIGHT_FAIL_AT=2; update
check "a preflight that fails again after the dump" \
    "$([ $rc -ne 0 ] && said "preflight check did not pass" && grep -q "make backup" "$STUB_LOG" && ! stopped; echo $?)"
setup 2.1.0; export STUB_RUNNING=2.0.1 STUB_NO_DUMP=1; update
check "a dump that was not written" "$([ $rc -ne 0 ] && said "dump was not written" && ! stopped; echo $?)"

setup 2.1.0; mkdir .git; out="$(MAKE=make-stub bash scripts/update.sh 2>&1)"; rc=$?
check "a clone git cannot read, instead of updating without git pull" \
    "$([ $rc -ne 0 ] && said "git cannot read this clone" && ! grep -q "^make" "$STUB_LOG"; echo $?)"

echo
echo "leaves a current cloud alone"
setup 2.1.0; export STUB_RUNNING=2.1.0; update
check "the same version with the same images" \
    "$([ $rc -eq 0 ] && said "already runs 2.1.0" && ! grep -q "make backup" "$STUB_LOG" && ! stopped; echo $?)"
setup 2.1.0; export STUB_RUNNING=2.1.0 STUB_RELEASE_IMAGE=sha:new; update
check "but switches it to new images of the same version" "$([ $rc -eq 0 ] && said "The cloud runs 2.1.0" && stopped; echo $?)"

echo
echo "and switches a running cloud"
setup 2.1.0; export STUB_RUNNING=2.0.1; update
check "the update goes through" "$([ $rc -eq 0 ] && said "The cloud runs 2.1.0"; echo $?)"
check "the dump is named after the running version" "$(ls backups/pg-update-2.0.1-*.sql.gz >/dev/null 2>&1; echo $?)"
order="$(grep -oE "make backup|compose down|make record-version|compose up -d --build" "$STUB_LOG" | tr '\n' ,)"
check "dump, stop, version record, start — in that order" \
    "$([ "$order" = "make backup,compose down,make record-version,compose up -d --build," ]; echo $?)"

echo
if [ "$failures" -ne 0 ]; then echo "FAILED: $failures check(s)"; exit 1; fi
echo "all checks passed"
