# AWS Practical Laboratory Report

**Student Name:** Kinley Palden

**Student ID:** 02230287

**Course:** DSO303

**Lab Number / Title:** Lab 09: Securing the USMS Application with IAM Roles and Security Groups

**Date:** 2026-11-24

---

## 1. Aim / Objective

To review the USMS system that Labs 01 to 06 built on both access-control axes, **who can call what** (IAM) and **what can reach what** (security groups and routing), and to repair what the review finds. The work covers:

- inventorying and auditing every role and security group with read-only scripts that compute findings from documents and rules, never from names;
- fixing the identity findings: a read-only transcripts policy, confused-deputy trust conditions, a scoped `iam:PassRole`, a permissions boundary, a session policy, an access key rotation and IMDSv2;
- fixing the network findings: written egress rules on three security groups and a bastion-sourced SSH rule, then proving the data tier is unreachable through five independent controls;
- proving every control survives a restart, and that no earlier lab's verification changed, and saving the results to `configs/lab-09.env`.

---

## 2. Introduction

**AWS Identity and Access Management (IAM)** decides every API call. A role's **trust policy** says who may become it, and its **identity policies** say what it may then do. Two further mechanisms can only subtract:
- a **permissions boundary** caps a principal permanently;
- a **session policy** caps one `AssumeRole` session.

An explicit `Deny` anywhere wins. **Security groups** decide every packet: they are stateful, per-interface firewalls whose rules can name a CIDR, a managed prefix list, or another security group. Together with route tables and network ACLs they form the network axis. The two axes fail differently: **an IAM failure is an error message naming an action, and a network failure is a timeout.** Getting both right is what least privilege and defence in depth mean in practice. It matters because most cloud breaches are configuration, not exploits: an over-broad role, a pass-role path, a forgotten `0.0.0.0/0`, or allow-all egress that lets data leave.

This lab ran on **Floci 1.7.0**, support **path A**: `iam simulate-principal-policy` works, so every claim could be checked against IAM's own evaluator as well as by reading. Floci authorises nothing and carries no traffic, so every proof here is a proof about configuration. Two writes do not read back on this build: the permissions boundary, which is stored and evaluated but not returned by `get-role`, and the IMDSv2 setting, whose API call is not implemented.

---

## 3. Use Case

Every regulated workload goes through this review: university records, health data, payments and government services. A periodic access review asks who can read the sensitive data and how we know, and an engineer then has to make the answer smaller without breaking production. Typical outcomes are:
- splitting a read-write policy so read-only consumers get read-only access;
- scoping `iam:PassRole` so a CI/CD pipeline cannot escalate;
- capping delegated role creation with permissions boundaries;
- rotating long-lived keys without an outage;
- requiring IMDSv2 against SSRF;
- writing egress rules so a compromised server cannot freely send data out.

For USMS the sensitive asset is the student transcript. This lab produces the list of every identity that can read or write one, narrows the newest consumer to read-only, closes the network paths nobody had argued for, and leaves audit scripts that any later lab can re-run.

---

## 4. System Architecture / Design

