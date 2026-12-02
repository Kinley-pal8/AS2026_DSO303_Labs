# Lab 09 - Independent Exercises

Floci 1.7.0, support path A. Evidence for every exercise is in `outputs/lab-09-ex*.txt` (git-ignored); the screenshots are `screenshots/lab9/ex1.png` to `ex5.png`.

---

## Exercise 1 - Basic: finish the egress work on the web tier

**Document:** `policies/usms-app-sg-egress.json`, written with an **unquoted** heredoc. It must expand three identifiers now: the S3 prefix list, `usms-alb-sg` and `usms-db-sg`. It contains no IAM policy variable that needs to survive, and `grep -c '\$'` printed `0`.

| # | Requirement | Rule | Why this destination |
|---|---|---|---|
| 1 | S3 for Lab 10's transcripts | tcp/443 → `pl-63a5400a` | The gateway endpoint's managed prefix list, so S3 traffic is named precisely and never needs the internet |
| 2 | AWS endpoints over HTTPS, incl. STS | tcp/443 → `0.0.0.0/0` | Without interface endpoints, AWS APIs are public addresses; narrow it once ECR, Logs and STS endpoints exist |
| 3 | The enrolment API | tcp/80 → **`usms-alb-sg`** | Since Lab 05 the API's front door is the load balancer, not the tasks. A group reference stays right as ALB node addresses change |
| 4 | PostgreSQL on the data tier | tcp/5432 → `usms-db-sg` | The mirror image of `usms-db-sg`'s ingress from `usms-app-sg` |
| 5a | Name resolution | **udp**/53 → `10.0.0.2/32` | The Amazon resolver is the VPC CIDR base **+2** (`10.0.0.0/16` → `10.0.0.2`), one of the five addresses AWS reserves in Lab 02 (.0 network, .1 router, .2 DNS, .3 future, last broadcast). UDP comes first because every DNS query starts as one UDP datagram |
| 5b | Name resolution, fallback | **tcp**/53 → `10.0.0.2/32` | When an answer exceeds 512 bytes (or EDNS's limit) the resolver sets the TC bit and the client **retries over TCP**. DNSSEC and long CNAME chains do this. Without it, lookups fail intermittently |

**Order:** authorise the six rules first (six `sgr-` IDs returned), then revoke the default (`True`). If the revoke came first, the instance could initiate nothing in between: no DNS, no STS credential refresh, no database. That is the same cutover discipline as Steps 13 to 16.

**Proof** (`outputs/lab-09-ex1.txt`):

```text
usms-app-sg  (sg-d65bcc7ad6230c0b3)   interfaces: 2
    ingress:
        tcp/80        from 0.0.0.0/0
        tcp/443       from 0.0.0.0/0
        tcp/22        from sg:usms-bastion-sg
    egress:
        tcp/443       to   pl:pl-63a5400a
        tcp/443       to   0.0.0.0/0
        tcp/80        to   sg:usms-alb-sg
        tcp/5432      to   sg:usms-db-sg
        udp/53        to   10.0.0.2/32
        tcp/53        to   10.0.0.2/32
    HIGH ingress tcp/80 from 0.0.0.0/0
    HIGH ingress tcp/443 from 0.0.0.0/0
allow-all remaining: 0
verify-lab-09.sh  PASS=48  FAIL=2   (unchanged: the two Floci readback gaps)
verify-lab-02..05 unchanged
```

The default-egress MED is gone from `usms-app-sg`, and the ingress rules are untouched. **`169.254.169.254` needs no rule:** link-local traffic to the metadata service never leaves the host (the hypervisor answers it), so security groups do not evaluate it. That is why IMDS controls are hop limits and tokens, not firewall rules.

**Why `usms-bastion-sg`'s egress is different in kind:** a jump host's whole job is to **initiate** connections (SSH out to the instances it administers), so its egress is its function, not a side effect to minimise. Its destination should be **tcp/22 to the groups it administers** (`usms-app-sg`, and `usms-db-sg` if needed), as group references, not `0.0.0.0/0`. That way a compromised bastion cannot become a general-purpose pivot to the internet.

---

## Exercise 2 - Intermediate: the break-glass role, and the findings left open

### Part A: `usms-breakglass-role`

Files: `policies/trust-breakglass.json` and `policies/usms-breakglass-policy.json`, both unquoted heredocs with 0 dollar signs left.

| Requirement | How it is met | Read back |
|---|---|---|
| 1. Only `usms-admin-01` | `Principal: {"AWS": "arn:aws:iam::000000000000:user/usms-admin-01"}` | ✔ |
| 2. MFA | `"Bool": {"aws:MultiFactorAuthPresent": "true"}` | ✔ |
| 3. External ID | `"StringEquals": {"sts:ExternalId": "usms-breakglass-scaling"}` | ✔ |
| 4. Shortest max session | `--max-session-duration 3600`. IAM refuses 3599: `valid min value: 3600` | ✔ 3600 |
| 5. Permissions boundary | `USMSPermissionsBoundary` (with `create-role` and again with `put-role-permissions-boundary`) | Not readable on this build; the simulator returns `iam:CreateUser explicitDeny`, so it is evaluated |
| 6. Only Lab 06's suspend calls | `application-autoscaling:RegisterScalableTarget` (how Lab 06 Step 13 set `SuspendedState`) on `scalable-target/*` with `service-namespace = ecs`, plus `DescribeScalableTargets` to read the state before and after. No wildcard action | Simulator: Register on an ECS target **allowed**, on a DynamoDB target **implicitDeny**; Describe allowed; `DeleteScalingPolicy`, `ecs:UpdateService` implicitDeny |

**AND or OR?** Both conditions are keys in **one** `Condition` block, and IAM combines different condition operators in a block with **AND**. An assume-role call must carry MFA **and** the external ID. OR would let either one alone unlock the role, which would defeat the point of two deliberate steps.

**What `sts:ExternalId` buys in one account:** cross-account, it stops a confused-deputy vendor using your role for another customer. Within one account it is a **deliberate-intent token**. A script, an alias or a muscle-memory `aws sts assume-role` that happens to have the admin's MFA session cannot assume the role by accident; a human has to fetch the phrase from the runbook. It is a speed bump against accidents, not a secret, and it does nothing against a determined holder of the runbook.

The policy is ten seconds to read: one verb on one kind of resource, plus one read.

### Part B: the unconditioned service trusts

| Role | Decision | Detail |
|---|---|---|
| `usms-ecs-exec-role` | **Fixed** | `policies/trust-ecs-tasks-scoped.json` (the same document as Step 7). ECS sends `aws:SourceAccount` and `aws:SourceArn` when it assumes the execution role. The before copy is `outputs/lab-09-ecs-exec-role-trust-before.json`. Principal unchanged, 2 condition keys |
| `usms-lambda-exec-role` | **Fixed** | New `policies/trust-lambda-scoped.json`: `aws:SourceAccount = 000000000000`, `aws:SourceArn ArnLike arn:aws:lambda:us-east-1:000000000000:function:*`. Lambda sends both keys. Ready for Lab 10 |
| `usms-ec2-app-role` | **Accepted** | EC2 sends no `aws:SourceArn` or `aws:SourceAccount` when it vends instance-profile credentials through the metadata service, so a condition would lock out every instance. Compensating controls: `USMSDeployBase` denies passing anything to `ec2.amazonaws.com`, and IMDSv2 plus hop limit 1 (Step 11, not applicable here) |
| `usms-eks-node-role` | Accepted, same reason | Worker nodes are EC2 instances. Real fix: IRSA, so pods stop inheriting it |
| `AWSServiceRoleForEcsApplicationAutoscaling` | Accepted | Service-linked: AWS owns its trust policy, and IAM refuses to edit it |
| `usms-eks-cluster-role` | Accepted, **deferred** | Outside Section 3's EC2/ECS scope; review by 2026-12-31 |
| `usms-deploy-role`, `usms-breakglass-role` "no permissions boundary" (MED) | Accepted as a **false positive** | The boundary-only `explicitDeny` proves the boundary is evaluated, and `verify-lab-09.sh` still reports the readback gap, so it stays visible |

`configs/lab-09-accepted-findings.json` is **committed**, and every entry has `reason`, `compensating`, `decided` and `review_by`. `usms-iam-audit.sh` reads it (or `$USMS_IAM_ACCEPTED`), prints accepted findings as `ACC ... (was HIGH)` with the reason underneath, and leaves them out of the HIGH and MED counts:

```text
usms-ec2-app-role
    permissions boundary : NONE
    ACC  trust policy: service principal ec2.amazonaws.com with NO Condition (confused deputy)   (was HIGH)
         reason: EC2 does not send aws:SourceArn or aws:SourceAccount when it obtains instance-profile ...
HIGH=0  MED=32  ACCEPTED=6  roles=11           with the accepted file:    exit code 0
HIGH=4  MED=34  ACCEPTED=0  roles=11           without the accepted file: exit code 1
```

The second run proves the file is a decision list, not a switch: delete an entry and the finding is HIGH again, and the audit fails. `verify-lab-04.sh` stayed at `FAIL=0` after the two trust rewrites, because it asserts the principal and the principal did not change.

---

## Exercise 3 - Problem solving: the exposure report

`scripts/utilities/usms-exposure-report.sh` writes one line per interface and `outputs/lab-09-exposure.json`:

```text
== USMS exposure report - vpc-1e02eb31 - 9 interfaces ==
alb node (a)             -            internet-facing  EXPOSED      igw route + sg allows 80,443 from 0.0.0.0/0
alb node (b)             -            internet-facing  EXPOSED      igw route + sg allows 80,443 from 0.0.0.0/0
usms-web-01              172.19.0.5   54.77.99.130     EXPOSED      igw route + sg allows 80,443 from 0.0.0.0/0
usms-web-02              172.19.0.10  127.0.0.1        EXPOSED      igw route + sg allows 80,443 from 0.0.0.0/0
nat-d532d2be2a65644d8    -            54.129.103.210   ADDRESSABLE  igw route + public address, no security group; drops unsolicited inbound
enrolment task           -            -                ISOLATED     no igw route on subnet
enrolment task           -            -                ISOLATED     no igw route on subnet
usms-db-01               172.19.0.8   -                ISOLATED     no igw route on subnet
usms-db-02               172.19.0.11  -                ISOLATED     no igw route on subnet

EXPOSED=4  REVIEW=0  ADDRESSABLE=1  INTERNAL=0  ISOLATED=4
```

**How the verdict is computed** (never from a name, tag or description):
1. the subnet's route table (explicit association, otherwise the VPC's **main** table), and whether `0.0.0.0/0` or `::/0` goes to an `igw-`;
2. whether the interface has a public address (ENI association, then Elastic IP by instance, then the instance's `PublicIpAddress`);
3. whether any ingress rule on any of its groups admits `0.0.0.0/0` or `::/0`.

The labels are only for printing.

**Floci creates interfaces only for EC2 instances.** The ALB nodes come from `describe-load-balancers` (one per subnet, public if `internet-facing`), the NAT gateway from `describe-nat-gateways` (EIP by allocation), and the Fargate tasks from the service's `awsvpcConfiguration` (`assignPublicIp DISABLED`). All three go through the same `verdict()` function.

**Edge cases.** Floci supports neither `create-network-interface` nor `delete-network-interface`, so these were tested with a test-only `aws` wrapper that adds three fixture interfaces to the real listing. Nothing was created (`outputs/lab-09-ex3-edge.txt`):

| Case | Handling | Result |
|---|---|---|
| A group not in the VPC's cached listing | Read once more by ID; if still unreadable, the verdict is **REVIEW**, never "safe" | `REVIEW  security group(s) sg-0000000000uncached unreadable - not assumed safe` |
| No description | Name falls back to the instance's `Name` tag, then the description, then the interface ID | `eni-fixture-unattached` |
| No explicit route table association | The VPC's main table | `ISOLATED  no igw route on subnet` (the main table has no IGW route) |
| A lingering interface of a terminated instance | Labelled `(terminated)`, still classified on its own facts | `usms-db-02 (terminated) ... REVIEW` |
| Unattached | Labelled `(unattached)` | `INTERNAL  igw route, but no public address` |

**`set -uo pipefail` without `-e`**, with the reason in the header comment. ECS, ELBv2 and the Elastic IP calls are optional on some builds, and a failed optional lookup should cost a few rows, not the whole report. Each call's result is checked instead (`get()` writes `{}` on failure).

**The verdict for a public interface with no ingress rule at all is `ADDRESSABLE`, not EXPOSED.** Packets can reach it (IGW route and a public address), but a security group with no ingress rule drops every unsolicited packet. That is a working control, so calling it EXPOSED would cry wolf. It is not ISOLATED either: **one added rule** makes it EXPOSED with no routing or addressing change, which is the distinction a reviewer needs. The NAT gateway is the real example: it has no security group, and by design it drops all inbound connections it did not originate.

**From two directories, and after Exercise 1:** the output was identical from `~` and from `labs/lab-09-security/` (`diff` printed nothing). Exercise 1 changed only egress and the report reads only ingress, routes and addresses, so its result is unchanged.

---

## Exercise 4 - Challenge: the security review, for the Information Security Officer

*To: Information Security Officer · From: USMS platform team · Re: Lab 09 security review · 24 November 2026*

### First: the second front door

Two things accept connections from the internet:
- **the enrolment load balancer**, which is meant to;
- **`usms-web-01`** (and the Lab 03 practice copy `usms-web-02`), whose security group `usms-app-sg` admits HTTP and HTTPS from anyone, `0.0.0.0/0`.

That rule dates from Lab 02 Step 14, when the web server **was** the application. Since Lab 05 the enrolment service sits behind the load balancer, so the web server is now a second, older entrance with its own public address (`54.77.99.130`). It doesn't get the load balancer's health checks, its single listener rule, or its future TLS and WAF.

**Recommendation: it should no longer be reachable directly.** Put it behind the load balancer as a second target group, and admit port 80 only from `usms-alb-sg`.

**What would break:**
- anything that uses the instance's public address or Elastic IP directly (bookmarks, DNS records, monitoring probes);
- HTTPS straight to the instance, because the load balancer has only an HTTP:80 listener today;
- one existing automated check (`verify-lab-02.sh` asserts the open port-80 rule), which would be rewritten to assert the new intent.

**The other side:** a single front door is also a single point of failure and a single bill. If the load balancer or its listener is misconfigured, the web server's direct path is the only thing still serving, and moving it adds a target group and listener rule that cost money and can be got wrong. Both points are real, but they argue for operating the load balancer carefully, not for keeping an unmanaged public server.

### Second: what restricting outbound connections bought

**It prevents** these attacker behaviours from a compromised enrolment task, database server or load balancer:
1. **DNS tunnelling and other non-HTTPS exfiltration.** Data smuggled out over port 53, SMTP or a custom port has no rule to leave by (`usms-db-sg` and `usms-enrolment-sg` allow only tcp/443).
2. **A reverse shell on an arbitrary port.** The classic "connect back to my server on 4444" fails.
3. **Lateral movement from the load balancer.** It may now open connections only to the enrolment tasks (`usms-alb-sg` → `usms-enrolment-sg`), not to the database or the web server.

**It does not prevent:**
1. **Exfiltration over HTTPS.** Port 443 to anywhere is still open, so an attacker can POST stolen transcripts to their own web server. Stopping that needs **destination-name filtering**: AWS Network Firewall with a domain allow-list (≈ **$0.395 per endpoint-hour plus $0.065 per GB processed**, about $288 per AZ per month before traffic [1]), or an egress proxy, together with **VPC interface endpoints** for ECR, CloudWatch Logs and STS so AWS traffic never needs the internet (≈ **$0.01 per endpoint per AZ-hour plus $0.01 per GB**, about $7.30 per endpoint per AZ per month, so six endpoints across two AZs is ≈ $44 per month [2]).
2. **Misuse of legitimate access.** A compromised task reading transcripts with its own role's permissions sends no unusual packets. Only least-privilege permissions (Step 7's read-only split) and detection (below) address that.

