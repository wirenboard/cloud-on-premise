#!/usr/bin/env bash
# Разворачивает onprem.yaml в эмуляторе moto (сервер на локальном порту), проверяет CREATE_COMPLETE, выходы и ресурсы.
# Это не AWS: moto не проверяет права IAM, DNS и cloud-init — только что стек собирается и ресурсы создаются.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); cf=$here/../cloudformation
V=${CFN_VENV:-/work/tools/cfn}
port=${MOTO_PORT:-5077}
"$V/bin/moto_server" -H 127.0.0.1 -p "$port" >/tmp/moto.$$.log 2>&1 & pid=$!
trap 'kill $pid 2>/dev/null; rm -f /tmp/moto.$$.log' EXIT
for _ in $(seq 40); do curl -s "http://127.0.0.1:$port/moto-api/" >/dev/null && break; sleep 0.5; done
AWS_ACCESS_KEY_ID=t AWS_SECRET_ACCESS_KEY=t AWS_DEFAULT_REGION=us-east-1 ENDPOINT="http://127.0.0.1:$port" \
  "$V/bin/python" -I - "$cf/onprem.yaml" <<'PY'
import sys, os, boto3, time
ep = os.environ["ENDPOINT"]
cfn = boto3.client("cloudformation", endpoint_url=ep)
ec2 = boto3.client("ec2", endpoint_url=ep)
ami = ec2.describe_images()["Images"][0]["ImageId"]
body = open(sys.argv[1]).read()
# moto не умеет GetAtt Zone.NameServers: ломает вычисление ВСЕХ выходов стека (проверено по одному). Для опыта убираем только его.
import re
body_full = body
body = re.sub(r"  NameServers:\n(    .*\n)+", "", body)
assert body != body_full
def deploy(name, params):
    cfn.create_stack(StackName=name, TemplateBody=body, Capabilities=["CAPABILITY_IAM"],
                     Parameters=[{"ParameterKey": k, "ParameterValue": v} for k, v in params.items()])
    for _ in range(60):
        st = cfn.describe_stacks(StackName=name)["Stacks"][0]
        if not st["StackStatus"].endswith("IN_PROGRESS"): break
        time.sleep(1)
    if st["StackStatus"] != "CREATE_COMPLETE":
        for e in cfn.describe_stack_events(StackName=name)["StackEvents"]:
            if "FAILED" in e["ResourceStatus"]: print(e["LogicalResourceId"], e.get("ResourceStatusReason"))
        sys.exit(f"FAIL {name}: {st['StackStatus']}")
    out = {o["OutputKey"]: o["OutputValue"] for o in st.get("Outputs", [])}
    res = cfn.list_stack_resources(StackName=name)["StackResourceSummaries"]
    print(f"ok {name}: CREATE_COMPLETE, ресурсов {len(res)}, выходы: {sorted(out)}")
    return out, res
base = {"ImageId": ami, "Domain": "cloud.example.com", "AdminEmail": "admin@example.com", "SshCidr": "203.0.113.7/32", "UsageReportingConsent": "Accept"}
out, res = deploy("t-new", base)
types = [r["ResourceType"] for r in res]
assert types.count("AWS::Route53::RecordSet") == 5 and "AWS::EC2::Instance" in types
for k in ("Url","PublicIp","InstanceId","AdminLogin","AdminPasswordParameter","AdminPasswordCommand","Status","StatusCommand"): assert out.get(k), (k, out)
assert out["Url"] == "https://cloud.example.com" and "/onprem/t-new/admin-password" in out["AdminPasswordCommand"], out
# стек без SSH-ключа и с существующей зоной: другая ветка условий
vpc = ec2.describe_vpcs()["Vpcs"][0]["VpcId"]
sn = ec2.describe_subnets()["Subnets"][0]["SubnetId"]
r53 = boto3.client("route53", endpoint_url=ep)
z = r53.create_hosted_zone(Name="example.org.", CallerReference="x")["HostedZone"]["Id"].split("/")[-1]
out2, res2 = deploy("t-existing", {**base, "Domain": "cloud.example.org", "HostedZoneId": z, "ExistingVpcId": vpc, "ExistingSubnetId": sn})
t2 = [r["ResourceType"] for r in res2]  # moto показывает пропущенные условием ресурсы с пустым типом
assert "AWS::Route53::HostedZone" not in t2 and "AWS::EC2::VPC" not in t2 and "AWS::EC2::Instance" in t2 and t2.count("") >= 9, t2
assert "AWS::EC2::VPC" in types and "AWS::Route53::HostedZone" in types
inst = ec2.describe_instances(Filters=[{"Name": "tag:aws:cloudformation:stack-name", "Values": ["t-new"]}])["Reservations"]
tags = {t["Key"]: t["Value"] for r in inst for i in r["Instances"] for t in i.get("Tags", [])} if inst else {}
if not inst:  # moto может не ставить системный тег стека — ищем по Name
    inst = ec2.describe_instances(Filters=[{"Name": "tag:Name", "Values": ["t-new"]}])["Reservations"]
    tags = {t["Key"]: t["Value"] for r in inst for i in r["Instances"] for t in i.get("Tags", [])}
assert tags.get("onprem:usage-reporting-consent") == "Accept", tags
print("ok consent-tag")
# неверные значения отсекаются до создания
for k, v in (("SshCidr", "0.0.0.0/0"), ("Domain", "A b"), ("InstanceType", "t2.nano"), ("UsageReportingConsent", "Decline")):
    try:
        cfn.create_stack(StackName="bad-" + k.lower(), TemplateBody=body, Capabilities=["CAPABILITY_IAM"],
            Parameters=[{"ParameterKey": a, "ParameterValue": b} for a, b in {**base, k: v}.items()])
        print(f"NOTE moto не отклонил {k}={v} (moto не проверяет AllowedPattern/AllowedValues)")
    except Exception as e: print(f"ok bad-{k}: отклонён")
PY
echo PASS
