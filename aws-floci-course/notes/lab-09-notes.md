# Lab 09 Notes

## Support path

**Path A (full).** Step 3's probe found `iam simulate-principal-policy` working on Floci 1.7.0 (`s3:GetObject allowed`, `s3:DeleteBucket implicitDeny` on `usms-ec2-app-role`). Every role, policy and rule call in the lab answered. Not available: `get-account-authorization-details`, `accessanalyzer`, `get-credential-report` and `simulate-custom-policy` (all `UnsupportedOperation`).

The first probe run printed `simulate-principal-policy  not available`, and that was **my shell, not Floci**. The tool shell here is zsh, and zsh reads `$USMS_ACCOUNT_ID:role` as the `:r` ("remove extension") modifier, turning the ARN into `arn:aws:iam::000000000000ole/...`. Re-run under `bash`, the probe returned SUPPORTED. Every lab command after that was run with `bash`, and in zsh `${VAR}` braces avoid this.

**The bucket did not exist when Step 6 ran:** `head-bucket` returned `404 Not Found`, exit code 254. That is correct, because Lab 10 creates `usms-student-data`.

What the build stores but does not show, and what it does not do:

| Control | What happened | How it was proven instead |
|---|---|---|
| Permissions boundary on `usms-deploy-role` | `create-role --permissions-boundary` and `put-role-permissions-boundary` both exit 0, but `get-role` has no `PermissionsBoundary` key | `simulate-principal-policy` returns **explicitDeny** for `iam:CreateUser`, `ec2:DeleteVpc` and `iam:DeleteRolePermissionsBoundary` on the deploy role. Those Denies exist **only** in the boundary. The same actions on `usms-transcripts-reader-role` (no boundary) are `implicitDeny`. So the boundary is stored and evaluated, and only the readback is missing (`outputs/lab-09-step8-boundary-sim.txt`). This survived the Step 18 restart |
| IMDSv2 on `usms-web-01` | `modify-instance-metadata-options` is `UnsupportedOperation`; `HttpTokens` stays `optional` | Not demonstrated. Recorded as the course's Known Issue for Lab 09, with what real AWS would do (below) |
| Session policy | `assume-role --policy` returns credentials, and the session can still call `describe-instances`, which its policy does not allow | The intersection was computed from the documents (Step 9) |

## Adaptations to this repository

- `configs/lab-01.env` stores `USMS_ROLE_EC2`, `USMS_ROLE_LAMBDA` and `USMS_ROLE_DEVELOPER` as full **ARNs**, not names. Step 3's `--role-name $USMS_ROLE_EC2` would fail with `NoSuchEntity`, so I used `${USMS_ROLE_EC2##*/}`. Step 9 builds `arn:...:role/${USMS_ROLE_DEVELOPER}` and would double the prefix, so I used the variable as is.
- `verify-lab-05.sh` and `verify-lab-06.sh` print a remedy paragraph after their summary, so Step 2's `tail -1` captured prose. Steps 2 and 18 use `grep '^ *PASS='` instead.
- **The lab's `length(IpPermissionsEgress[...])` query is missing `SecurityGroups[0].`** and is null on every build (`invalid type for value: None`). I corrected it in Step 15's verify, in Step 18's nine facts, in Step 19's `USMS_EGRESS_ALLOW_ALL_REMAINING`, and in the three `verify-lab-09.sh` checks that used it.
- **`verify-lab-09.sh` had three more defects**, all fixed with a comment beside each:
  - the boundary attachment check's `\\\"` escaping broke the query (the live value was `0`);
  - the unexpanded-variable check flagged Lab 01's `${aws:username}`, which is an IAM policy variable that must stay literal (Step 7's warning), and the fix still fails on a real leftover (tested with a temporary `${USMS_ACCOUNT_ID}` file);
  - the git check flagged the deliberately tracked `outputs/.gitkeep`, which was Lab 08's bug too.
- **The rotated key is in `outputs/usms-dev-01-access-key-new.json`** (chmod 600, git-ignored by `.gitignore:8:outputs/*`). Lab 01's `outputs/usms-dev-01-access-key.json` was deleted in Step 10 Part 5.

## Floci security-group behaviour found in this lab

Three behaviours on this build matter for anyone repeating this:

1. **`revoke-security-group-egress --ip-permissions` works on the group object.** In Step 13 it returned `True`, and `describe-security-groups` no longer showed the rule.
2. **`describe-security-group-rules` never drops a revoked rule.** After Step 13 it still listed the `-1` rule, even after a revoke by rule ID also returned `True`. The same index still lists the `usms-app-sg` source rule that Lab 05 Step 13 revoked (2 ingress rules in the index, 1 on the group). Every verifier reads `describe-security-groups`, which is correct, so that is treated as the source of truth.
3. **`revoke-security-group-ingress --security-group-rule-ids` returns `True` and removes nothing** (Step 16). The lab warns that `--ip-permissions` can silently remove nothing. On this build it is the other way round: the rule-ID form is the silent one. The rule was removed by restating it with `--ip-permissions`, and the group object was checked afterwards. In both cases the evidence was the readback, not the exit code.