So what we bought is the removal of the cheap, noisy exits. It is not a guarantee that data cannot leave.

### Third: who can read or write a transcript

| Principal | How it gets access | Read | Write | Granting document |
|---|---|---|---|---|
| `usms-ec2-app-role` (`usms-web-01`) | instance profile | ✔ | ✔ **and delete** | `USMSStudentDataReadWrite` (`policies/usms-student-data-rw-policy.json`) |
| `usms-ecs-task-role` (enrolment tasks) | ECS task role | ✔ | ✔ and delete | `USMSStudentDataReadWrite` |
| `usms-eks-node-role` (every pod on every EKS node) | node instance profile | ✔ | ✔ and delete | `USMSStudentDataReadWrite` |
| `usms-transcripts-reader-role` | ECS task role (new) | ✔ | ✘, **explicit Deny** | `USMSStudentDataReadOnly` (`policies/usms-student-data-ro-policy.json`) |
| `usms-lambda-exec-role` | Lambda execution role | ✔ (`GetObject`) | ✘ | `USMSLambdaBasic` (`policies/usms-lambda-basic-policy.json`) |
| `usms-developer-role` (assumable by `usms-dev-01` and `usms-admin-01`) | `s3:List*` on `*` | lists object **names** only | ✘ | `USMSDeveloperBase` v2 |
| `usms-audit-01`, **`usms-intern-01`** | group `usms-auditors` | ✔ | ✘ on real AWS | AWS-managed `ReadOnlyAccess` (includes `s3:Get*` and `s3:List*`) |
| account root | always | ✔ | ✔ | not policy-based |

