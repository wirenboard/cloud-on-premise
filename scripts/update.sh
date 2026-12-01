#!/usr/bin/env bash
# `make update`: bring the files of the latest release and switch the running cloud to them.
set -euo pipefail

cd "$(dirname "$0")/.."
. scripts/env.sh

MAKE="${MAKE:-make}"
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; NC='\033[0m'
say() { printf "%b%s%b\n" "$2" "$1" "$NC"; }

if [ -z "${UPDATE_FILES_PULLED:-}" ]; then
    # A release unpacked inside another work tree (e.g. dotfiles in the home) is not its clone.
    if [ "$(git rev-parse --show-toplevel 2>/dev/null)" != "$(pwd -P)" ]; then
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
BACKEND_WAIT="${BACKEND_WAIT:-1800}"
SERVICES_SETTLE="${SERVICES_SETTLE:-30}"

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

# A login created while the images were pulling would fail users.0020 after the stop.
[ "$one_time" = 0 ] || check_logins

failed() {
    say "ERROR: the update to $VERSION stopped: $1." "$RED"
    say "A dump of the database taken before the update: $dump." "$YELLOW"
    say "See 'docker compose logs', fix the cause and ${2:-run 'make update' again};" "$YELLOW"
    say "how to roll back instead is in the README section \"Обновление\" / \"Updating\"." "$YELLOW"
    exit 1
}

# Kept on disk until a run succeeds: a failed run would otherwise lose the images to remove.
OLD_IMAGES=".update-old-images"
{ compose ps -a --format '{{.Image}}' || true; cat "$OLD_IMAGES" 2>/dev/null || true; } |
    LC_ALL=C sort -u > "$OLD_IMAGES.new" && mv -f "$OLD_IMAGES.new" "$OLD_IMAGES" || true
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
        say "Look at the plan and remove them later:" "$YELLOW"
        say "  docker compose run --rm backend uv run --no-dev ./manage.py delete_duplicate_grafana_orgs [--apply]" "$YELLOW"
    fi
fi

# `up` gives up on the services that wait for a healthy backend while a long migration
# keeps it unhealthy; they are started again once it is healthy. Only a restart is a failure.
up_failed=0
compose up -d --build --remove-orphans || up_failed=1
# With no backend running, 'make update' would find no cloud to switch.
[ "$up_failed" = 0 ] || [ -n "$(compose ps -q backend 2>/dev/null)" ] ||
    failed "the containers of $VERSION did not start" "start them with 'make run'"
say "------ Waiting for the backend to migrate the database and start ------" "$NC"
backend_up() {
    local end=$((SECONDS + BACKEND_WAIT)) state
    while [ "$SECONDS" -lt "$end" ]; do
        state="$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}} {{.RestartCount}}' \
            "$(compose ps -q backend)" 2>/dev/null || true)"
        case "$state" in
            "running healthy "*) return 0 ;;
            *" "[1-9]*) return 1 ;;
        esac
        sleep 5
    done
    return 2
}
backend_up || case $? in
    2) say "ERROR: the backend of $VERSION is not up after $((BACKEND_WAIT / 60)) minutes; it may still be migrating." "$RED"
       say "Follow 'docker compose logs -f backend' and do not run 'make update' until it ends;" "$YELLOW"
       say "once it is healthy, the cloud runs $VERSION. A dump taken before the update: $dump." "$YELLOW"
       exit 1 ;;
    *) failed "the backend of $VERSION restarted instead of starting (see 'docker compose logs backend')" ;;
esac
[ "$up_failed" = 0 ] || compose up -d --remove-orphans ||
    failed "the services of $VERSION that wait for the backend did not start"
record_run "$VERSION"

# Services that wait for a healthy backend start after it; a crash shows as a restart.
say "------ Checking that the other services stay up ------" "$NC"
sleep "$SERVICES_SETTLE"
read -ra ids <<< "$(compose ps -aq | tr '\n' ' ')"
broken="$(docker inspect -f '{{.Name}} {{.State.Status}} {{.RestartCount}} {{.State.ExitCode}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "${ids[@]}" |
    awk '$2 ~ /^(restarting|dead|created|paused)$/ || $3 > 0 || ($2 == "exited" && $4 != 0) || $5 == "unhealthy" { sub("^/", "", $1); print $1 }')" ||
    failed "could not read the state of the containers"
[ -z "$broken" ] || failed "the backend is up, but these containers are unhealthy or crash: ${broken//$'\n'/ }"
"$MAKE" check-metrics-schema
# The images of the version it updated from; rmi refuses one another container still uses.
new_images="$(compose config --images | LC_ALL=C sort -u)" &&
    { LC_ALL=C comm -23 "$OLD_IMAGES" <(printf '%s\n' "$new_images") | grep . |
        xargs docker rmi >/dev/null 2>&1 || true; } &&
    rm -f "$OLD_IMAGES"
say "The cloud runs $VERSION." "$GREEN"
