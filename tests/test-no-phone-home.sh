#!/usr/bin/env bash
# Third-party components must not send usage data off the instance on their own:
# AWS Marketplace forbids exporting customer data without consent. Each switch below
# is on by default upstream (Traefik's version check also reports usage, TimescaleDB
# telemetry_level=basic, Grafana analytics), so dropping one line silently re-enables it.
# The Wiren Board metrics the backend sends are a product decision and are not covered here.
#
#     bash tests/test-no-phone-home.sh [ROOT]
set -uo pipefail

ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
failures=0

has() {  # has <name> <file> <extended regex, matched on lines without comments>
    if sed 's/[#;].*//' "$ROOT/$2" | grep -Eq "$3"; then printf "  ok   %s\n" "$1"
    else printf "  FAIL %s (%s: no /%s/)\n" "$1" "$2" "$3"; failures=$((failures + 1)); fi
}

printf "no-phone-home\n"
has "traefik: version check off"      traefik/traefik.toml "^[[:space:]]*checkNewVersion[[:space:]]*=[[:space:]]*false"
has "traefik: anonymous usage off"    traefik/traefik.toml "^[[:space:]]*sendAnonymousUsage[[:space:]]*=[[:space:]]*false"
has "traefik: switches under [global]" traefik/traefik.toml "^\[global\]"
has "timescaledb: telemetry off"      timescale/10-apply-init.sh "ALTER SYSTEM SET timescaledb\.telemetry_level = 'off'"
has "grafana: reporting off"          grafana/clients-grafana.ini "^reporting_enabled[[:space:]]*=[[:space:]]*false"
has "grafana: update checks off"      grafana/clients-grafana.ini "^check_for_updates[[:space:]]*=[[:space:]]*false"
has "grafana: plugin update checks off" grafana/clients-grafana.ini "^check_for_plugin_updates[[:space:]]*=[[:space:]]*false"
has "grafana: gravatar off"           grafana/clients-grafana.ini "^disable_gravatar[[:space:]]*=[[:space:]]*true"

if [ "$failures" -ne 0 ]; then printf "FAIL: %d\n" "$failures"; exit 1; fi
printf "PASS\n"
