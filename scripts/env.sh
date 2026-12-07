#!/usr/bin/env bash
# Shared between the upgrade scripts and the Makefile, so that reading .env and
# naming the upgrade marker happen in exactly one place.
#
# Source it, or call it: `bash scripts/env.sh get|getraw VAR [FILE]`, `... marker|record|db-volume|compose-check`, `... versions [-a]`.

ENV_FILE_DEFAULT=".env"

# Raised by upgrade.sh between the backup and the end of the run; the Makefile
# guard refuses to start the stack while it exists.
UPGRADE_MARKER="backups/.upgrade-unfinished"

# The version last started here; tells which version a volume left without containers belongs to.
VERSION_RECORD="backups/.cloud-version"

# Older Compose has no `up --wait-timeout` and no Go templates in `ps --format`.
COMPOSE_MIN="2.21.0"
compose_version() { docker compose version --short 2>/dev/null | sed 's/^v//' | grep . || echo "(not found)"; }
compose_recent() {
    local v; v="$(compose_version)"
    case "$v" in [0-9]*) ;; *) return 1 ;; esac
    [ "$(printf '%s\n' "$COMPOSE_MIN" "$v" | sort -V | head -1)" = "$COMPOSE_MIN" ]
}

# Last assignment wins. Surrounding blanks and quotes go; a missing variable is an
# empty value, not an error, so callers under `set -e` do not have to guard it.
env_value() {
    grep -E "^[[:space:]]*$1=" "${2:-$ENV_FILE_DEFAULT}" 2>/dev/null \
        | tail -1 | cut -d= -f2- | tr -d '[:space:]"' || true
}

# Verbatim, for rewriting a value into another file unchanged.
env_value_raw() {
    grep -E "^[[:space:]]*$1=" "${2:-$ENV_FILE_DEFAULT}" 2>/dev/null | tail -1 | cut -d= -f2- || true
}

# The booleans django-environ recognises, so .env means the same thing everywhere.
env_true()  { case "$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')" in true|on|ok|y|yes|1) return 0 ;; esac; return 1; }
env_false() { case "$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')" in false|off|no|0) return 0 ;; esac; return 1; }

# Named as Compose names it, without reading docker-compose.yml: a config it rejects must not hide the stack.
compose_project() {
    local name="${COMPOSE_PROJECT_NAME:-$(env_value COMPOSE_PROJECT_NAME)}"
    [ -n "$name" ] || name="$(basename "$PWD")"
    printf '%s' "$name" | tr '[:upper:]' '[:lower:]' | sed -e 's/[^a-z0-9_-]//g' -e 's/^[_-]*//'
}

# -a: stopped containers too.
stack_versions() {
    { docker ps ${1:+"$1"} --filter "label=com.docker.compose.project=$(compose_project)" --format '{{.Image}}' 2>/dev/null || true; } \
        | sed -nE 's#^.*/on-premise/wbc-[a-z0-9-]+:([0-9]+\.[0-9]+\.[0-9]+.*)$#\1#p' \
        | sort -u | tr '\n' ' ' | sed 's/ $//'
}

db_volume() {
    docker volume ls -q --filter "label=com.docker.compose.project=$(compose_project)" \
        --filter "label=com.docker.compose.volume=postgresData" 2>/dev/null || true
}

case "${1:-}" in
    get)    env_value "$2" "${3:-}" ;;
    getraw) env_value_raw "$2" "${3:-}" ;;
    marker) printf '%s\n' "$UPGRADE_MARKER" ;;
    record) printf '%s\n' "$VERSION_RECORD" ;;
    db-volume) db_volume ;;
    compose-check)
        compose_recent || {
            echo "ERROR: Docker Compose $(compose_version) is older than $COMPOSE_MIN; nothing was changed. Update Docker Compose and run the command again." >&2
            exit 1
        } ;;
    versions) shift; stack_versions "$@"; echo ;;
esac