```mermaid
flowchart TB
    INET(("Internet"))
    subgraph VPC["usms-vpc 10.0.0.0/16"]
        subgraph PUB["public subnets a/b -> usms-public-rt -> usms-igw"]
            ALB["usms-enrolment-alb\nusms-alb-sg\nin 80,443 <- 0.0.0.0/0\nout 80 -> usms-enrolment-sg  (Step 14)"]
            WEB["usms-web-01\nusms-app-sg\nin 80,443 <- 0.0.0.0/0  (Ex 4: second front door)\nin 22 <- usms-bastion-sg  (Step 16)\nout 443 pl/0.0.0.0, 80 alb-sg, 5432 db-sg, 53 10.0.0.2 (Ex 1)\nIMDSv2: not supported on this build"]
            BAS["usms-bastion-sg\nin 22 <- 203.0.113.10/32\n(no host yet)"]
        end
        subgraph PRIV["private subnets a/b -> usms-private-rt -> usms-nat (no igw route)\nusms-private-nacl"]
            TASK["enrolment tasks x2\nusms-enrolment-sg\nin 80 <- usms-alb-sg\nout 443 -> pl-63a5400a, 0.0.0.0/0  (Step 13)"]
            DB["usms-db-01\nusms-db-sg\nin 5432 <- usms-app-sg\nout 443 -> 0.0.0.0/0  (Step 15)\nno public IP"]
        end
    end
    subgraph IAM["IAM - the other axis"]
        TR["usms-ecs-task-role\ntrust ecs-tasks + SourceAccount + SourceArn (Step 7)\nUSMSStudentDataReadWrite (unchanged)"]
        RR["usms-transcripts-reader-role\nsame scoped trust\nUSMSStudentDataReadOnly: Get+List, Deny every write"]
        DR["usms-deploy-role\ntrust user/usms-admin-01\nUSMSDeployBase: PassRole -> 3 ARNs, ecs-tasks only, Deny to ec2\nboundary USMSPermissionsBoundary (attached to nothing)"]
        BG["usms-breakglass-role (Ex 2)\nMFA AND ExternalId, 1 h, boundary\nRegisterScalableTarget on ECS only"]
        KEY["usms-dev-01: ONE access key, rotated (Step 10)"]
    end
    INET -->|80/443| ALB
    INET -->|80/443| WEB
    ALB -->|80| TASK
    WEB -->|5432| DB
    BAS -.->|22| WEB
    TASK -.->|assumes| TR
```

*Image Source: Mermaid diagram authored for this report from the lab's Section 5 architecture, with the rules and roles as they were left on this build.*

---

## 5. Implementation Procedure

All commands were run with AWS CLI v2 against Floci from `aws-floci-course/`, continuing from Labs 01 to 08. Every lab command was run under `bash` (see Step 3 for why).

<br>

#### Step 1: Resume the environment and load the env files

Floci was already running. All seventeen values printed non-empty: account `000000000000`, `vpc-1e02eb31`, the four security groups, `vpce-5fd2c1ff908450be8`, `usms-web-01` (`i-b617e94be1c24637e`) and `usms-db-01`. This repository's `lab-01.env` stores the three Lab 01 roles as full ARNs, not names, so later steps strip them with `${VAR##*/}` where the lab passes them to `--role-name`.

![Step 1 screenshot](../../screenshots/lab9/s1.png)

<br>

#### Step 2: Record the security baseline (Checkpoint 1)

`outputs/lab-09-pre-verify.txt` recorded Labs 02 to 06 at `36/0`, `36/0`, `39/0`, `47/2` and `39/3`. The Lab 05 and Lab 06 failures are the known Floci ones recorded in those labs (`healthCheckGracePeriodSeconds`, an env file value, and the scheduled actions Floci cannot list). Lab 04 has no failures. Labs 05 and 06 print remedy text after their summary, so the PASS line is selected with `grep '^ *PASS='` instead of `tail -1`.

![Step 2 screenshot](../../screenshots/lab9/s2.png)

<br>

#### Step 3: Probe what this build supports

**Path A.** Every read and write call answered, and `simulate-principal-policy` evaluates for real (`s3:GetObject allowed`, `s3:DeleteBucket implicitDeny`). Not available: `get-account-authorization-details`, Access Analyzer and the credential report. The first run reported simulation as unavailable, but that was the tool's zsh shell, not Floci: zsh reads `$USMS_ACCOUNT_ID:role` as the `:r` modifier and corrupts the ARN. Re-run under `bash`, it was SUPPORTED.

![Step 3 screenshot](../../screenshots/lab9/s3.png)

<br>

#### Step 4: Inventory every identity

The account has **8 roles**: the lab's five, plus Lab 07's two EKS roles and Lab 06's service-linked role. It also has four users (only `usms-dev-01` has a key) and seven customer managed policies. `USMSStudentDataReadWrite` has an attachment count of **3**: `usms-ec2-app-role`, `usms-ecs-task-role` and `usms-eks-node-role`. `outputs/lab-09-identity-inventory.json` holds every trust policy and document, and **no role has a permissions boundary**. In the "Your turn", the EC2 role trusts a *Service* (credentials obtained by AWS for whatever instance carries the profile) and the developer role trusts a *user* (credentials obtained by whoever holds that user's key).

