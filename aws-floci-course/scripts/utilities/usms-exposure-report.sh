#!/usr/bin/env bash
# USMS exposure report (Lab 09 Exercise 3).
#
# One line per network interface in usms-vpc, with a verdict COMPUTED from three facts and
# never from a name, a tag or a description:
#   1. the route table of the interface's subnet (explicit association, else the VPC's main table)
#      -> does 0.0.0.0/0 or ::/0 go to an internet gateway?
#   2. whether the interface has a public address (ENI association, Elastic IP, or the instance's)
#   3. the ingress rules of every security group on it -> does any admit 0.0.0.0/0 or ::/0?
#
# Verdicts:
#   EXPOSED      igw route + public address + an ingress rule from the internet
#   ADDRESSABLE  igw route + public address, but NOTHING admits the internet. Packets can arrive and
#                are dropped. Not EXPOSED, because a security group (or a NAT gateway, which has no
#                group and drops all unsolicited inbound) is a real control; not ISOLATED either,
#                because one added rule makes it EXPOSED with no routing or addressing change.
#   INTERNAL     igw route, no public address: reachable only from inside the VPC
#   ISOLATED     no igw route on the subnet: the internet has no path in, whatever the rules say
#   REVIEW       a security group on it could not be read; never guessed as safe
#
# Floci creates interfaces only for EC2 instances. The load balancer's nodes, the NAT gateway and
# the Fargate tasks are therefore listed from their own APIs (ALB subnets, NAT subnet + EIP, the
# service's awsvpcConfiguration), marked "(no ENI on this build)", and judged by the same rules.
#
# Runs from any directory, takes no arguments, hard-codes no IDs. Read-only.
# Writes outputs/lab-09-exposure.json (git-ignored).
#
# set -uo pipefail WITHOUT -e: several lookups are optional on some builds (ECS, ELBv2, Elastic
# IPs). A failed optional call should cost a few rows, not abort the whole report; each call's
# result is checked explicitly instead, and an unreadable security group becomes REVIEW.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1090
source "$REPO_ROOT/configs/course.env" 2>/dev/null || true
# shellcheck disable=SC1090
source "$REPO_ROOT/configs/lab-02.env" 2>/dev/null || true
# shellcheck disable=SC1090
source "$REPO_ROOT/configs/lab-04.env" 2>/dev/null || true

VPC="${USMS_VPC_ID:-}"
if [ -z "$VPC" ] || [ "$VPC" = "none" ]; then
  VPC=$(aws ec2 describe-vpcs --filters Name=tag:Name,Values=usms-vpc --query 'Vpcs[0].VpcId' --output text 2>/dev/null)