**How we know the list is complete.** On real AWS the authoritative call is **`aws iam get-account-authorization-details`**: every user, group, role and policy in one response, which is what this table should be generated from. **IAM Access Analyzer** answers the same question from the **bucket's side**, including other accounts. Neither is implemented in the emulator this course runs on (both return "not supported"). Instead the table was built from three sources:
1. the role inventory (`outputs/lab-09-identity-inventory.json`);
2. `list-entities-for-policy` on every policy that names the bucket;
3. a manual pass over every user and group (`list-attached-user-policies`, `list-user-policies`, `list-attached-group-policies`).

The third pass found the auditor and intern row that the role-only audit tool cannot see. **The completeness claim is therefore only as good as that manual pass**, which is exactly why the real-AWS call matters. One more caveat: in this emulator `ReadOnlyAccess` is stored as `Allow *`, so a demonstration here would wrongly show the intern as an administrator. On real AWS the intern can still read every transcript, which is the finding.

### Fourth: knowing when something changes

Everything built in this review is **preventive**: it stops things. Nothing yet **detects** an attempt or a change. I would add, in this order:

| Control | Detects | Cost |
|---|---|---|
| **CloudTrail**, one multi-region trail of management events to an S3 bucket | Every API call: who changed a security group, attached a policy, or assumed a role, and when | First copy of management events **free**; S3 storage only [3] |
| **IAM Access Analyzer**, external access | Any resource (including the transcripts bucket) shared outside the account | External access analysis **free** [4] |
| **EventBridge rules → SNS** on `AuthorizeSecurityGroup*`, `AttachRolePolicy`, `UpdateAssumeRolePolicy`, `CreateAccessKey` | Alerts within minutes for the changes this review cares about | AWS management events on the default bus **free** [5]; SNS email negligible |
| **GuardDuty** | Unusual assume-role patterns, credential use from odd locations, crypto-mining and exfiltration-shaped traffic | 30-day free trial, then roughly **$4 per million CloudTrail events** plus VPC flow and DNS log volume [6] |
| **AWS Config** with managed rules (`restricted-ssh`, `vpc-default-security-group-closed`, `ec2-imdsv2-check`) | Drift: a rule reopened, IMDSv2 turned off | ≈ **$0.003 per configuration item** recorded plus $0.001 per rule evaluation [7] |
| **CloudTrail S3 data events** on the transcripts bucket | Who read which transcript | **$0.10 per 100,000 events** [3] |

