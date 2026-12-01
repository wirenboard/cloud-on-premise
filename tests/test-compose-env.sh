#!/usr/bin/env bash
# What each container receives from .env, via `docker compose config` (no daemon): bash tests/test-compose-env.sh
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
failures=0

check() {
    if [ "$2" -eq 0 ]; then printf "  ok   %s\n" "$1"
    else printf "  FAIL %s\n" "$1"; failures=$((failures + 1)); fi
}

if ! docker compose version >/dev/null 2>&1; then
    echo "  FAIL docker compose is not installed"; exit 1
fi

BASE_ENV='VERSION=test
ABSOLUTE_SERVER=cloud.example.com
EMAIL_ENABLED=False
'

# .env lines (appended to a minimal one) -> the resolved compose model as JSON, in $WORK/config.json
render() {
    rm -rf "$WORK/case"; mkdir -p "$WORK/case"
    cp "$ROOT/docker-compose.yml" "$WORK/case/"
    printf '%s%s\n' "$BASE_ENV" "$1" > "$WORK/case/.env"
    (cd "$WORK/case" && env -i PATH="$PATH" HOME="$HOME" docker compose config --format json 2>/dev/null) > "$WORK/config.json"
}

# Python expression over `s` (services) that has to be true.
holds() {
    python3 -I -c '
import json, sys
s = json.load(open(sys.argv[1]))["services"]
# A variable without a value in compose is resolved at run time: null here means "not passed".
env = lambda name: {k: v for k, v in (s[name].get("environment") or {}).items() if v is not None}
sys.exit(0 if eval(sys.argv[2]) else 1)
' "$WORK/config.json" "$1" >/dev/null 2>&1
    echo $?
}

BACKENDS='["backend", "tunnel-webhooks-backend", "agent_backend", "worker", "worker-metrics", "worker-grafana", "worker-email", "scheduler"]'
BRANDING='["SERVICE_NAME", "PRIMARY_COLOR", "SERVICE_STATUS_URL", "SERVICE_DOCS_URL", "SERVICE_DOCS_URL_EN", "FOOTER_SITE_URL", "FOOTER_SITE_LABEL_RU", "FOOTER_SITE_LABEL_EN"]'

echo "branding reaches the backend migration as the operator wrote it"
render ''
check "nothing set — no branding variable reaches any backend container" \
    "$(holds "all(v not in env(b) for b in $BACKENDS for v in $BRANDING + ['CARTO_API_KEY'])")"
render 'SERVICE_NAME="My Cloud"
PRIMARY_COLOR="#e2500a"
SERVICE_STATUS_URL=https://status.example.com/
SERVICE_DOCS_URL=https://docs.example.com/
SERVICE_DOCS_URL_EN=https://docs.example.com/en/
FOOTER_SITE_URL=https://example.com/
FOOTER_SITE_LABEL_RU=Сайт
FOOTER_SITE_LABEL_EN=Site
CARTO_API_KEY=carto-key'
check "everything set — every backend container gets the values" \
    "$(holds "all(env(b).get('SERVICE_NAME') == 'My Cloud' and env(b).get('FOOTER_SITE_URL') == 'https://example.com/' and env(b).get('FOOTER_SITE_LABEL_RU') == 'Сайт' and env(b).get('SERVICE_DOCS_URL_EN') == 'https://docs.example.com/en/' and env(b).get('CARTO_API_KEY') == 'carto-key' for b in $BACKENDS)")"
render 'FOOTER_SITE_URL=
SERVICE_DOCS_URL='
check "an explicitly empty link stays empty — the migration reads it as hidden" \
    "$(holds "env('backend').get('FOOTER_SITE_URL') == '' and env('backend').get('SERVICE_DOCS_URL') == '' and 'SERVICE_DOCS_URL_EN' not in env('backend')")"

