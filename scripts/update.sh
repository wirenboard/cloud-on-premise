#!/usr/bin/env bash
# `make update`: bring the files of the latest release and switch the running cloud to them.
set -euo pipefail

cd "$(dirname "$0")/.."
. scripts/env.sh

MAKE="${MAKE:-make}"
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; NC='\033[0m'
say() { printf "%b%s%b\n" "$2" "$1" "$NC"; }

if [ -z "${UPDATE_FILES_PULLED:-}" ]; then
    if ! git rev-parse --git-dir >/dev/null 2>&1; then
        say "The files are not a git clone: updating to them as they are, without git pull." "$YELLOW"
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
# The oldest release this one updates from; an older 2.x goes through it first.
UPDATE_FROM="2.0.1"
# Updates from below it run the one-time steps of 2.1.0: the login check and the Grafana cleanup.
ONE_TIME_BELOW="2.1.0"
LOGIN_CHECK="upgrade/2.1.0/logins-differ-only-by-case.sql"
KEEP_DUMPS=3

compose() { VERSION="$VERSION" docker compose "$@"; }
export VERSION

# X.Y.Z < X.Y.Z, suffixes such as -testing ignored.
ver_lt() {
    awk -v a="${1%%-*}" -v b="${2%%-*}" 'BEGIN {
        split(a, x, "."); split(b, y, ".")
        for (i = 1; i <= 3; i++) { if (x[i] + 0 < y[i] + 0) exit 0; if (x[i] + 0 > y[i] + 0) exit 1 }
        exit 1 }'
}

docker info >/dev/null 2>&1 || {
    say "ERROR: Docker does not answer ('docker info' failed); nothing was changed." "$RED"
    exit 1
}
compose config -q || {
    say "ERROR: docker compose cannot read docker-compose.yml with this .env (see above); nothing was changed." "$RED"
    exit 1
}

running="$(stack_versions --status running)"

if [ -z "$running" ]; then
    present="$(stack_versions -a)"
    say "ERROR: the cloud is not running, so there is nothing to back up and switch." "$RED"
    if [ "${present%%-*}" = "${VERSION%%-*}" ]; then
        say "Its containers are already $present: start them with 'make run' and see 'docker compose logs'." "$YELLOW"
    elif [ -n "$present" ]; then
        say "Start the version it ran with its own files, return to these and update:" "$YELLOW"
        say "  git checkout v${present%%-*} && make run && git checkout - && make update" "$YELLOW"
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

one_time=0
# A rebuild of the same release, e.g. -testing images on the test server.
if [ "${running%%-*}" = "${VERSION%%-*}" ]; then
    :
elif ver_lt "$running" "$UPDATE_FROM"; then
    say "ERROR: $VERSION updates from $UPDATE_FROM or newer, the cloud runs $running." "$RED"
    say "Update to $UPDATE_FROM first, then to $VERSION:" "$YELLOW"
    say "  git checkout v$UPDATE_FROM && make update && git checkout - && make update" "$YELLOW"
    exit 1
elif ver_lt "$running" "$VERSION"; then
    if ver_lt "$running" "$ONE_TIME_BELOW"; then one_time=1; fi
else
    say "ERROR: the cloud runs $running, newer than these files ($VERSION); nothing was changed." "$RED"
    say "Check out the files of $running or newer and run 'make update' again." "$YELLOW"
    exit 1
fi

check_logins() {
    say "------ Logins that differ only by letter case ------" "$NC"
    pairs="$(compose exec -T postgres psql -U "$(env_value POSTGRES_USER)" -d "$(env_value POSTGRES_DB)" \
        -v ON_ERROR_STOP=1 -At -F ' ' < "$LOGIN_CHECK")" || {
        say "ERROR: could not run the login check on the database; $running keeps running, nothing was switched." "$RED"
        exit 1
    }
    if [ -n "$pairs" ]; then
        say "ERROR: these logins differ only by letter case, and migration users.0020 of $VERSION fails on them (id, login):" "$RED"
        printf '%s\n' "$pairs"
        say "Rename or delete one login of each pair in the admin panel, then run 'make update' again. $running keeps running, nothing was switched." "$YELLOW"
        exit 1
    fi
    say "None." "$GREEN"
}

[ "$one_time" = 0 ] || check_logins

"$MAKE" generate-env
"$MAKE" check-certs

# Pulled while the old version still serves: a failed pull leaves it running.
compose pull || {
    say "ERROR: could not pull the $VERSION images; $running keeps running, nothing was switched." "$RED"
    exit 1
}

# Dumps of make update are named after the version they hold and thinned only among
# that version: an admin's own make backup dumps and the last dump of an older version stay.
mkdir -p backups
dumps_before="$(find backups -maxdepth 1 -name 'pg-*.sql.gz' | sort)"
"$MAKE" backup
new_dump="$(find backups -maxdepth 1 -name 'pg-*.sql.gz' | sort |
    { grep -vxF -e "$dumps_before" || true; } | tail -1)"
[ -n "$new_dump" ] || {
    say "ERROR: the database dump was not written; $running keeps running, nothing was switched." "$RED"
    exit 1
}
dump="backups/pg-update-${running}-$(basename "$new_dump" | sed -E 's/^pg-(.*)\.sql\.gz$/\1/').sql.gz"
mv -- "$new_dump" "$dump"
find backups -maxdepth 1 -name "pg-update-${running}-*.sql.gz" | sort |
    awk -v keep="$KEEP_DUMPS" '{ all[NR] = $0 } END { for (i = 1; i <= NR - keep; i++) print all[i] }' |
    while IFS= read -r old; do rm -f -- "$old"; done
say "Database dump: $dump" "$GREEN"

# A login created while the images were pulling would fail users.0020 after the stop.
[ "$one_time" = 0 ] || check_logins

failed() {
    say "ERROR: the update to $VERSION stopped: $1." "$RED"
    say "A dump of the database taken before the update: $dump." "$YELLOW"
    say "See 'docker compose logs', fix the cause and run 'make update' again;" "$YELLOW"
    say "how to roll back instead is in the README section \"Обновление\" / \"Updating\"." "$YELLOW"
    exit 1
}

compose down --remove-orphans || failed "the old containers did not stop"
docker image prune -f || true
docker container prune -f || true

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
        say "Look at the plan and remove them later:" "$YELLOW"
        say "  docker compose run --rm backend uv run --no-dev ./manage.py delete_duplicate_grafana_orgs [--apply]" "$YELLOW"
    fi
fi

compose up -d --build --remove-orphans || failed "the containers of $VERSION did not start"
# The backend migrates the database on start; up -d returns before that is done.
compose up -d --wait --wait-timeout 900 backend || failed "the backend of $VERSION did not become healthy"
record_run "$VERSION"
"$MAKE" check-metrics-schema
say "The cloud runs $VERSION." "$GREEN"