![Step 4 screenshot](../../screenshots/lab9/s4.png)

<br>

#### Step 5: The IAM audit (Checkpoint 2)

`usms-iam-audit.sh`, read-only, reported **HIGH=7 MED=30** across 8 roles with exit code 1. Every HIGH has the same shape: a service principal with no `Condition`, the confused deputy, on all seven service roles. That is a systematic mistake made by convention. The MEDs are the missing boundaries plus `Create*`/`Delete*` on `Resource: "*"` in the developer and EKS policies.

![Step 5 screenshot](../../screenshots/lab9/s5.png)

<br>

#### Step 6: The transcripts policy

This account's Lab 01 policy grants **five** actions: `ListBucket`, `GetBucketLocation`, `GetObject`, `PutObject` and **`DeleteObject`**, with an explicit `Deny` on `DeleteBucket`. A reader needs `GetObject` and `ListBucket` (which turns a missing key into a 404, not a 403), and a writer adds only `PutObject`. **`DeleteObject` is in neither list**, so three roles carry an unneeded delete. `head-bucket` returned **404**: the bucket does not exist yet, which is correct, because Lab 10 creates it.

![Step 6 screenshot](../../screenshots/lab9/s6.png)

<br>

#### Step 7: Read-only policy, reader role, confused-deputy fix (Checkpoint 3)

`USMSStudentDataReadOnly` (Get and List, explicit Deny on Put, Delete, DeleteBucket and PutBucketPolicy) is on the new `usms-transcripts-reader-role`, whose trust is pinned to `aws:SourceAccount 000000000000` and `aws:SourceArn arn:aws:ecs:us-east-1:000000000000:*`. `usms-ecs-task-role`'s trust was rewritten to the same document after saving the original as the undo. Both policy files contain 0 unexpanded variables, and the before/after comparison printed **`SAME PRINCIPAL, NEW CONDITION`**.

![Step 7 screenshot](../../screenshots/lab9/s7.png)

<br>

#### Step 8: Scoped `iam:PassRole` and a permissions boundary (Checkpoint 4)

`USMSDeployBase` passes exactly three named role ARNs, only to `ecs-tasks.amazonaws.com`, and explicitly denies passing anything to EC2. `usms-deploy-role` trusts `user/usms-admin-01`. `USMSPermissionsBoundary` has **zero attachments**. The boundary reads back as `null`, a Floci known issue: `put-role-permissions-boundary` also exits 0 and stores nothing visible. **IAM's evaluator shows it is enforced anyway:** `iam:CreateUser`, `ec2:DeleteVpc` and `iam:DeleteRolePermissionsBoundary` are **explicitDeny** on the deploy role, a Deny that exists only in the boundary, and only `implicitDeny` on a role without one. The scoped PassRole was also simulated with its resource and context:
- passing `usms-ecs-task-role` to `ecs-tasks` is **allowed**;
- passing `usms-ec2-app-role` to `ecs-tasks` is **implicitDeny**;
- passing anything to EC2 is **explicitDeny**.

![Step 8 screenshot](../../screenshots/lab9/s8.png)

<br>

#### Step 9: A session policy, and the intersection

`assume-role --policy` returned a 15-minute session for `usms-developer-role`. With the lab's session policy every action was `ALLOWED`, because `USMSDeveloperBase` already grants `sts:GetCallerIdentity`, and the lab's fallback `s3:ListAllMyBuckets` matches its `s3:List*`. So I added `s3:PutObject`, which returned **`NOT in the identity policy -> denied`**, with `simulate-principal-policy` agreeing (`implicitDeny`). A session policy cannot grant anything the role lacks. Floci still answered a call outside the session policy, so the policy is not enforced here. The credentials were then unset and the session file deleted, and `whoami.sh` showed root again.

![Step 9 screenshot](../../screenshots/lab9/s9.png)

<br>

#### Step 10: Rotate the access key (Checkpoint 5)

