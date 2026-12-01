#!/usr/bin/env bash
# The login check of make update on a real PostgreSQL, needs Docker: bash tests/test-login-check.sh
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
NAME="logincheck$$"
failures=0
trap 'docker rm -f "$NAME" >/dev/null 2>&1' EXIT

check() {
    if [ "$2" -eq 0 ]; then printf "  ok   %s\n" "$1"
    else printf "  FAIL %s\n" "$1"; failures=$((failures + 1)); fi
}

docker run -d --name "$NAME" -e POSTGRES_PASSWORD=x postgres:17-alpine >/dev/null || exit 1
# The image's init server takes only socket connections; the real one listens on TCP.
for _ in $(seq 60); do docker exec "$NAME" pg_isready -h 127.0.0.1 -U postgres >/dev/null 2>&1 && break; sleep 1; done
psql() { docker exec -i "$NAME" psql -h 127.0.0.1 -U postgres -v ON_ERROR_STOP=1 -At -F ' ' "$@"; }
login_check() { psql < "$ROOT/upgrade/2.1.0/logins-differ-only-by-case.sql"; }

psql -c "CREATE TABLE users_user (id integer PRIMARY KEY, username varchar(150) UNIQUE)" >/dev/null
psql -c "INSERT INTO users_user VALUES (1, 'ivan@example.com'), (2, 'petr@example.com')" >/dev/null
check "unique logins: nothing listed" "$([ -z "$(login_check)" ] && echo 0 || echo 1)"

psql -c "INSERT INTO users_user VALUES (3, 'Ivan@Example.com'), (4, 'Petr@example.org')" >/dev/null
out="$(login_check)"
check "a pair equal under lower() is listed, both accounts" \
    "$([ "$out" = "$(printf '3 Ivan@Example.com\n1 ivan@example.com')" ] && echo 0 || echo 1)"

psql -c "INSERT INTO users_user VALUES (5, 'ÉVA@example.com'), (6, 'éva@example.com')" >/dev/null
check "non-Latin letters are compared the way lower() does" "$(login_check | grep -c '^[56] ' | grep -qx 2; echo $?)"

echo
if [ "$failures" -eq 0 ]; then echo "all checks passed"; else echo "$failures check(s) failed"; exit 1; fi
