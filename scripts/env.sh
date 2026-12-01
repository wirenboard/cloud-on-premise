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

RUN_RECORD=".last-run-version"

record_run() {
    printf '%s\n' "$1" > "$RUN_RECORD" ||
        printf '\033[0;33mWARNING: could not write %s: the next start without containers will be refused.\033[0m\n' "$RUN_RECORD"
}

# Where PostgreSQL keeps its data, a volume or a host directory from an override, printed only
# when data is there. A directory the user cannot read is taken as data: postgres owns it.
pg_data() {
    local cfg kind where
    cfg="$(VERSION="${VERSION:-}" docker compose config 2>/dev/null ||
        VERSION="${VERSION:-}" docker compose config --no-interpolate 2>/dev/null)" || return 0
    read -r kind where <<< "$(printf '%s\n' "$cfg" | awk '
        function flush() { if (tgt == "/var/lib/postgresql/data") { ptype = typ; psrc = src } src = tgt = typ = "" }
        function val() { v = $0; sub(/^ *[a-z]+: */, "", v); gsub(/^["\047]|["\047]$/, "", v); return v }
        /^[^ ]/ { if (inv) flush(); inv = 0; sect = $1 }
        sect == "services:" && /^  [^ ]/ { if (inv) flush(); inv = 0; svc = $1 }
        sect == "services:" && svc == "postgres:" && /^    [^ ]/ { if (inv) flush(); inv = ($1 == "volumes:"); next }
        inv && /^      - / { flush(); sub(/^      - /, "        ") }
        inv && /^        source: / { src = val(); last = "src" }
        inv && /^        target: / { tgt = val(); last = "tgt" }
        inv && /^        type: / { typ = val(); last = "typ" }
        inv && /^        [a-z_]+:/ && !/^        (source|target|type): / { last = "" }
        inv && /^          / && last == "src" { v = $0; sub(/^ +/, "", v); src = src " " v }
        sect == "volumes:" && /^  [^ ]/ { key = $1; sub(/:$/, "", key) }
        sect == "volumes:" && /^    name: / { name[key] = val() }
        END { if (inv) flush()
              if (ptype == "volume") print "volume", (psrc in name ? name[psrc] : psrc)
              else if (ptype == "bind") print "bind", psrc }')"
    case "$kind" in
        volume) docker volume inspect "$where" >/dev/null 2>&1 || return 0 ;;
        bind) [ -d "$where" ] && { [ ! -r "$where" ] || [ -n "$(ls -A "$where" 2>/dev/null)" ]; } || return 0 ;;
        *) return 0 ;;
    esac
    printf '%s\n' "$where"
}

# wbc-timescale-guard is tagged after the Timescale build, not the release: the tag must be X.Y.Z.
stack_versions() {
    { VERSION="${VERSION:-}" docker compose ps "$@" --format '{{.Image}}' 2>/dev/null || true; } \
        | sed -nE 's#^.*/on-premise/wbc-[a-z0-9-]+:([0-9]+\.[0-9]+\.[0-9]+.*)$#\1#p' \
        | sort -u | tr '\n' ' ' | sed 's/ $//'
}

case "${1:-}" in
    get)    env_value "$2" "${3:-}" ;;
    getraw) env_value_raw "$2" "${3:-}" ;;
    getcompose) env_value_compose "$2" "${3:-}" ;;
    marker) printf '%s\n' "$UPGRADE_MARKER" ;;
    record) printf '%s\n' "$RUN_RECORD" ;;
    record-run) record_run "$2" ;;
    versions) shift; stack_versions "$@"; echo ;;
    pg-data) pg_data ;;
esac