The rotation went in four steps:
1. **Create:** the secret went straight to `outputs/usms-dev-01-access-key-new.json`, chmod 600, and `git check-ignore` named `.gitignore:8:outputs/*`.
2. **Move:** the `usms-dev` profile was repointed, and `aws configure get` shows the new ID.
3. **Deactivate:** two keys, one `Inactive`, with the profile still answering.
4. **Delete:** exactly **one key**, `Active`, created 2026-11-23T22:36Z.

Lab 01's key file was removed. The lab compresses the deactivate-then-wait pause from days to minutes.

![Step 10 screenshot](../../screenshots/lab9/s10.png)

<br>

#### Step 11: IMDSv2 (Checkpoint 6)

`usms-web-01` read `HttpTokens: optional, hop limit 1`. `modify-instance-metadata-options` is **`UnsupportedOperation`** on this build, so the output was `NOT APPLIED`, recorded as the course's Known Issue for Lab 09. On real AWS:
- `--http-tokens required` defeats SSRF credential theft, because the attacker cannot send the token `PUT`;
- hop limit 1 keeps a container on the host from inheriting its role;
- the safe rollout is to watch `MetadataNoToken` reach zero first.

In the "Your turn", `usms-db-01` has **no profile**, so the right setting is `--http-endpoint disabled`, which is also unsupported here. On `usms-web-01` that setting would cut off its own instance-profile credentials.

![Step 11 screenshot](../../screenshots/lab9/s11.png)

<br>

#### Step 12: The security group audit (Checkpoint 7)

`usms-sg-audit.sh` reported **HIGH=4 MED=8 LOW=4** across six groups:
- port 80 and 443 from `0.0.0.0/0` on the ALB (accepted) and on `usms-app-sg` (open, Exercise 4);
- SSH from `10.0.0.0/16`;
- the default allow-all egress on every group;
- Lab 07's `usms-eks-cluster-sg`.

`interfaces: 0` on the ALB, enrolment and EKS groups is an emulator artefact, because Floci creates no ENIs for those. An audit tool produces findings, not verdicts, and the table in the notes sorts them.

![Step 12 screenshot](../../screenshots/lab9/s12.png)

<br>

#### Step 13: Enrolment egress

The S3 prefix list `pl-63a5400a` came from `describe-prefix-lists`. `usms-enrolment-sg` got tcp/443 to the prefix list and tcp/443 to `0.0.0.0/0`, authorised **before** the default was revoked, with `policies/usms-egress-allow-all.json` written first as the undo. The group object showed the default gone and ingress untouched (tcp/80 from `usms-alb-sg`). A Floci bug surfaced here: `describe-security-group-rules` never drops revoked rules, even after a revoke by rule ID returned `True`, and it also still lists the rule Lab 05 revoked. The group object (`describe-security-groups`) is correct, and that is what every verifier reads.

![Step 13 screenshot](../../screenshots/lab9/s13.png)

<br>

#### Step 14: The load balancer's egress is a security group

`usms-alb-sg` now has a single egress rule, **tcp/80 to `sg-aa114e46fb208dcb3` (`usms-enrolment-sg`)**, with `CIDR null`. Anyone may open HTTP to the load balancer, and it may open HTTP to exactly one thing. Because the rule names a group, Lab 06's scaling never changes it.

![Step 14 screenshot](../../screenshots/lab9/s14.png)

<br>

#### Step 15: The data tier's egress (Checkpoint 8)

`usms-db-sg` egress is tcp/443 only, for OS updates through the NAT. The lab's verify query omits `SecurityGroups[0].` and returns `null` on every build. Corrected, it printed **three zeros**: no allow-all egress is left on `usms-enrolment-sg`, `usms-alb-sg` or `usms-db-sg`. I applied the same correction in Steps 18 and 19 and in `verify-lab-09.sh`. HTTPS POST to anywhere remains possible; Exercise 4 says what would stop it.

![Step 15 screenshot](../../screenshots/lab9/s15.png)

<br>

#### Step 16: SSH from a bastion group (Checkpoint 9)