**The morning after an incident, I would read, in order:**
1. CloudTrail for `AssumeRole`, `CreateAccessKey`, `AttachRolePolicy`, `UpdateAssumeRolePolicy` and `Authorize/RevokeSecurityGroup*` in the window. Who gained what?
2. CloudTrail S3 data events on `usms-student-data`. What was read or written, by which role session?
3. GuardDuty findings for the same window.
4. VPC Flow Logs for the affected interfaces, looking for large outbound tcp/443 transfers to unfamiliar addresses.

Then I would compare current IAM and security-group state against `policies/` and the audit scripts, to see what was changed and not changed back.

*References (us-east-1 list prices at the time of writing; check the pages before budgeting):*
[1] AWS Network Firewall pricing, https://aws.amazon.com/network-firewall/pricing/ ·
[2] AWS PrivateLink pricing, https://aws.amazon.com/privatelink/pricing/ ·
[3] AWS CloudTrail pricing, https://aws.amazon.com/cloudtrail/pricing/ ·
[4] IAM Access Analyzer pricing, https://aws.amazon.com/iam/access-analyzer/pricing/ ·
[5] Amazon EventBridge pricing, https://aws.amazon.com/eventbridge/pricing/ ·
[6] Amazon GuardDuty pricing, https://aws.amazon.com/guardduty/pricing/ ·
[7] AWS Config pricing, https://aws.amazon.com/config/pricing/

