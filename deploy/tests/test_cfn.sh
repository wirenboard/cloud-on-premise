#!/usr/bin/env bash
# Тест CloudFormation-шаблона: onprem.yaml не устарел; cfn-lint; UserData после подстановки Fn::Sub
# побайтно равен рендеру модуля Terraform (два набора значений); размер UserData < 16 КБ.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
cf=$here/../cloudformation
. "${TOOLS_ENV:-/work/tools/env.sh}"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*"; exit 1; }

"$cf/build.sh" "$tmp/onprem.yaml"
cmp -s "$tmp/onprem.yaml" "$cf/onprem.yaml" || fail "onprem.yaml устарел или правлен руками: запустите deploy/cloudformation/build.sh"
echo "ok built-is-current"
"${CFN_LINT:-/work/tools/cfn/bin/cfn-lint}" "$cf/onprem.template.yaml" "$cf/onprem.yaml" || fail cfn-lint
echo "ok cfn-lint"
# AdminEmail и Domain попадают в shell внутри '...' — шаблон не должен пропускать кавычки и подстановки
python3 -I - "$cf/onprem.template.yaml" <<'PY' || fail "AllowedPattern"
import re, sys, yaml
class L(yaml.SafeLoader): pass
L.add_multi_constructor("!", lambda l, s, n: None)
p = yaml.load(open(sys.argv[1]), Loader=L)["Parameters"]
em, dm = (re.compile(p[k]["AllowedPattern"]) for k in ("AdminEmail", "Domain"))
for bad in ["o'b@x.org", "a$(id)@x.org", "a`id`@x.org", 'a"b@x.org', "a\\b@x.org", "a b@x.org", "a@b", "a@x.org\n;id"]:
    assert not em.fullmatch(bad), bad
for good in ["admin@example.com", "o.brien+x@mail.example.org"]:
    assert em.fullmatch(good), good
for bad in ["a'b.example.com", "x.com;id", "EXAMPLE.COM", "a b.com", "x"]:
    assert not dm.fullmatch(bad), bad
PY
echo "ok pattern-no-shell-chars"

cp -r "$here/../../deploy" "$tmp/deploy"
cd "$tmp/deploy/cloudformation/render"
tofu init -input=false >/dev/null
n=0
while IFS='|' read -r domain email zone region stack tls; do
  n=$((n+1))
  tofu apply -auto-approve -input=false -var "domain=$domain" -var "admin_email=$email" \
    -var "stack_name=$stack" -var "zone_id=$zone" -var "region=$region" -var "tls_mode=$tls" >/dev/null
  tofu output -raw user_data > "$tmp/tf$n.txt"
  python3 -I - "$cf/onprem.yaml" "$domain" "$email" "$zone" "$region" "$stack" "$tls" "$tmp/cf$n.txt" <<'PY'
import sys, yaml
path, domain, email, zone, region, stack, tls, out = sys.argv[1:]
class L(yaml.SafeLoader): pass
def tag(loader, suffix, node):          # теги CloudFormation: нужны только Sub и значения, остальное — как есть
    if isinstance(node, yaml.ScalarNode): return {suffix: loader.construct_scalar(node)}
    if isinstance(node, yaml.SequenceNode): return {suffix: loader.construct_sequence(node, deep=True)}
    return {suffix: loader.construct_mapping(node, deep=True)}
L.add_multi_constructor("!", tag)
t = yaml.load(open(path), Loader=L)
ud = t["Resources"]["Instance"]["Properties"]["UserData"]["Fn::Base64"]["Fn::Sub"]
text, vars_ = ud
assert list(vars_) == ["ZoneId"], vars_
import re
vals = {"Domain": domain, "AdminEmail": email, "AWS::Region": region, "AWS::StackName": stack, "ZoneId": zone, "TlsMode": tls}
def sub(m):
    k = m.group(1)
    if k.startswith("!"): return "${" + k[1:] + "}"      # ${!X} → ${X}
    return vals[k]
res = re.sub(r"\$\{([^}]*)\}", sub, text)
open(out, "w").write(res)
PY
  cmp "$tmp/tf$n.txt" "$tmp/cf$n.txt" || fail "набор $n: UserData CloudFormation != рендер Terraform"
  grep -q "^      ADMIN_PASSWORD=''$" "$tmp/cf$n.txt" || fail "набор $n: ADMIN_PASSWORD в UserData не пуст"
  grep -q "^      ADMIN_PASSWORD_MODE='generate'$" "$tmp/cf$n.txt" || fail "набор $n: нет режима generate"
  grep -q "^      STATUS_SSM_PATH='/onprem/$stack/status'$" "$tmp/cf$n.txt" && grep -q "^      DNS_WAIT_HOURS='72'$" "$tmp/cf$n.txt" || fail "набор $n: статус/срок ожидания"
  grep -q "^      TLS_MODE='$tls'$" "$tmp/cf$n.txt" || fail "набор $n: TLS_MODE != $tls"
  grep -q "^      ADMIN_PASSWORD_SSM_PATH='/onprem/$stack/admin-password'$" "$tmp/cf$n.txt" || fail "набор $n: путь SSM"
  sz=$(wc -c < "$tmp/cf$n.txt"); [ "$sz" -lt 16000 ] || fail "UserData $sz байт (лимит AWS 16384)"
  echo "ok set$n equal-to-terraform ($sz bytes)"
done <<'SETS'
cloud.example.com|admin@example.com|Z0123456789ABC|eu-west-1|onprem-prod|letsencrypt-dns
wb.sub.example.org|o.brien+x@mail.example.org|Z9ZZZZZZZZZZ|us-east-1|My-Cloud-2|self-signed
SETS