`usms-bastion-sg` did not exist, so it was created with SSH in from `203.0.113.10/32`. The rule SSH-from-`usms-bastion-sg` was added to `usms-app-sg` **before** the old one was removed. On Floci, the lab's `revoke --security-group-rule-ids` returned `True` and **removed nothing**. The group object still showed `10.0.0.0/16`, so the rule was revoked by restating it, and the readback then showed port 22 from the group only, with **0** CIDR sources.

![Step 16 screenshot](../../screenshots/lab9/s16.png)

<br>

#### Step 17: Reachability matrix and the negative proof (Checkpoint 10)

`usms-reachability-matrix.sh` computes verdicts from rules alone. Two groups admit the internet (`usms-alb-sg`, `usms-app-sg`), and `usms-db-sg` and `usms-enrolment-sg` admit only a group, which makes them **single points of control**. The proof that `usms-db-01` is unreachable rests on five controls:
1. no public IP (`None`);
2. its subnet does not auto-assign one (`False`);
3. its route table sends `0.0.0.0/0` to `nat-d532d2be2a65644d8`, not an IGW;
4. its group admits 5432 from `sg-d65bcc7ad6230c0b3` only;
5. the subnet has a custom NACL (`acl-2b7454f141db7c79e`, `IsDefault False`).

![Step 17 screenshot](../../screenshots/lab9/s17.png)

<br>

#### Step 18: Persistence and regression (Checkpoint 11)

The nine facts were recorded, Floci was stopped and started, every identifier was re-derived from the API, and the facts were read again: **`PERSISTENCE PROVEN`**. The boundary's `explicitDeny` also survived. The first regression run showed `lab-03 FAIL=1` (`usms-web-01 is running`). The restart had stopped all four EC2 instances, the same side effect Lab 08 saw, and not a security change. After `start-instances`, the diff printed **`NOTHING BROKE`**.

![Step 18 screenshot](../../screenshots/lab9/s18.png)

<br>

#### Step 19: `configs/lab-09.env`

Every value is populated, with **16 exports** (17 after Exercise 5) and no access key ID. It records:
- the three policy ARNs, the two role ARNs and `usms-bastion-sg`;
- `pl-63a5400a`, and `imds tokens optional`, recorded honestly;
- the key creation date and `allow-all egress left 0`.

![Step 19 screenshot](../../screenshots/lab9/s19.png)

<br>

#### Step 20: Commit (Checkpoint 12)