fi
[ -n "$VPC" ] && [ "$VPC" != "None" ] || { echo "cannot find usms-vpc" >&2; exit 2; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

get() {   # get <file> <aws args...>: save JSON, or {} if the call is unavailable
  local f="$TMP/$1"; shift
  aws "$@" --output json > "$f" 2>/dev/null || echo '{}' > "$f"
}

get enis.json   ec2 describe-network-interfaces --filters "Name=vpc-id,Values=$VPC"
get sgs.json    ec2 describe-security-groups    --filters "Name=vpc-id,Values=$VPC"
get rts.json    ec2 describe-route-tables       --filters "Name=vpc-id,Values=$VPC"
get subs.json   ec2 describe-subnets            --filters "Name=vpc-id,Values=$VPC"
get inst.json   ec2 describe-instances          --filters "Name=vpc-id,Values=$VPC"
get eips.json   ec2 describe-addresses
get nats.json   ec2 describe-nat-gateways       --filter  "Name=vpc-id,Values=$VPC"
get albs.json   elbv2 describe-load-balancers
CLUSTER="${USMS_ECS_CLUSTER:-usms-ecs-cluster}"
SERVICE="${USMS_ENROLMENT_SERVICE:-usms-enrolment-svc}"
get svc.json    ecs describe-services --cluster "$CLUSTER" --services "$SERVICE"

# A group referenced by an interface but not in the VPC listing (another VPC, or deleted):
# try to read it once by ID, so it is "not cached" rather than silently missing.
python3 - "$TMP" << 'PY' > "$TMP/missing.txt"
import json, sys, os
t = sys.argv[1]
have = {g["GroupId"] for g in json.load(open(f"{t}/sgs.json")).get("SecurityGroups", [])}
want = set()
for e in json.load(open(f"{t}/enis.json")).get("NetworkInterfaces", []):
    want |= {g["GroupId"] for g in e.get("Groups", [])}
print(" ".join(sorted(want - have)))
PY
for g in $(cat "$TMP/missing.txt"); do
  get "sg-extra-$g.json" ec2 describe-security-groups --group-ids "$g"
done

python3 - "$TMP" "$VPC" "$REPO_ROOT/outputs/lab-09-exposure.json" << 'PY'
import json, sys, glob, os
t, vpc, out_json = sys.argv[1], sys.argv[2], sys.argv[3]
L = lambda f, k: json.load(open(f"{t}/{f}")).get(k, []) if os.path.exists(f"{t}/{f}") else []

groups = {g["GroupId"]: g for g in L("sgs.json", "SecurityGroups")}
for f in glob.glob(f"{t}/sg-extra-*.json"):
    for g in json.load(open(f)).get("SecurityGroups", []):
        groups[g["GroupId"]] = g

subnets = {s["SubnetId"]: s for s in L("subs.json", "Subnets")}
rts = L("rts.json", "RouteTables")
main_rt = next((r for r in rts if any(a.get("Main") for a in r.get("Associations", []))), None)
rt_for = {}
for r in rts:
    for a in r.get("Associations", []):
        if a.get("SubnetId"):
            rt_for[a["SubnetId"]] = r

def igw_route(subnet_id):
    rt = rt_for.get(subnet_id) or main_rt        # no explicit association -> the main table
    if rt is None:
        return False, "no route table"
    for r in rt.get("Routes", []):
        if r.get("DestinationCidrBlock") == "0.0.0.0/0" or r.get("DestinationIpv6CidrBlock") == "::/0":
            if (r.get("GatewayId") or "").startswith("igw-"):
                return True, "igw route"
    return False, "no igw route on subnet"

def internet_ingress(group_ids):
    """(ports admitting the internet, total ingress rule count, unreadable groups)"""
    ports, total, missing = [], 0, []
    for gid in group_ids:
        g = groups.get(gid)
        if g is None:
            missing.append(gid); continue
        for p in g.get("IpPermissions", []):
            srcs = ([r.get("CidrIp") for r in p.get("IpRanges", [])] +
                    [r.get("CidrIpv6") for r in p.get("Ipv6Ranges", [])])
            total += len(srcs) + len(p.get("UserIdGroupPairs", [])) + len(p.get("PrefixListIds", []))
            if any(s in ("0.0.0.0/0", "::/0") for s in srcs):
                lo, hi = p.get("FromPort"), p.get("ToPort")
                ports.append("all" if lo is None or p.get("IpProtocol") == "-1"
                             else (str(lo) if lo == hi else f"{lo}-{hi}"))
    return sorted(set(ports), key=lambda x: (len(x), x)), total, missing

instances = {}
for r in L("inst.json", "Reservations"):
    for i in r.get("Instances", []):
        instances[i["InstanceId"]] = i
eip_by_instance = {a["InstanceId"]: a["PublicIp"] for a in L("eips.json", "Addresses") if a.get("InstanceId")}
eip_by_alloc = {a["AllocationId"]: a["PublicIp"] for a in L("eips.json", "Addresses") if a.get("AllocationId")}

def verdict(subnet_id, public, group_ids, has_groups=True):
    igw, why = igw_route(subnet_id)
    ports, total, missing = internet_ingress(group_ids) if has_groups else ([], 0, [])
    if missing:
        return "REVIEW", f"security group(s) {','.join(missing)} unreadable - not assumed safe"
    if not igw:
        return "ISOLATED", why
    if not public:
        return "INTERNAL", "igw route, but no public address"
    if ports:
        return "EXPOSED", f"igw route + sg allows {','.join(ports)} from 0.0.0.0/0"
    if not has_groups:
        return "ADDRESSABLE", "igw route + public address, no security group; drops unsolicited inbound"
    if total == 0:
        return "ADDRESSABLE", "igw route + public address, but no ingress rule at all"
    return "ADDRESSABLE", "igw route + public address, no rule admits the internet"

rows = []
for e in L("enis.json", "NetworkInterfaces"):
    att = (e.get("Attachment") or {}).get("InstanceId")
    inst = instances.get(att) if att else None
    name = None
    if inst:
        name = {x["Key"]: x["Value"] for x in inst.get("Tags", [])}.get("Name")
        state = inst.get("State", {}).get("Name")
        if state in ("terminated", "shutting-down"):
            name = f"{name or att} ({state})"
    name = name or e.get("Description") or e["NetworkInterfaceId"]
    if not att:
        name += " (unattached)"
    public = ((e.get("Association") or {}).get("PublicIp")
              or (eip_by_instance.get(att) if att else None)
              or ((inst or {}).get("PublicIpAddress") if inst else None))
    gids = [g["GroupId"] for g in e.get("Groups", [])]
    v, why = verdict(e.get("SubnetId"), public, gids)
    rows.append({"name": name, "interface": e["NetworkInterfaceId"], "subnet": e.get("SubnetId"),
                 "private": e.get("PrivateIpAddress"), "public": public, "groups": gids,
                 "verdict": v, "reason": why, "source": "ENI"})

# Interfaces Floci does not create, from their owners' APIs.
for lb in L("albs.json", "LoadBalancers"):
    if lb.get("VpcId") not in (None, vpc):
        continue
    for az in lb.get("AvailabilityZones", []):
        if az.get("SubnetId") not in subnets:
            continue
        public = lb.get("DNSName") if lb.get("Scheme") == "internet-facing" else None
        v, why = verdict(az["SubnetId"], public, lb.get("SecurityGroups", []))
        rows.append({"name": f"alb node ({az.get('ZoneName','?')[-1]})", "interface": "(no ENI on this build)",
                     "subnet": az["SubnetId"], "private": None, "public": "internet-facing" if public else None,
                     "groups": lb.get("SecurityGroups", []), "verdict": v, "reason": why, "source": "ELBv2"})
for n in L("nats.json", "NatGateways"):
    if n.get("State") in ("deleted", "deleting"):
        continue
    addr = n.get("NatGatewayAddresses", [{}])[0]
    public = addr.get("PublicIp") or eip_by_alloc.get(addr.get("AllocationId"))
    v, why = verdict(n.get("SubnetId"), public, [], has_groups=False)
    rows.append({"name": n.get("NatGatewayId"), "interface": "(no ENI on this build)", "subnet": n.get("SubnetId"),
                 "private": addr.get("PrivateIp"), "public": public, "groups": [],
                 "verdict": v, "reason": why, "source": "NAT"})
for s in L("svc.json", "services"):
    net = (s.get("networkConfiguration") or {}).get("awsvpcConfiguration") or {}
    public_on = net.get("assignPublicIp") == "ENABLED"
    for sub in net.get("subnets", []):
        v, why = verdict(sub, "assigned" if public_on else None, net.get("securityGroups", []))
        rows.append({"name": f"enrolment task", "interface": f"(no ENI on this build; {s.get('runningCount',0)} running)",
                     "subnet": sub, "private": None, "public": "assigned" if public_on else None,
                     "groups": net.get("securityGroups", []), "verdict": v, "reason": why, "source": "ECS"})

order = {"EXPOSED": 0, "REVIEW": 1, "ADDRESSABLE": 2, "INTERNAL": 3, "ISOLATED": 4}
rows.sort(key=lambda r: (order[r["verdict"]], r["name"]))
print(f"== USMS exposure report - {vpc} - {len(rows)} interfaces ==")
for r in rows:
    print(f"{r['name']:<24} {(r['private'] or '-'):<12} {(r['public'] or '-'):<16} {r['verdict']:<12} {r['reason']}")
counts = {}
for r in rows:
    counts[r["verdict"]] = counts.get(r["verdict"], 0) + 1
print()
print("  ".join(f"{k}={counts.get(k,0)}" for k in order))
json.dump({"vpc": vpc, "interfaces": rows, "counts": counts}, open(out_json, "w"), indent=2)
PY
