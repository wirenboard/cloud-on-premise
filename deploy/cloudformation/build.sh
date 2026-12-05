#!/usr/bin/env bash
# Собирает onprem.yaml: в onprem.template.yaml вместо заглушки UserData подставляется user-data из
# deploy/cloud-init (тот же модуль terraform/modules/user-data, что у Terraform) с метками CloudFormation.
# Использование: build.sh [выходной_файл]   (по умолчанию deploy/cloudformation/onprem.yaml)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=${1:-$here/onprem.yaml}
. "${TOOLS_ENV:-/work/tools/env.sh}"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
cp -r "$here/../../deploy" "$tmp/deploy"
cd "$tmp/deploy/cloudformation/render"
tofu init -input=false >/dev/null
# метки: ${Domain}, ${AdminEmail}, ${AWS::Region}, ${AWS::StackName} — параметры шаблона; ${ZoneId} — переменная Fn::Sub
tofu apply -auto-approve -input=false \
  -var 'domain=${Domain}' -var 'admin_email=${AdminEmail}' -var 'stack_name=${AWS::StackName}' \
  -var 'zone_id=${ZoneId}' -var 'region=${AWS::Region}' >/dev/null
tofu output -raw user_data > "$tmp/user-data.txt"
python3 -I - "$here/onprem.template.yaml" "$tmp/user-data.txt" "$out" <<'PY'
import re, sys
tpl, ud, out = (open(sys.argv[1]).read(), open(sys.argv[2]).read(), sys.argv[3])
# TLS_MODE модуль проверяет по списку, метку он не пропустит: рендерим со значением по умолчанию и меняем строку на метку
old = "      TLS_MODE='letsencrypt-dns'\n"
assert ud.count(old) == 1, "TLS_MODE в user-data не найден"
ud = ud.replace(old, "      TLS_MODE='${TlsMode}'\n")
# всё, что не метка из списка, экранируется для Fn::Sub
labels = ("Domain", "AdminEmail", "AWS::Region", "AWS::StackName", "ZoneId", "TlsMode")
ud = re.sub(r"\$\{(?!(?:%s)\})" % "|".join(map(re.escape, labels)), "${!", ud)
body = "".join(("              " + l if l.strip() else l) for l in ud.splitlines(True))
if not body.endswith("\n"):
    body += "\n"
block = (
    "      UserData:\n"
    "        Fn::Base64:\n"
    "          Fn::Sub:\n"
    "            - |\n" + body +
    "            - ZoneId: !If [NewZone, !Ref Zone, !Ref HostedZoneId]\n"
)
pat = re.compile(r"      UserData:\n        Fn::Base64: \|\n(?:          .*\n)+")
assert len(pat.findall(tpl)) == 1, "заглушка UserData не найдена"
res = pat.sub(lambda m: block, tpl)
res = res.replace("# Заготовка шаблона. UserData пока заглушка (Q4b.3 подставит текст из deploy/cloud-init).",
                  "# СОБРАННЫЙ ФАЙЛ: не править руками. Источник — onprem.template.yaml + deploy/cloud-init, сборка — build.sh.")
open(out, "w").write(res)
PY