Before staging:
- nothing under `outputs/` appears in `git status`;
- `git check-ignore -v` names the rule for the access key file and the inventory;
- `git ls-files outputs/` lists only `.gitkeep`;
- no policy document has an unexpanded shell variable (Lab 01's `${aws:username}` is an IAM variable and correct).

Paths were then added explicitly, never with `git add -A`.

![Step 20 screenshot](../../screenshots/lab9/s20.png)
![Step 20 git log](../../screenshots/lab9/s20b.png)

<br>

#### Section 8.1: `verify-lab-09.sh`

The result is **`PASS=48 FAIL=2`**, and both failures are in the lab's own benign list: the boundary readback and IMDSv2. Three further failures on the first run were defects in the script's text, each fixed with a comment:
- broken escaping in the boundary attachment check;
- the variable check flagging an IAM policy variable;
- the git check flagging the deliberately tracked `.gitkeep`.

Labs 02 to 06 are at their baseline.

![Section 8.1 screenshot](../../screenshots/lab9/s21.png)

<br>

#### Section 8.2: `lab-09-cleanup.sh`

The cleanup script is built and passes `bash -n` (**not run**). It needs `UNDO USMS SECURITY REVIEW` typed in full. It runs in dependency order:
1. detach policies, remove the boundary, delete the roles;
2. delete the policies, non-default versions first;
3. restore the allow-all egress and the `10.0.0.0/16` SSH rule;
4. revoke the bastion-sourced rule (an addition to the lab's text, because the group cannot be deleted while a rule names it), then delete the group.

It deliberately does not undo the key rotation or IMDSv2. After the lab:
- the IAM audit fell from HIGH=7 to **HIGH=0 MED=32 ACCEPTED=6** (Exercise 2);
- the security-group audit fell from MED=8 to **MED=4**;
- `USMSStudentDataReadWrite` is still on 3 roles;
- a Floci data archive is at `~/floci-data-lab-09.tar.gz`, because `floci snapshot` is unavailable on this server.

![Section 8.2 screenshot](../../screenshots/lab9/s22.png)

<br>

#### Independent exercises

All five are documented in `labs/lab-09-security/exercises.md`:

1. `usms-app-sg` has written egress: S3 prefix list, HTTPS, **tcp/80 to `usms-alb-sg`**, PostgreSQL to `usms-db-sg`, and DNS to the resolver at `10.0.0.2` over **both UDP and TCP**, authorised before revoking. The default egress MED is gone, ingress is untouched, and every verifier is unchanged.
2. `usms-breakglass-role` requires **MFA AND an external ID** in one Condition block, has a 3600 s maximum (IAM refuses 3599), carries the boundary, and grants only `RegisterScalableTarget` on ECS targets plus Describe (simulated: ECS allowed, DynamoDB denied). The ECS execution and Lambda roles' trusts are now conditioned. Four HIGHs are **accepted** with reasons in a committed `configs/lab-09-accepted-findings.json`, which the audit reads. It exits 0 with the file and 1 without it.
3. `usms-exposure-report.sh` computes EXPOSED/ADDRESSABLE/INTERNAL/ISOLATED/REVIEW from route, address and ingress. It covers the ALB, NAT and tasks that Floci gives no ENIs, gives identical output from two directories, and passed a fixture test of four edge cases.
4. A one-page review for the Information Security Officer covers:
   - the second front door;
   - what egress control buys and what it doesn't (with cited costs);
   - a complete transcripts access table, which found that **the intern can read transcripts** through `ReadOnlyAccess`;
   - a detection plan;
   - a not-run runbook with danger admonitions.
5. `usms-bucket-policy-draft.sh` derives the bucket name from Lab 01's document and computes **6 principals** from three transcripts policies. It writes a 13-statement draft that passes its mechanical checks, plus the Lab 10 readiness file, and `configs/lab-09.env` now has 17 exports.

![Exercise 1](../../screenshots/lab9/ex1.png)
![Exercise 2](../../screenshots/lab9/ex2.png)
![Exercise 3](../../screenshots/lab9/ex3.png)
![Exercise 4](../../screenshots/lab9/ex4.png)
![Exercise 5](../../screenshots/lab9/ex5.png)

---

## 6. Results and Evidence

### 6.1 CLI Output

**Screenshot 1: the scoped `iam:PassRole` and the boundary proven by IAM's evaluator (Checkpoint 4, Step 8)**

![Checkpoint 4](../../screenshots/lab9/s8.png)

*Image Source: `aws-floci-course/screenshots/lab9/s8.png`*

<br>

**Screenshot 2: three written egress rules, zero allow-all left (Checkpoint 8, Step 15)**

![Checkpoint 8](../../screenshots/lab9/s15.png)

*Image Source: `aws-floci-course/screenshots/lab9/s15.png`*

<br>

**Screenshot 3: the reachability matrix and the five controls on `usms-db-01` (Checkpoint 10, Step 17)**

![Checkpoint 10](../../screenshots/lab9/s17.png)

*Image Source: `aws-floci-course/screenshots/lab9/s17.png`*

<br>

**Screenshot 4: `PERSISTENCE PROVEN` and `NOTHING BROKE` (Checkpoint 11, Step 18)**

![Checkpoint 11](../../screenshots/lab9/s18.png)

*Image Source: `aws-floci-course/screenshots/lab9/s18.png`*

<br>

**Screenshot 5: `verify-lab-09.sh` (Section 8.1)**

![verify-lab-09](../../screenshots/lab9/s21.png)

*Image Source: `aws-floci-course/screenshots/lab9/s21.png`*

<br>

All screenshots referenced in Section 5 are stored in `aws-floci-course/screenshots/lab9/`.

### 6.2 AWS Console Verification

Not applicable. Floci is a CLI-only emulator with no web console.

---

## 7. Analysis and Discussion

The review found and fixed what it set out to:
- confused-deputy conditions on the three ECS and Lambda roles that can take them;
- a read-only split for the transcripts;
- a pipeline identity with a scoped `iam:PassRole` and a ceiling;
- a rotated key;
- written egress on four security groups;
- SSH narrowed from the whole VPC to one administrative group.

The system's permissions changed substantially and its behaviour did not: the five earlier verifiers report exactly what they did before. `verify-lab-09.sh` is at `PASS=48 FAIL=2`, both failures being documented readback gaps.

**Observed, simulated, conceptual.**

- **Observed** (read back from the API): every policy document, trust condition, attachment, access key and security-group rule; the persistence across a restart; and the unchanged earlier verifiers.
- **Simulated** (IAM's evaluator on this build): the read-only split, the scoped PassRole with its context keys, the boundary's Denies, the break-glass grant, and the session policy's identity half.
- **Conceptual only:** enforcement of any of it on a real call or packet, SSRF and IMDSv2, prefix-list routing, hostname egress filtering, detection, and cost.

The most useful findings were about **evidence**:
- three times a command returned success and did nothing visible: the boundary write, the revoke by rule ID, and the session policy;
- once a read-only index disagreed with the object it indexes (`describe-security-group-rules`);
- once an AWS-managed policy was a stub (`ReadOnlyAccess` stored as `Allow *`).

Each was caught by reading the state back through a second path, which is the lab's own argument for review over demonstration. The access review found the lab's own blind spot: the audit script reads roles only, and the intern can read transcripts through a **group**.

Issues encountered and how each was resolved:

- **zsh `:r` modifier corrupting ARNs:** diagnosed with `od -c`; all commands re-run under `bash`.
- **Role variables stored as ARNs:** stripped with `${VAR##*/}`.
- **Verifiers printing prose after the summary:** the PASS line is selected with `grep`.
- **The lab's `length(IpPermissions…)` queries missing `SecurityGroups[0].`:** corrected in four places.
- **Three `verify-lab-09.sh` defects:** fixed with comments, and the variable check was tested both ways.
- **Boundary not returned by `get-role`:** proven enforced by the boundary-only `explicitDeny`.
- **IMDSv2 unsupported:** recorded with what real AWS would do.
- **Revoke by rule ID silently removing nothing:** revoked by restating the rule, then verified on the group object.
- **Floci restarts stopping EC2 instances:** `usms-web-01` restarted through the API both times.
- **A session policy with nothing to deny:** `s3:PutObject` added so the intersection shows a denial.
- **Exercise 3 without ENI create/delete:** edge cases tested through a fixture wrapper, with nothing created.

---

## 8. Reflection

**1. What did you learn about this AWS service?**

That IAM is several documents answering different questions, and effective access is their intersection minus any Deny:
- the trust policy decides who may become a role;
- identity policies decide what it may do;
- boundaries and session policies only take away;
- resource policies decide who may touch a thing.

The trust policy is the dangerous one: a service principal with no condition can be used for someone else, and a user principal is only as safe as that user's key. I learned to see `iam:PassRole` as an escalation path, not a technicality. On the network side, egress is the rule nobody writes: every group starts with allow-all. A rule naming a group describes a role in the architecture, while a CIDR describes a moment in time.

**2. What challenges did you encounter?**

Separating "the command succeeded" from "the control exists". The boundary write, the revoke by rule ID and the session policy all returned success, and the lab's own verify query returned null. Each time, the only defence was to read the state back another way, through the group object, IAM's simulator or a second query, and to record honestly which claims were observed, simulated or only reasoned about. The other challenge was scope: the account had more roles and groups than the lab expected, and the most important finding (the intern's read access) sat outside what the audit tool examines.

**3. How would you apply this service in a real-world cloud environment?**

I would:
- run the IAM and security-group audits in CI against every change, with an accepted-findings file that has an owner and a review date;
- give every workload role a source-account condition where the service supports it;
- give every pipeline role a scoped `PassRole` and a boundary;
- give humans no access keys at all (IAM Identity Center with MFA);
- require IMDSv2 by default in launch templates;
- write egress for every group, with interface endpoints and a filtering firewall for the data tier;
- add the detective half (CloudTrail, Access Analyzer, GuardDuty and EventBridge alerts on IAM and security-group changes) on day one, because it is mostly free.

**4. What additional concepts or features would you like to explore?**

IAM Access Analyzer's policy validation and unused-access findings, Service Control Policies and resource control policies across an AWS Organization, attribute-based access control with tags, VPC Lattice and security group referencing across VPCs, AWS Network Firewall domain filtering, and policy-as-code tools (cfn-guard, OPA, Checkov) that run these audits before a change is deployed rather than after.

---

## 9. Conclusion

The objectives were achieved on support path A, with two documented exceptions on this Floci build:

- every role and security group was inventoried and audited by scripts that compute findings from documents and rules; the IAM audit went from **HIGH=7 to HIGH=0** (three fixed, four accepted with reasons), and the security-group audit from **MED=8 to MED=4**;
- the transcripts have a read-only policy and role; the ECS task, execution and Lambda roles have confused-deputy conditions; the pipeline has a scoped `iam:PassRole` and a permissions boundary; the access key was rotated in four steps; and a break-glass role requires MFA and an external ID;
- four security groups have written egress, SSH comes from a bastion group, and `usms-db-01` is unreachable through five independent controls;
- the controls survived a restart, the five earlier verifiers are unchanged, and `configs/lab-09.env` records the results.

The exceptions are both readback gaps. The permissions boundary is stored and enforced (proven by simulation) but not returned by `get-role`, and IMDSv2 could not be set at all, so it is reasoned about, not observed.

Key concepts learned:
- the two axes of access control;
- the policy evaluation order;
- trust versus identity versus resource policies;
- permissions boundaries and session policies as caps that never grant;
- the PassRole escalation;
- the confused deputy;
- zero-outage key rotation;
- IMDSv2;
- stateful egress control and its limits;
- defence in depth stated as independent controls.

Skills developed include auditing by computation rather than by name, cutting over security rules without a gap, proving negatives by enumerating controls, and verifying every write through a second read path.

---

## 10. Appendix

| Item | Path |
|---|---|
| New policy documents | `aws-floci-course/policies/` (`usms-student-data-ro-policy`, `usms-deploy-policy`, `usms-permissions-boundary`, `trust-ecs-tasks-scoped`, `trust-deploy`, `usms-alb-sg-egress`, `usms-enrolment-sg-egress`, `usms-db-sg-egress`, `usms-egress-allow-all`, `usms-app-sg-ssh-bastion`; Exercises: `usms-app-sg-egress`, `trust-breakglass`, `usms-breakglass-policy`, `trust-lambda-scoped`) |
| Generated names and values | `aws-floci-course/configs/lab-09.env` (17 exports, no key ID) |
| Accepted IAM findings (Exercise 2) | `aws-floci-course/configs/lab-09-accepted-findings.json` |
| Audit and report scripts | `aws-floci-course/scripts/utilities/usms-iam-audit.sh`, `usms-sg-audit.sh`, `usms-reachability-matrix.sh`, `usms-exposure-report.sh`, `usms-bucket-policy-draft.sh` |
| Verification script | `aws-floci-course/scripts/utilities/verify-lab-09.sh` |
| Cleanup script (not run) | `aws-floci-course/scripts/cleanup/lab-09-cleanup.sh` |
| Exercises write-up, including the security review | `aws-floci-course/labs/lab-09-security/exercises.md` |
| Notes, limitations, review questions | `aws-floci-course/notes/lab-09-notes.md` |
| Evidence files (git-ignored) | `aws-floci-course/outputs/lab-09-*` |
| Floci data archive | `~/floci-data-lab-09.tar.gz` (outside the repository) |
| All screenshots | `aws-floci-course/screenshots/lab9/` |

---

## Submission Checklist

- [x] Student information completed
- [x] Objectives stated
- [x] Introduction provided
- [x] Real-world use case described
- [x] Tools listed
- [x] System design included
- [x] Implementation documented
- [x] CLI outputs included
- [ ] Console screenshots attached *(not applicable: Floci is CLI-only, no web console)*
- [x] Analysis completed
- [x] Reflection completed
- [x] Conclusion written
- [x] Appendix attached
