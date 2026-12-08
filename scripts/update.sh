#!/usr/bin/env bash
# `make update`: bring the files of the latest release and switch the running cloud to them.
set -euo pipefail

cd "$(dirname "$0")/.."
. scripts/env.sh

MAKE="${MAKE:-make}"
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; NC='\033[0m'
say() { printf "%b%s%b\n" "$2" "$1" "$NC"; }

if [ -z "${UPDATE_FILES_PULLED:-}" ]; then
    if [ ! -e .git ]; then
        say "The files are not a git clone: updating to them as they are, without git pull." "$YELLOW"
    elif ! top="$(git rev-parse --show-toplevel)" || [ "$top" != "$(pwd -P)" ]; then
        say "ERROR: git cannot read this clone (see above); nothing was changed. Fix it, e.g. run 'make update' as the owner of the files." "$RED"
        exit 1
    elif git symbolic-ref -q HEAD >/dev/null; then
        say "------ Release files: git pull ------" "$NC"
        git pull --ff-only || {
            say "ERROR: git pull did not go through; nothing was changed. See 'git status', then run 'make update' again." "$RED"
            exit 1
        }
    else
        say "The files are a checked-out tag ($(git describe --tags 2>/dev/null || echo detached)): updating to it without git pull." "$YELLOW"
    fi
    # The pulled release may have changed this script and the Makefile: run its own.
    UPDATE_FILES_PULLED=1 exec "$MAKE" update
fi

VERSION="$(tr -d '[:space:]' < VERSION)"
KEEP_DUMPS=3
# The backend start_period (30m) plus time for the services that wait for it.
BACKEND_WAIT="${BACKEND_WAIT:-2400}"

compose() { VERSION="$VERSION" docker compose "$@"; }
export VERSION

docker info >/dev/null 2>&1 || {
    say "ERROR: Docker does not answer ('docker info' failed); nothing was changed." "$RED"
    exit 1
}
compose_recent || {
    say "ERROR: Docker Compose $(compose_version) is older than $COMPOSE_MIN, which 'make update' needs; nothing was changed." "$RED"
    exit 1
}
compose config -q || {
    say "ERROR: docker compose cannot read docker-compose.yml with this .env (see above); nothing was changed." "$RED"
    exit 1
}

# The images of both versions and the dump are on disk at once; the new images take about 5 GB.
need_mb="${UPDATE_MIN_FREE_MB:-6000}"
for dir in . "$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || true)"; do
    [ -d "$dir" ] || continue
    free_mb="$(df -Pm "$dir" | awk 'NR==2 {print $4}')"
    [ "$free_mb" -ge "$need_mb" ] || {
        say "ERROR: $free_mb MB free on the disk of $dir, 'make update' needs $need_mb MB; nothing was changed." "$RED"
        say "Free some space, e.g. 'docker image prune -a', and run 'make update' again." "$YELLOW"
        exit 1
    }
done

running="$(stack_versions)"

if [ -z "$running" ]; then
    present="$(stack_versions -a)"
    say "ERROR: the cloud is not running, so there is nothing to back up and switch." "$RED"
    if [ "${present%%-*}" = "${VERSION%%-*}" ]; then
        say "Its containers are already $present: start them with 'make run' and see 'docker compose logs'." "$YELLOW"
    elif [ -n "$present" ]; then
        say "Start the version it ran with its own files, return to these and update:" "$YELLOW"
        say "  git checkout v${present%%-*} && make run && git checkout - && make update" "$YELLOW"
    elif [ -n "$(db_volume)" ]; then
        recorded="$(cat "$VERSION_RECORD" 2>/dev/null || true)"
        say "Its database volume is here without containers; it last ran ${recorded:-an unknown version}." "$YELLOW"
        say "Start that version with its own files, return to these and update:" "$YELLOW"
        say "  git checkout v${recorded:-<that version>} && make run && git checkout - && make update" "$YELLOW"
    else
        say "A new installation starts with 'make run'." "$YELLOW"
    fi
    exit 1
fi
case "$running" in
    *" "*) say "ERROR: the running containers are of several versions: $running." "$RED"
           say "Start the stack with the files of one version, then update." "$YELLOW"
           exit 1 ;;
esac

if [ "${running%%-*}" != "${VERSION%%-*}" ] &&
   [ "$(printf '%s\n' "${running%%-*}" "${VERSION%%-*}" | sort -V | tail -1)" != "${VERSION%%-*}" ]; then
    say "ERROR: the cloud runs $running, newer than these files ($VERSION); nothing was changed." "$RED"
    say "Check out the files of $running or newer and run 'make update' again." "$YELLOW"
    exit 1
fi
one_time=0
[ "${running%%-*}" = "${VERSION%%-*}" ] || one_time=1

"$MAKE" generate-env
"$MAKE" check-certs

# Pulled while the old version still serves: a failed pull leaves it running.
compose pull || {
    say "ERROR: could not pull the $VERSION images; $running keeps running, nothing was switched." "$RED"
    exit 1
}