echo
echo "the frontend still reads the footer, docs and status from its env; the map key comes from the backend"
FRONTEND_VARS="['BACKEND_APP_URL', 'FOOTER_LINKS', 'FOOTER_TRANSLATIONS_RU', 'FOOTER_TRANSLATIONS_EN', 'SERVICE_NAME', 'SERVICE_STATUS_URL', 'SERVICE_DOCS_URL', 'SERVICE_DOCS_URL_EN', 'PRIMARY_COLOR']"
render 'SERVICE_NAME="My Cloud"
SERVICE_STATUS_URL=https://status.example.com/
SERVICE_DOCS_URL=https://docs.example.com/
FOOTER_SITE_URL=https://example.com/
FOOTER_SITE_LABEL_RU=Сайт
PRIMARY_COLOR="#e2500a"
CARTO_API_KEY=carto-key'
check "frontend gets the footer, docs, status, name and color, and no CARTO_API_KEY" \
    "$(holds "set(env('frontend')) == set($FRONTEND_VARS) and env('frontend')['SERVICE_NAME'] == 'My Cloud' and env('frontend')['SERVICE_STATUS_URL'] == 'https://status.example.com/' and env('frontend')['PRIMARY_COLOR'] == '#e2500a'")"
check "the operator's footer link and labels reach it, one label serving both languages" \
    "$(holds "json.loads(env('frontend')['FOOTER_LINKS'])[0]['url'] == 'https://example.com/' and json.loads(env('frontend')['FOOTER_TRANSLATIONS_RU'])['mainSiteLink'] == 'Сайт' and json.loads(env('frontend')['FOOTER_TRANSLATIONS_EN'])['mainSiteLink'] == 'Сайт'")"
check "the English docs link falls back to SERVICE_DOCS_URL" \
    "$(holds "env('frontend')['SERVICE_DOCS_URL'] == 'https://docs.example.com/' and env('frontend')['SERVICE_DOCS_URL_EN'] == 'https://docs.example.com/'")"
render ''
check "nothing set — 2.0.1 defaults: product name, no status, Wiren Board site and wiki" \
    "$(holds "env('frontend')['SERVICE_NAME'] == 'Wiren Board Cloud' and env('frontend')['SERVICE_STATUS_URL'] == '' and json.loads(env('frontend')['FOOTER_LINKS'])[0]['url'] == 'https://wirenboard.com/' and env('frontend')['SERVICE_DOCS_URL'] == 'https://wirenboard.com/wiki/Wiren_Board_Cloud'")"
render 'FOOTER_SITE_URL=
SERVICE_DOCS_URL='
check "an empty FOOTER_SITE_URL and SERVICE_DOCS_URL stay empty — the UI hides those links" \
    "$(holds "json.loads(env('frontend')['FOOTER_LINKS'])[0]['url'] == '' and env('frontend')['SERVICE_DOCS_URL'] == '' and env('frontend')['SERVICE_DOCS_URL_EN'] == ''")"

echo
echo "branding files are written by the backend"
mounts='lambda name: {(v.get("target"), v.get("read_only", False)) for v in s[name].get("volumes", []) if v.get("type") == "bind"}'
check "backend mounts /branding writable" "$(holds "('/branding', False) in ($mounts)('backend')")"
check "frontend and webssh mount it read-only" \
    "$(holds "('/branding', True) in ($mounts)('frontend') and ('/branding', True) in ($mounts)('webssh')")"
check "backend starts only after branding-init handed /branding to nobody" \
    "$(holds "s['backend']['depends_on']['branding-init']['condition'] == 'service_completed_successfully' and str(s['branding-init'].get('user')) == '0:0' and 'chown nobody' in ' '.join(s['branding-init']['entrypoint'])")"
check "and leaves it readable to the frontend and webssh" \
    "$(holds "'chmod 755 /branding' in ' '.join(s['branding-init']['entrypoint'])")"

echo
echo "outbound proxy"
render ''
check "no proxy configured — HTTPS_PROXY is empty" "$(holds "env('backend').get('HTTPS_PROXY') == '' and env('worker').get('HTTPS_PROXY') == ''")"
check "and NO_PROXY holds the internal names alone, with no trailing comma" "$(holds "env('backend')['NO_PROXY'].endswith(',webssh')")"
check "an unset NO_PROXY draws no compose warning" \
    "$(cd "$WORK/case" && env -i PATH="$PATH" HOME="$HOME" docker compose config -q 2>&1 | grep -q NO_PROXY && echo 1 || echo 0)"
