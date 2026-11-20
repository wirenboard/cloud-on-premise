#!/usr/bin/env bash
# Все проверки deploy/ без облачного аккаунта, по очереди; итог — таблица и код возврата (0 — всё прошло, пропуски не ошибка).
# Инструменты: tofu (TOOLS_ENV), cfn-lint и moto (CFN_VENV), cfn-guard (CFN_GUARD). Нет инструмента — проверка помечается SKIP.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd); root=$(cd "$here/.." && pwd)
TOOLS_ENV=${TOOLS_ENV:-/work/tools/env.sh}
# shellcheck source=/dev/null
[ -f "$TOOLS_ENV" ] && . "$TOOLS_ENV"
CFN_VENV=${CFN_VENV:-/work/tools/cfn}
CFN_GUARD=${CFN_GUARD:-/work/tools/guard/cfn-guard-v3-x86_64-ubuntu-latest/cfn-guard}
export TOOLS_ENV CFN_VENV CFN_GUARD CFN_LINT=${CFN_LINT:-$CFN_VENV/bin/cfn-lint}
log=$(mktemp -d); trap 'rm -rf "$log"' EXIT
results=(); rc=0
step() { # имя, условие-наличия (команда), команда...
  local name=$1 need=$2; shift 2
  if ! eval "$need" >/dev/null 2>&1; then results+=("SKIP  $name (нет: $need)"); return; fi
  local t=$SECONDS
  if "$@" >"$log/$name" 2>&1; then results+=("PASS  $name ($((SECONDS-t)) с)")
  else results+=("FAIL  $name ($((SECONDS-t)) с), хвост:"); results+=("$(tail -15 "$log/$name" | sed 's/^/      /')"); rc=1; fi
}
step cloud_init "command -v tofu"            bash "$here/test_cloud_init.sh"
step cfn        "test -x $CFN_LINT && command -v tofu" bash "$here/test_cfn.sh"
step guard      "test -x $CFN_GUARD"         bash "$here/test_guard.sh"
step moto       "test -x $CFN_VENV/bin/moto_server" bash "$here/test_moto.sh"
for m in aws yandex selectel user-data; do
  d=$root/terraform/modules/$m
  ls "$d"/*.tftest.hcl >/dev/null 2>&1 || continue
  step "tofu_test_$m" "command -v tofu" bash -c "cd '$d' && tofu init -backend=false -input=false >/dev/null && tofu test -no-color"
done
printf '%s\n' "${results[@]}"
[ $rc = 0 ] && echo "ИТОГ: PASS" || echo "ИТОГ: FAIL"
exit $rc