## Step 4 "Your turn": two trust policies

`usms-ec2-app-role` trusts a **Service** principal (`ec2.amazonaws.com`), so its credentials are obtained by the EC2 service on behalf of whatever instance is launched with the instance profile. **Who** gets them is therefore decided by `iam:PassRole` and by whoever can run an instance, and **how** is the metadata service, with no human involved. `usms-developer-role` trusts an **AWS** principal, the IAM user `usms-dev-01`, so only that named identity can get its credentials, by calling `sts:AssumeRole` with its own long-lived key. That is why Step 10's key rotation and an MFA condition are its hardening, not a source-account condition.

## Step 6 "Your turn": what each workload needs

- **Enrolment API, to display a transcript:** `s3:GetObject` on `usms-student-data/*`, and `s3:ListBucket` on the bucket. `ListBucket` makes S3 answer `404 NoSuchKey` for a missing transcript instead of `403 AccessDenied`, so "not uploaded yet" is distinguishable from "not allowed".
- **Registry upload workflow, to store one:** `s3:GetObject`, `s3:ListBucket` **and `s3:PutObject`**.
- The single action in the second list and not the first is **`s3:PutObject`**.

This account's Lab 01 policy grants **five** actions, not the three in the lab's example. It adds `s3:GetBucketLocation` (harmless, used by SDKs) and **`s3:DeleteObject`, which appears in neither list**. So `DeleteObject` is a second unneeded verb, carried by three roles (`usms-ec2-app-role`, `usms-ecs-task-role` and `usms-eks-node-role`). It is left in place because Lab 10 depends on the policy unchanged, and recorded for the CloudFormation lab to remove.

## Step 9: the intersection

With the lab's session policy every line was `ALLOWED`, because `USMSDeveloperBase` v2 already allows `sts:GetCallerIdentity`. The lab's suggested substitute, `s3:ListAllMyBuckets`, would also be allowed: it matches the identity policy's `s3:List*`. I added `s3:PutObject`, a write the role never had. The result was `s3:PutObject  NOT in the identity policy -> denied`: **a session policy cannot grant what the role lacks.** `simulate-principal-policy` agreed (`implicitDeny`). The session's credentials still worked on Floci for an action outside the session policy (`describe-instances`), which shows the policy is not enforced here.

## Step 10: the rotation

Old key `AKIAWFP...` (2026-08-24) → new key `AKIAJI8...` (2026-11-23T22:36Z). The sequence was:

1. create;
2. repoint the `usms-dev` profile, which `aws configure get` confirms reads the new ID;
3. deactivate (two keys, one `Inactive`), with the profile still answering;
4. delete, leaving one key, `Active`.

The pause between deactivating and deleting would be a day to a week on a real system; the lab compresses it to minutes. On Floci the profile would answer with **any** key, so `aws configure get` showing the new ID is the evidence that the consumer moved. On a real account, a human would use IAM Identity Center (SSO) for short-lived credentials and no access key at all, and a workload would use a role.

## Step 11: IMDSv2, not applied, and what it would do

- `--http-tokens required` stops **SSRF credential theft**: an attacker who can make the application GET a URL cannot do the `PUT` with an `X-aws-ec2-metadata-token-ttl-seconds` header that IMDSv2 needs, so `.../iam/security-credentials/` returns 401.
- `--http-put-response-hop-limit 1` stops **a container on the instance inheriting the host's role**: the token response cannot cross the extra network hop into a bridged container.
- **Rollout order:** first watch each instance's `MetadataNoToken` CloudWatch metric until it stays at zero (every SDK on the box already uses tokens), then require tokens, then watch for 401s.

**"Your turn", `usms-db-01`:** it has **no instance profile** (`Profile: null`), so it should have `--http-endpoint disabled`: no metadata service at all, because there are no credentials to protect and nothing to read. The call is also `UnsupportedOperation` here; its options read back `HttpEndpoint enabled, HttpTokens optional`. Applying `--http-endpoint disabled` to **`usms-web-01` would break it**, because its `usms-ec2-app-profile` credentials, and Lab 03's `user-data.sh` token flow, come from that endpoint.

## Step 12: sorting the findings (HIGH=4 MED=8 LOW=4, six groups)