render 'HTTPS_PROXY=http://proxy.corp:3128
NO_PROXY=.corp.local'
check "backend and worker go through the proxy" \
    "$(holds "env('backend')['HTTPS_PROXY'] == 'http://proxy.corp:3128' and env('worker')['HTTPS_PROXY'] == 'http://proxy.corp:3128'")"
INTERNAL='["localhost", "127.0.0.1", "postgres", "timescale", "redis", "seaweedfs", "clients-grafana", "tunnel", "tunnel-webhooks-backend", "backend", "webssh"]'
check "internal names bypass it, and the operator's NO_PROXY is kept" \
    "$(holds "all(h in env(b)['NO_PROXY'].split(',') for b in ['backend', 'worker'] for h in $INTERNAL + ['.corp.local'])")"

echo
echo "web console settings (CLOUD-980)"
WEBSSH='{"WS_RESUME_GRACE": "600", "WS_RESUME_GRACE_PAGE_CLOSED": "150", "WS_RESUME_BUFFER_SIZE": "65536", "WS_RESUME_MAX_DETACHED": "3", "WS_RESUME_BUSY_PING_TIMEOUT": "3", "SSH_CHANNEL_TIMEOUT": "15", "SFTP_TIMEOUT": "60", "DELETE_TIMEOUT": "120"}'
render 'WS_RESUME_GRACE=900
SFTP_TIMEOUT=90'
check "a set value reaches webssh" \
    "$(holds "env('webssh')['WS_RESUME_GRACE'] == '900' and env('webssh')['SFTP_TIMEOUT'] == '90'")"
render "$(python3 -I -c 'import json,sys; print("\n".join(k + "=" for k in json.loads(sys.argv[1])))' "$WEBSSH")"
check "an empty value never reaches webssh — its default is passed instead" \
    "$(holds "all(env('webssh').get(k) == v for k, v in $WEBSSH.items())")"

echo
echo "the rest of the backend settings"
render ''
check "agent_backend gets 2m10s to finish long polls on stop" \
    "$(holds "s['agent_backend'].get('stop_grace_period') == '2m10s'")"
check "the backend and the workers get 30 seconds to stop" \
    "$(holds "all(s[n].get('stop_grace_period') == '30s' for n in ('backend', 'tunnel-webhooks-backend', 'worker', 'worker-metrics', 'worker-grafana', 'worker-email'))")"
check "EMAIL_FALLBACK_URLS empty by default, for the backend and the email worker" \
    "$(holds "env('backend')['EMAIL_FALLBACK_URLS'] == '' and env('worker-email')['EMAIL_FALLBACK_URLS'] == ''")"
check "the WB-internal telemetry flag is not in the shipped compose" \
    "$(holds "all('METRICS_INTERNAL_TESTING' not in env(n) for n in s)")"
render 'EMAIL_FALLBACK_URLS=smtp+tls://u:p@relay.example.com:587'
check "and EMAIL_FALLBACK_URLS is taken from .env" \
    "$(holds "env('worker-email')['EMAIL_FALLBACK_URLS'].startswith('smtp+tls://')")"

echo
echo "bundled S3 storage"
render $'MINIO_ROOT_USER=legacy_user\nMINIO_ROOT_PASSWORD=legacy_password_123'
check "no MinIO or mc image is left" \
    "$(holds "not any(('minio' in v.get('image', '').lower() or '/mc:' in v.get('image', '')) for v in s.values())")"
check "every backend container gets MINIO_ROOT_* as its S3 keys and talks to seaweedfs" \
    "$(holds "all(env(b)['AWS_ACCESS_KEY_ID'] == 'legacy_user' and env(b)['AWS_SECRET_ACCESS_KEY'] == 'legacy_password_123' and env(b)['AWS_S3_ENDPOINT_URL'] == 'http://seaweedfs:8333' for b in $BACKENDS)")"
check "seaweedfs takes the same keys" \
    "$(holds "env('seaweedfs')['AWS_ACCESS_KEY_ID'] == 'legacy_user' and env('seaweedfs')['AWS_SECRET_ACCESS_KEY'] == 'legacy_password_123'")"
