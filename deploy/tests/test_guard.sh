#!/usr/bin/env bash
# cfn-guard по правилам площадки: чистый шаблон — PASS, каждая нарочная порча — FAIL; SshCidr не пускает /0.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); cf=$here/../cloudformation
G=${CFN_GUARD:-/work/tools/guard/cfn-guard-v3-x86_64-ubuntu-latest/cfn-guard}
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*"; exit 1; }
run() { "$G" validate -d "$1" -r "$cf/guard/marketplace.guard" >/dev/null 2>&1; }
run "$cf/onprem.yaml" || fail "чистый шаблон не прошёл guard"; echo "ok guard-clean"
mut() { # имя, python-выражение над текстом s
  python3 -I -c "import sys;s=open(sys.argv[1]).read();n=eval(sys.argv[3]);assert n!=s,'мутация не применилась';open(sys.argv[2],'w').write(n)" "$cf/onprem.yaml" "$tmp/$1.yaml" "$2"
  if run "$tmp/$1.yaml"; then fail "испорченный '$1' прошёл guard"; fi; echo "ok guard-rejects-$1"
}
mut ssh-world   "s.replace('CidrIp: !Ref SshCidr','CidrIp: 0.0.0.0/0')"
mut imds-v1     "s.replace('HttpTokens: required','HttpTokens: optional')"
mut accesskey   "s.replace('\nOutputs:','\n  K:\n    Type: AWS::IAM::AccessKey\n    Properties: {UserName: x}\nOutputs:',1)"
mut ami-default "s.replace('Type: AWS::EC2::Image::Id','Type: AWS::EC2::Image::Id\n    Default: ami-0123456789abcdef0',1)"
mut mappings    "s.replace('\nResources:','\nMappings:\n  A: {us-east-1: {Id: ami-1}}\nResources:',1)"
mut cidr-default "s.replace('  SshCidr:\n    Type: String','  SshCidr:\n    Type: String\n    Default: 10.0.0.0/8',1)"
mut password-param "s.replace('\nParameters:','\nParameters:\n  DbPassword:\n    Type: String\n    NoEcho: true',1)"
mut unencrypted "s.replace('Encrypted: true','Encrypted: false')"
mut consent-default "s.replace('AllowedValues: [\"Accept\"]','AllowedValues: [\"Accept\"]\n    Default: Accept',1)"
mut consent-optional "s.replace('AllowedValues: [\"Accept\"]','AllowedValues: [\"Accept\", \"Decline\"]',1)"
mut consent-missing "s.replace('  UsageReportingConsent:\n    Type: String','  UsageConsentX:\n    Type: String',1)"
python3 -I - "$cf/onprem.template.yaml" <<'PY' || fail "SshCidr принимает /0"
import re, sys, yaml
class L(yaml.SafeLoader): pass
L.add_multi_constructor("!", lambda l, s, n: None)
r = re.compile(yaml.load(open(sys.argv[1]), Loader=L)["Parameters"]["SshCidr"]["AllowedPattern"])
for bad in ["0.0.0.0/0", "10.0.0.0/0", "0.0.0.0/7", "1.2.3.4", "1.2.3.4/33"]: assert not r.fullmatch(bad), bad
for good in ["203.0.113.7/32", "10.0.0.0/8", "192.168.0.0/16"]: assert r.fullmatch(good), good
PY
echo "ok sshcidr-rejects-wide"
echo PASS