### The runbook: moving the web tier behind the load balancer (written, not run)

```bash
cd ~/aws-floci-course
for f in course lab-02 lab-03 lab-05 lab-09; do source configs/$f.env; done
LISTENER=$(aws elbv2 describe-listeners --load-balancer-arn "$USMS_ALB_ARN" \
  --query 'Listeners[?Port==`80`].ListenerArn | [0]' --output text)

# 1. A target group for the web tier (instance targets, HTTP 80, health check on /).
WEB_TG=$(aws elbv2 create-target-group --name usms-web-tg --protocol HTTP --port 80 \
  --vpc-id "$USMS_VPC_ID" --target-type instance --health-check-path / \
  --query 'TargetGroups[0].TargetGroupArn' --output text)

# 2. Register usms-web-01.
aws elbv2 register-targets --target-group-arn "$WEB_TG" --targets Id="$USMS_WEB_INSTANCE",Port=80

# 3. Allow the load balancer to REACH the web tier. Step 14 restricted usms-alb-sg's egress
#    to usms-enrolment-sg only, so without this the targets stay unhealthy.
aws ec2 authorize-security-group-egress --group-id "$USMS_ALB_SG" \
  --ip-permissions "IpProtocol=tcp,FromPort=80,ToPort=80,UserIdGroupPairs=[{GroupId=$USMS_APP_SG,Description='HTTP to the web tier'}]"

# 4. Allow the web tier to ACCEPT from the load balancer (authorise before revoking anything).
aws ec2 authorize-security-group-ingress --group-id "$USMS_APP_SG" \
  --ip-permissions "IpProtocol=tcp,FromPort=80,ToPort=80,UserIdGroupPairs=[{GroupId=$USMS_ALB_SG,Description='HTTP from the load balancer only'}]"

# 5. A listener rule for the portal's path, after the enrolment rule (priority 10).
aws elbv2 create-rule --listener-arn "$LISTENER" --priority 20 \
  --conditions Field=path-pattern,Values='/portal/*' \
  --actions Type=forward,TargetGroupArn="$WEB_TG"

# 6. Wait until the target is healthy THROUGH the load balancer, and test the path.
aws elbv2 wait target-in-service --target-group-arn "$WEB_TG" --targets Id="$USMS_WEB_INSTANCE"
curl -s -o /dev/null -w '%{http_code}\n' "http://$USMS_ALB_DNS/portal/"
```