| Finding | Verdict |
|---|---|
| `usms-alb-sg` 80 and 443 from `0.0.0.0/0` | Accepted risk: an internet-facing load balancer (443 was added in Lab 05) |
| `usms-app-sg` 80 and 443 from `0.0.0.0/0` | Open finding, the second front door, argued in Exercise 4 |
| `usms-app-sg` 22 from `10.0.0.0/16` | Fixed in Step 16 |
| `usms-eks-cluster-sg` 443 from `10.0.0.0/16` | Out of scope (Lab 07). The EKS API endpoint is reachable from the VPC by design; a node-group SG reference would be tighter |
| Default egress on every group | Fixed for three groups in Steps 13 to 15 and for `usms-app-sg` in Exercise 1; `default`, `usms-eks-cluster-sg` and `usms-bastion-sg` keep theirs |
| `interfaces: 0` on `usms-alb-sg`, `usms-enrolment-sg`, `usms-eks-cluster-sg`, `default` | **Emulator artefact for the first three:** Floci creates no ENIs for load balancers, Fargate tasks or the EKS control plane, so the LOW "attached to nothing" is false for them. It is true for `default` |

## Step 17: if one control failed (Review Question 5's ingredients)

- **If control 3 failed** (an `igw-` route appeared on `usms-private-rt`), the attacker would still have **no address to send to** (control 1), **and** `usms-db-sg` would still admit only `usms-app-sg` on 5432 (control 4). The `usms-private-nacl` would also still apply.
- **If control 4 failed** (`usms-db-sg` admitted `0.0.0.0/0`), the internet would still have **no route into the subnet** (control 3) **and no public address** (control 1). The exposure would be lateral, from inside the VPC, not from the internet.

## Step 18

- The nine facts were identical across a `floci-down`/`floci-up`, which gave `PERSISTENCE PROVEN`.
- The first verifier re-run showed `lab-03 PASS=35 FAIL=1` (`usms-web-01 is running`). The cause was not this lab: **every Floci restart stops the EC2 instance containers**, so all four instances came back `stopped`. Lab 08's Step 18 saw the same thing, and so did the snapshot restart later.
- After `start-instances` on `usms-web-01`, the re-run gave `NOTHING BROKE`, and the instance's group, profile and metadata options were unchanged.

## Exercise notes

- **Ex 2:** both trust fixes kept the principal unchanged (`verify-lab-04.sh` checks it), so Lab 04 stayed at `FAIL=0`.
- **Ex 3:** Floci supports neither `create-network-interface` nor `delete-network-interface`, so the edge cases were tested with a test-only `aws` wrapper adding three fixture interfaces. Nothing was created.
- **Ex 4:** on this build the AWS-managed `ReadOnlyAccess` (on `usms-auditors`) is stored as `Allow * on *`. That's an emulator stub, and it makes `usms-audit-01` and `usms-intern-01` effectively administrators **on Floci**. On real AWS, `ReadOnlyAccess` still includes `s3:Get*` and `s3:List*`, so **both can read transcripts**, and the intern is a finding either way.

## Review questions

**1. Why is "the five earlier verifiers report exactly what they did" a strong result?**
Those scripts were written before this lab, by someone who did not know what it would change, so they cannot have been tuned to pass it. Together they assert about 200 properties of the network, compute, container and scaling layers. An identical summary line proves that none of the properties an earlier lab cared about moved, while the whole permission model changed underneath. A plausible break is **removing the web tier's public ingress** (Exercise 4's recommendation). `verify-lab-02.sh` asserts `usms-app-sg admits tcp/80 from 0.0.0.0/0`, so it would drop to `FAIL=1`. That is a deliberate change, not a regression, so I would document it and update that check to assert the new intent ("tcp/80 from `usms-alb-sg`"), as Lab 05 Step 13 did. I would not delete it. The one real change this lab saw, `lab-03 FAIL=1`, was the opposite case: it was traced to the Floci restart, not a security change, and the state was repaired, not the check.

**2. What if a colleague attaches `USMSPermissionsBoundary` to `usms-deploy-role` as an ordinary policy?**
As an identity policy it would **add** grants: `ecs:*`, `elasticloadbalancing:*`, `application-autoscaling:*`, `logs:*`, `cloudwatch:*`, `s3:PutObject`, `s3:Get*` and `iam:PassRole` on `*`. That is far more than `USMSDeployBase`'s twelve actions and three scoped roles. The effective permission is still capped by the same document used as the boundary, so the ceiling does not change. The floor rises to the ceiling: the role now has everything the boundary allows. The danger is `iam:PassRole` on `Resource: "*"` with no condition (the boundary's own line), combined with `ecs:*`. The pipeline could register a task definition that passes **any** role in the account to ECS, which is the escalation Step 8 closed. It becomes catastrophic the day someone also removes the boundary, because the attached copy then grants without a ceiling. The Section 8 check `the boundary is attached to NOTHING as an ordinary policy` catches it immediately, and the IAM audit would also report `iam:PassRole on Resource "*" with no Condition` as HIGH.