check "seaweedfs is on the storage network alone" "$(holds "sorted(s['seaweedfs']['networks']) == ['storage']")"
check "the storage network is a network of its own, with no way out" \
    "$(python3 -I -c 'import json, sys; n = json.load(open(sys.argv[1]))["networks"]; sys.exit(0 if n["storage"]["name"] != n["default"]["name"] and n["storage"].get("internal") else 1)' "$WORK/config.json"; echo $?)"
check "the storage network is joined only by the backend containers" \
    "$(holds "sorted(n for n, v in s.items() if 'storage' in (v.get('networks') or {}) and n != 'seaweedfs') == sorted($BACKENDS)")"
check "the backend containers stay on the main network too" \
    "$(holds "all('default' in s[b]['networks'] for b in $BACKENDS)")"
check "seaweedfs signs filer and volume access with keys made at start" \
    "$(holds "all(k in ' '.join(s['seaweedfs']['entrypoint']) for k in ('WEED_JWT_FILER_SIGNING_KEY', 'WEED_JWT_FILER_SIGNING_READ_KEY', 'WEED_JWT_SIGNING_KEY', 'WEED_JWT_SIGNING_READ_KEY'))")"
check "the backend waits for a healthy seaweedfs, given time to start" \
    "$(holds "s['backend']['depends_on']['seaweedfs']['condition'] == 'service_healthy' and s['seaweedfs']['healthcheck'].get('start_period')")"
check "the archives live on the named volume" \
    "$(holds "any(m.get('source') == 'seaweedfsData' and m.get('target') == '/data' for m in s['seaweedfs']['volumes'])")"

eval "$(grep '^DATA_SERVICES_RE=' "$ROOT/migration/upgrade.sh")"
check "upgrade.sh keeps seaweedfs up as data, not as the application" \
    "$([[ seaweedfs =~ $DATA_SERVICES_RE ]] && ! [[ backend =~ $DATA_SERVICES_RE ]]; echo $?)"
check "the release assets carry upgrade/, which make update reads" \
    "$(grep -qx '            upgrade/\*\*' "$ROOT/.github/workflows/make_release.yml"; echo $?)"
check "make restart removes the containers of services the files no longer list (2.0.x MinIO)" \
    "$(awk '/^restart:/{f=1; next} f && /^[a-z]/{exit} f' "$ROOT/Makefile" | grep -q 'docker compose down --remove-orphans'; echo $?)"

keys_case() { # existing .env content -> the S3 keys generate-s3-keys leaves
    rm -rf "$WORK/keys"; mkdir -p "$WORK/keys/scripts"
    cp "$ROOT/Makefile" "$ROOT/.env.example" "$ROOT/VERSION" "$WORK/keys/"
    cp "$ROOT/scripts/env.sh" "$WORK/keys/scripts/"
    printf 'ABSOLUTE_SERVER=cloud.example.com\n%s' "$1" > "$WORK/keys/.env"
    make -C "$WORK/keys" generate-s3-keys >/dev/null 2>&1
    grep -E '^MINIO_ROOT_(USER|PASSWORD)=' "$WORK/keys/.env" | tr '\n' ' '
}
first="$(keys_case '')"
check "a fresh .env gets S3 keys" \
    "$([[ $first =~ ^MINIO_ROOT_USER=[A-Za-z0-9]{20}\ MINIO_ROOT_PASSWORD=[A-Za-z0-9]{40}\ $ ]] && echo 0 || echo 1)"
check "the keys are random" "$([ "$(keys_case '')" != "$first" ] && echo 0 || echo 1)"
check "keys already in .env are kept" \
    "$([ "$(keys_case $'MINIO_ROOT_USER=legacy_user\nMINIO_ROOT_PASSWORD=legacy_password_123\n')" = \
        "MINIO_ROOT_USER=legacy_user MINIO_ROOT_PASSWORD=legacy_password_123 " ] && echo 0 || echo 1)"
check "generate-env runs it" \
    "$(awk '/^generate-env:/{f=1; next} f && /^[a-z]/{exit} f && /generate-s3-keys/{found=1} END {exit !found}' "$ROOT/Makefile"; echo $?)"

echo
if [ "$failures" -eq 0 ]; then echo "all compose env checks passed"; else echo "$failures compose env check(s) failed"; exit 1; fi