> [!CAUTION]
> **Step 7: revoke direct HTTP and HTTPS from the internet**
>
> **What will be deleted:** the two `usms-app-sg` ingress rules tcp/80 and tcp/443 from `0.0.0.0/0` (Lab 02 Step 14).
> **What depends on it:** anything that reaches `usms-web-01` by its public address (bookmarks, DNS, monitoring), and all direct HTTPS, because the load balancer has no 443 listener.
> **Reversible?** Yes: one `authorize-security-group-ingress --protocol tcp --port 80 --cidr 0.0.0.0/0` (and the same for 443).
> **Effect on later labs:** `verify-lab-02.sh` asserts the port-80 rule and will report `FAIL=1` until its check is updated to "tcp/80 from `usms-alb-sg`".

```bash
# 7.
aws ec2 revoke-security-group-ingress --group-id "$USMS_APP_SG" \
  --ip-permissions 'IpProtocol=tcp,FromPort=80,ToPort=80,IpRanges=[{CidrIp=0.0.0.0/0}]' \
                   'IpProtocol=tcp,FromPort=443,ToPort=443,IpRanges=[{CidrIp=0.0.0.0/0}]'
aws ec2 describe-security-groups --group-ids "$USMS_APP_SG" --query 'SecurityGroups[0].IpPermissions' --output json
```

> [!CAUTION]
> **Step 8: release the web instance's Elastic IP**
>
> **What will be deleted:** the association and allocation of `usms-web-eip` (`$USMS_WEB_EIP_ALLOC`), the web server's public address.
> **What depends on it:** any DNS record or allow-list naming `54.77.99.130`, and SSH from outside, which already goes through `usms-bastion-sg`.
> **Reversible?** The association is; the **address is not**: a released Elastic IP is gone, and a new one will be a different address.
> **Effect on later labs:** `verify-lab-03.sh` checks the EIP allocation and will fail; Exercise 3's report will move `usms-web-01` from EXPOSED to INTERNAL.