**3. A breach with every ingress rule correct.**
An attacker exploits a dependency vulnerability in the enrolment container, which the ALB legitimately forwards port 80 traffic to. Inside the task they use its role (`usms-ecs-task-role`, which can `GetObject` on every transcript) to read the bucket, then send the data out. Ingress never had a say: the request was allowed traffic. Steps 13 to 15 **narrow** the exfiltration:
- the task can no longer open DNS, SSH, SMTP or arbitrary ports, so DNS tunnelling and raw reverse shells on odd ports fail;
- it can still POST over **tcp/443 to `0.0.0.0/0`**, so a patient attacker just uses HTTPS.

What would have **prevented** it is hostname-level egress filtering: AWS Network Firewall or an HTTPS proxy allowing only `*.amazonaws.com` and the registry, plus VPC interface endpoints so AWS traffic never needs the internet. Together with a least-privilege task role that can read only the transcripts a request needs, that stops it. This course cannot build it because Floci carries no traffic and models neither Network Firewall nor interface endpoints.

**4. An attacker calling `sts:AssumeRole` from their own machine.**
- `usms-ecs-task-role` and `usms-transcripts-reader-role` trust only the **service** `ecs-tasks.amazonaws.com`. A request from an outside IAM principal does not match the principal at all and is denied. Since Step 7, even the ECS service acting for **another account** is denied, because `aws:SourceAccount` must be `000000000000`.
- `usms-deploy-role` trusts a **user**, `usms-admin-01`. If the attacker holds that user's access key, they can assume it and get the deploy permissions, capped by the boundary: they can update ECS services, but cannot create users, change trust policies, remove the boundary, or pass any role to EC2.

The answers differ because a service trust can only be exercised by AWS on a workload's behalf, while a user trust can be exercised by anyone holding that user's long-lived credential. The user trust therefore needs MFA (`aws:MultiFactorAuthPresent`, as on `usms-breakglass-role`) and short-lived human credentials.

**5. Five controls versus one.**
The five controls on `usms-db-01` are not independent copies of one control; each fails in a different way:
- **Routing (control 3)** fails when someone edits a route table;
- **addressing (controls 1 and 2)** fails when someone attaches an EIP or changes a subnet attribute;
- **the security group (control 4)** fails with one mistaken rule;
- **the NACL (control 5)** fails when someone changes the subnet association.

Most single mistakes break one control and leave the others standing, but **one compromised administrator** can break all five, so the protection is "five independent mistakes", not "five times the strength". `usms-enrolment-sg`'s "single point of control" is partly an artefact of what the matrix models, which is security groups only. The tasks actually sit behind the same routing and addressing controls as the database: the private subnets have no IGW route (Exercise 3 reports them `ISOLATED`), and `assignPublicIp` is `DISABLED`. They are less protected in one real way: their **one** ingress rule admits the internet-facing ALB, so they are one hop from the internet by design, while the database is two hops away.

**6. The two extra rotation steps.**
- **Step 2 (move every consumer before touching the old key)** protects against an outage: if the old key were disabled first, every consumer still using it would fail at once (`InvalidClientTokenId`). The incident prevented is "we rotated the key and the nightly job broke".
- **Step 3 (deactivate before delete)** protects against the consumer you did not know about. A deactivated key can be reactivated in seconds, and its last-used date shows whether anything still uses it. A deleted key is gone for ever. The incident prevented is "a forgotten integration broke, and the only fix is issuing new credentials and redeploying it".

A long-lived key is a compromise because it is valid until someone remembers to revoke it, works from anywhere, and leaks through dotfiles, CI logs and screenshots. A real system would use IAM Identity Center or federation (short-lived, MFA-backed) for humans, and roles (instance profiles, task roles, IRSA) for workloads.

**7. Is review an adequate substitute for testing?**
Not on its own, but it is the stronger half for security claims. **Reading** catches what no test would exercise, such as `iam:PassRole` on `*`, an unused `s3:DeleteObject`, or an explicit `Deny` that only matters once someone adds a broader `Allow`. A test only checks the cases someone thought of, and a claim that something *cannot* happen covers every case. **Testing** catches what reading assumes, for example:
- a condition key the service never sends, which silently denies everything (Step 7's caveat);
- a revoke that returns `True` and removes nothing (Step 16 on this build);
- a policy that reads perfectly but is not attached where you think.

For student transcripts I would want **review first**, because the property that matters is that nobody else can read them, which no finite set of tests proves. Testing comes immediately after (Access Analyzer, a deny test from an unauthorised role, and CloudTrail data events) to catch the cases where the system does not do what the document says.