running_images() {
    compose ps -aq | while IFS= read -r id; do docker inspect -f '{{.Image}}' "$id"; done | LC_ALL=C sort -u
}
release_images() {
    compose config --images | while IFS= read -r image; do docker image inspect -f '{{.Id}}' "$image"; done | LC_ALL=C sort -u
}
if [ "$running" = "$VERSION" ] && [ "$(running_images)" = "$(release_images)" ]; then
    say "The cloud already runs $VERSION with its images; nothing to update. A changed .env takes 'make restart'." "$GREEN"
    exit 0
fi

# The backend of the new version checks the data its migrations need, read-only; migrate repeats it before the first migration.
preflight() {
    say "------ Preflight: the data the $VERSION migrations need ------" "$NC"
    compose run --rm --no-deps backend uv run --no-dev ./manage.py preflight || {
        say "ERROR: the preflight check did not pass (see above); $running keeps running, nothing was switched." "$RED"
        exit 1
    }
}
preflight

# The only question of the update: everything before it changes nothing, everything after it stops the cloud.
confirm() {
    case "${CONFIRM:-}" in yes|YES|y|1) return 0 ;; esac
    echo
    say "The checks passed. Next: a dump of the database, then $running stops and $VERSION starts;" "$YELLOW"
    say "users and controllers lose access for a few minutes. A rollback needs a copy of the volumes" "$YELLOW"
    say "taken before this point (migration/RELEASE_NOTES_2.x.md, section \"Откат\" / \"Rolling back\")." "$YELLOW"
    if [ ! -t 0 ]; then
        say "Not a terminal: nothing was changed. Run 'make update CONFIRM=yes' to update unattended." "$RED"
        exit 1
    fi
    printf "Stop the cloud and update to %s now? [y/N] " "$VERSION"
    read -r answer
    case "$answer" in y|Y|yes|YES) return 0 ;; esac
    say "Cancelled; $running keeps running, nothing was changed." "$YELLOW"
    exit 0
}
confirm

# Thinned only within one version: make backup dumps and an older version's last dumps stay.
ts="$(date +%Y%m%d-%H%M%S)"
BACKUP_TS="$ts" "$MAKE" backup
[ -s "backups/pg-$ts.sql.gz" ] || {
    say "ERROR: the database dump was not written; $running keeps running, nothing was switched." "$RED"
    exit 1
}
dump="backups/pg-update-${running}-$ts.sql.gz"
mv -- "backups/pg-$ts.sql.gz" "$dump"
# The digit keeps the dumps of 2.1.0 apart from those of 2.1.0-testing.
find backups -maxdepth 1 -name "pg-update-${running}-[0-9]*.sql.gz" | sort |
    awk -v keep="$KEEP_DUMPS" '{ all[NR] = $0 } END { for (i = 1; i <= NR - keep; i++) print all[i] }' |
    while IFS= read -r old; do rm -f -- "$old"; done
say "Database dump: $dump" "$GREEN"

failed() {
    say "ERROR: the update to $VERSION stopped: $1." "$RED"
    say "A dump of the database taken before the update: $dump." "$YELLOW"
    say "See 'docker compose logs', fix the cause and ${2:-run 'make update' again};" "$YELLOW"
    say "how to roll back instead is in migration/RELEASE_NOTES_2.x.md, section \"Откат\" / \"Rolling back\"; a rollback removes $VERSION_RECORD." "$YELLOW"
    exit 1
}

# Users may have signed up while the dump was taken.
preflight
old_images="$(compose ps -a --format '{{.Image}}' | LC_ALL=C sort -u || true)"
compose down --remove-orphans || failed "the old containers did not stop"
docker image prune -f || true

if [ "$one_time" = 1 ]; then
    # organizations.0037 unlinks Grafana organizations shared by two cloud organizations;
    # the duplicates left by that race go before it, while the shared ones are still linked.
    say "------ Duplicate Grafana organizations ------" "$NC"
    if compose up -d --wait postgres clients-grafana &&
       compose run --rm --no-deps backend uv run --no-dev ./manage.py delete_duplicate_grafana_orgs &&
       compose run --rm --no-deps backend uv run --no-dev ./manage.py delete_duplicate_grafana_orgs --apply; then
        :
    else
        say "WARNING: duplicate Grafana organizations were not removed; the update goes on." "$YELLOW"
        say "After the update the plan also lists the organizations two cloud organizations shared:" "$YELLOW"
        say "look at it before any --apply." "$YELLOW"
        say "  docker compose run --rm backend uv run --no-dev ./manage.py delete_duplicate_grafana_orgs" "$YELLOW"
    fi
fi

say "------ Starting $VERSION: the backend migrates the database first ------" "$NC"
"$MAKE" record-version
compose up -d --build --remove-orphans --wait --wait-timeout "$BACKEND_WAIT" ||
    failed "the containers of $VERSION did not become healthy" \
        "look at 'docker compose logs backend': fix the cause and run 'make run', or roll back"
"$MAKE" check-metrics-schema
# The images of the version it updated from; rmi refuses one another container still uses.
LC_ALL=C comm -23 <(printf '%s\n' "$old_images") <(compose config --images | LC_ALL=C sort -u) | grep . |
    xargs docker rmi >/dev/null 2>&1 || true
say "The cloud runs $VERSION." "$GREEN"