```bash
# 8.
ASSOC=$(aws ec2 describe-addresses --allocation-ids "$USMS_WEB_EIP_ALLOC" --query 'Addresses[0].AssociationId' --output text)
aws ec2 disassociate-address --association-id "$ASSOC"
aws ec2 release-address --allocation-id "$USMS_WEB_EIP_ALLOC"

# 9. Prove it: one front door.
./scripts/utilities/usms-reachability-matrix.sh | grep -A3 -- '-> usms-app-sg'
./scripts/utilities/usms-exposure-report.sh | grep usms-web-01
```

---

## Exercise 5 - Integration: the bucket policy draft

`scripts/utilities/usms-bucket-policy-draft.sh` (committed) does four things:
- **derives** the bucket from `USMSStudentDataReadWrite`'s default document. Python finds the first `arn:aws:s3:::` resource, and **two shell parameter expansions** strip it (`${ARN#arn:aws:s3:::}`, then `${BUCKET%%/*}`), with a comment saying why: it is a fixed-prefix and first-slash cut, which needs no second interpreter;
- finds **every customer managed policy whose document names the bucket**: `USMSStudentDataReadWrite`, `USMSStudentDataReadOnly` and `USMSLambdaBasic`;
- walks the inventory for **every role granted any `s3:` action on the bucket or its objects**, rewriting wildcard resources (`usms-developer-role`'s `s3:List*` on `*`) to the bucket ARNs they match;
- writes the draft, checks it mechanically, and writes the readiness file. It applies nothing.

The script contains the literal bucket name **0** times and references credentials **0** times.

```text
valid JSON: outputs/lab-09-bucket-policy-draft.json (13 statements)
checks: PASS - every Principal is an ARN except the insecure-transport Deny; bucket ARN with and without /*
configs/lab-09.env exports: 17
resources other than the bucket ARNs: 0
```

The draft contains:
- **11 Allow statements**, one per role per resource level, each limited to the actions that role already has;
- **`DenyInsecureTransport`**, with `Principal: "*"` and `aws:SecureTransport = false`;
- **`DenyEveryoneElse`**, which uses `NotPrincipal` listing the six role ARNs and `arn:aws:iam::000000000000:root`. No principal is `"*"` except the transport Deny.

`outputs/lab-09-lab10-readiness.txt`:

```text
bucket name (from USMSStudentDataReadWrite's document): usms-student-data
transcripts policies: USMSLambdaBasic, USMSStudentDataReadOnly, USMSStudentDataReadWrite
  USMSLambdaBasic -> usms-lambda-exec-role
  USMSStudentDataReadOnly -> usms-transcripts-reader-role
  USMSStudentDataReadWrite -> usms-ec2-app-role, usms-ecs-task-role, usms-eks-node-role
role ARNs granted any s3: action on the bucket: (six, with their actions)
principal count: 6 roles (+ the account root in the NotPrincipal Deny)
what changes at create-bucket: when Lab 10 creates the bucket, these 6 roles can use the grants
above at once, and nothing restricts anyone else until the S3 configuration lab applies this draft.
```

`USMS_BUCKET_POLICY_DRAFT=outputs/lab-09-bucket-policy-draft.json` was appended to `configs/lab-09.env`, taking it from **16 to 17 exports**. Both outputs are git-ignored (`.gitignore:8:outputs/*`).

Two consequences to carry into the S3 lab:
- `DenyEveryoneElse` would also cut off `usms-audit-01` and `usms-intern-01` (Exercise 4's table). That is correct for the intern, but it means the auditors need a role of their own added to the list.
- On real AWS, a `NotPrincipal` Deny must also list the **assumed-role session** ARNs (`arn:aws:sts::000000000000:assumed-role/<role>/*`), or the roles' own sessions are denied. AWS's current guidance is `Principal "*"` with a `Condition` on `aws:PrincipalArn`. The exercise's constraint (no `"*"` outside the transport Deny) forced `NotPrincipal`, and this caveat goes with it.

**The two Denies, contrasted.**
- `USMSStudentDataReadOnly`'s Deny is an **identity** policy: it can stop only the principal it is attached to (`usms-transcripts-reader-role`), and IAM never consults it for anyone else.
- The bucket policy's Deny is a **resource** policy on the bucket: S3 evaluates it on **every** request to the bucket, whoever makes it.

So only the bucket policy can stop a principal in **another account**. That principal's request is never checked against our account's identity policies, but it always meets our bucket's policy.
