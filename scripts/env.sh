#!/usr/bin/env bash
# Shared between the upgrade scripts and the Makefile, so that reading .env and
# naming the upgrade marker happen in exactly one place.
#
# Source it, or call it: `bash scripts/env.sh get VAR [FILE]` / `... marker`.

ENV_FILE_DEFAULT=".env"

# Raised by upgrade.sh between the backup and the end of the run; the Makefile
# guard refuses to start the stack while it exists.
UPGRADE_MARKER="backups/.upgrade-unfinished"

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

# As docker compose resolves it: the shell environment first, then .env with one pair of
# quotes or an inline comment taken away.
env_value_compose() {
    if printenv "$1" 2>/dev/null; then return; fi
    local v; v="$(env_value_raw "$1" "${2:-}" | sed -E 's/^[[:space:]]+//')"
    case "$v" in
        \"*) v="${v#\"}"; v="${v%%\"*}" ;;
        \'*) v="${v#\'}"; v="${v%%\'*}" ;;
        *) v="$(printf '%s' "$v" | sed -E 's/[[:space:]]+#.*$//; s/[[:space:]]+$//')" ;;
    esac
    printf '%s' "$v"
}

# The booleans django-environ recognises, so .env means the same thing everywhere.
env_true()  { case "$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')" in true|on|ok|y|yes|1) return 0 ;; esac; return 1; }
env_false() { case "$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')" in false|off|no|0) return 0 ;; esac; return 1; }

case "${1:-}" in
    get)    env_value "$2" "${3:-}" ;;
    getraw) env_value_raw "$2" "${3:-}" ;;
    getcompose) env_value_compose "$2" "${3:-}" ;;
    marker) printf '%s\n' "$UPGRADE_MARKER" ;;
esac
