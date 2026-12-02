# AWS Practical Laboratory Report

**Student Name:** Kinley Palden

**Student ID:** 02230287

**Course:** DSO303

**Lab Number / Title:** Lab 08: EKS Scaling and Service Exposure

**Date:** 2026-11-13

---

## 1. Aim / Objective

To make Lab 07's USMS microservices on EKS scale and reachable. The work covers:

- scaling a Deployment by hand, by manifest and with an `autoscaling/v2` HorizontalPodAutoscaler, and mapping the HPA to Lab 06's Application Auto Scaling;
- changing the managed node group's scaling configuration from the AWS side, as a separate control loop;
- using requests, QoS classes, a `nodeSelector` and PodDisruptionBudgets, and stating what each does and does not protect;
- climbing the exposure ladder (`port-forward`, `NodePort`, `LoadBalancer`, `Ingress`) and comparing Ingress with Lab 05's ALB;
- proving the scaling and exposure configuration survives a restart, and saving it to `configs/lab-08.env`.

---

## 2. Introduction

Kubernetes scales on two layers that do not know about each other:

- **Workloads:** a **HorizontalPodAutoscaler** reads CPU from the `metrics.k8s.io` API (served by metrics-server) and writes one integer, a Deployment's `spec.replicas`, keeping average usage near a target percentage **of each pod's CPU request**. Its `behavior` block rate-limits scale-out and delays scale-in.
- **Nodes:** EKS's **managed node group** owns the nodes, and its `desiredSize` moves only when someone (or a Cluster Autoscaler or Karpenter) changes it.

**PodDisruptionBudgets** limit voluntary evictions such as drains, and a **`nodeSelector`** restricts where pods may run.

Exposure is a ladder of Service types:

- **ClusterIP:** internal only;
- **NodePort:** a port on every node;
- **LoadBalancer:** a cloud load balancer;
- **Ingress:** HTTP path routing for many Services through one load balancer, which on EKS the AWS Load Balancer Controller builds as an ALB.

This matters because it is how a containerised service survives a traffic spike and how it is reached at all.

This lab ran on **Floci 1.7.0**, support **path A**, on the cluster as repaired after Lab 07: a real k3s server plus the node group's two agent nodes. The Kubernetes half is genuine. Two AWS-side pieces are not available:
- `update-nodegroup-config`, a course-documented known issue;
- an ingress controller, because Floci disables Traefik.

---

## 3. Use Case

Autoscaling and exposure are what make a containerised web service usable in production:

- an online shop riding a sale;
- a ticketing site at the moment tickets open;
- an API whose traffic follows the working day;
- a SaaS product that puts many microservices behind one public address.

For USMS, the enrolment API must absorb the burst when registration opens, the portal must be reachable at one stable address, node maintenance must not take enrolment down, and the Examinations Office needs the results endpoint on its own path without a second load balancer. This lab builds each piece and measures it.

---

## 4. System Architecture / Design

```mermaid
flowchart TB
    subgraph HOST["My machine"]
        C["curl localhost:8081"] --> F["usms-eks-lbfwd\n127.0.0.1:8081 -> node :80"]
        PF["kubectl port-forward :18080"]
    end
    subgraph CL["usms-eks-cluster (k3s v1.34, namespace usms)"]
        LB["Service usms-gateway  type LoadBalancer\nclusterIP + nodePort 32199 + klipper on 3 nodes"]
        IG["Ingress usms-portal-ingress  / /enrolment /results\nIngress usms-results-ingress  results host, /results\nIngressGroup usms-portal (one ALB on EKS)\nno controller locally"]
        GW["Deployment usms-gateway x2\nPDB minAvailable 1 -> 1 disruption allowed"]
        EN["Deployment usms-enrolment 2..8\nnodeSelector workload=usms\nPDB maxUnavailable 1"]
        RE["Deployment usms-results 2..6\nService usms-results-np NodePort 30080"]
        HPA["HPA usms-enrolment-hpa  cpu 50% of 50m\nup: instant, +100%/+2 per 15s\ndown: 300s window, 1 pod/min"]
        HPA2["HPA usms-results-hpa  cpu 60%"]
        MS["metrics-server -> metrics.k8s.io"]
        LG["usms-loadgen x3 (busybox wget loop)\ndeleted at the end"]
    end
    subgraph AWS["AWS side (Floci records)"]
        NG["usms-eks-nodes  2/4/2\nupdate-nodegroup-config: unsupported"]
    end
    F --> LB --> GW
    PF -.-> GW
    GW -->|"/enrolment/"| EN
    GW -->|"/results/"| RE
    IG -.->|"routing intent"| EN & RE & GW
    MS --> HPA --> EN
    MS --> HPA2 --> RE
    LG --> LB
    NG -.->|"records the nodes\njoined by eks-nodes-join.sh"| CL
```

*Image Source: Mermaid diagram authored for this report from the lab's Section 5 architecture, adjusted to what this build ran.*

---

## 5. Implementation Procedure

All commands were run with AWS CLI v2 and `kubectl` v1.36 against Floci from `aws-floci-course/`, continuing from Labs 01 to 07, with `kubectl` on context `usms-eks` and namespace `usms`.

<br>

#### Step 1: Start the environment, and check what Lab 07 left behind

`usms-enrolment` requests `{"cpu":"50m","memory":"32Mi"}`, and the cluster tag `_lb_ports_` reads `8081,8082` (both from `configs/lab-07.env` and from `describe-cluster`). `verify-lab-07.sh` reported `PASS=30 FAIL=0`. Four Deployments are present (`usms-timetable` is from Lab 07 Exercise 1), with ClusterIP Services, five ConfigMaps and one Secret.

![Step 1 screenshot](../../screenshots/lab8/s1.png)

<br>

#### Step 2: Baseline (Checkpoint 1)

Lab 07's Exercise 5 files are present. `outputs/lab-08-baseline.txt` records the Deployments at 2/1/2/1, every Service as `ClusterIP` with no external address, and three Ready nodes (12 CPUs each: local nodes report the whole machine).

![Step 2 screenshot](../../screenshots/lab8/s2.png)

<br>

#### Step 3: The four dimensions of scaling

The "Your turn" plan is in the notes, in this order:
1. pods (HPA `maxReplicas`), checking that pods become Ready and not `Pending`;
2. nodes, as soon as pods go `Pending`;
3. bigger pods, only if one pod is the bottleneck;
4. bigger nodes last, via a new node group, because that dimension cannot change in place.

![Step 3 screenshot](../../screenshots/lab8/s3.png)

<br>

#### Step 4: Scale by hand

`kubectl scale --replicas=5` created no new ReplicaSet; there were 5 before and 5 after. The watcher showed each pod go `Pending` → `ContainerCreating` → `0/1` → `1/1`, and the endpoints grew only at Ready. Forty requests reached all five pods (11/8/8/8/5). On scale-down, the pods left the endpoints and stayed `Terminating` for about 5 s: Lab 07's `preStop` sleep.

![Step 4 screenshot](../../screenshots/lab8/s4.png)

<br>

#### Step 5: Declarative scaling and drift (Checkpoint 2)

The cluster said 6 while the file said 2, and `kubectl apply` silently restored 2. `kubectl diff` printed `-  replicas: 2` / `+  replicas: 3` and **exited 1**. The file was restored, and no `.bak` files remain.

![Step 5 screenshot](../../screenshots/lab8/s5.png)

<br>

#### Step 6: Requests, limits and QoS

Every pod is `Burstable`, at 50m request and 200m limit. A node's Allocated resources table shows 100m of CPU requested out of 12 cores. On k3s, allocatable equals capacity. The denominator is 50% of 50m, which is 25m per pod.

**Your turn:** the gateway went `Burstable` → `Guaranteed` (200m/128Mi for both requests and limits) → `Burstable`. The pod was **replaced** each time, and `kubectl diff` against its manifest exited 0 afterwards.

![Step 6 screenshot](../../screenshots/lab8/s6.png)
![Step 6 Your turn screenshot](../../screenshots/lab8/s6yourturn.png)

<br>

#### Step 7: The metrics pipeline

`v1beta1.metrics.k8s.io` was `True`, metrics-server was 1/1, and the metrics API was `AVAILABLE`. No install was needed, and `--kubelet-insecure-tls` was **not** used. `kubectl top` showed enrolment idling at `1m`, which is 2% of its request.

![Step 7 screenshot](../../screenshots/lab8/s7.png)

<br>

#### Step 8: The HorizontalPodAutoscaler

`manifests/lab-08/10-hpa-enrolment.yaml` (`autoscaling/v2`) sets min 2, max 8 and CPU 50%, with the `behavior` block: scale-up instant with Percent 100 and Pods 2 per 15 s under `Max`; scale-down after a 300 s window, 1 pod per 60 s, under `Min`. After 30 s the HPA reported `cpu: 2%/50%` with `ScalingActive True ValidMetricFound`.

![Step 8 screenshot](../../screenshots/lab8/s8.png)

<br>

#### Step 9: Load, and the autoscaler responding (Checkpoint 3)

`scripts/utilities/hpa-watch.sh` recorded the whole cycle, on real metrics rather than the fallback:

- Three `usms-loadgen` pods pushed CPU to **63%** within 50 s, and the HPA went **2 → 3** (`New size: 3; reason: cpu resource utilization (percentage of request) above target`). The arithmetic: ceil(2 × 63 / 50) = 3.
- Under load the three pods sat at 15-25m each (about 42%), below target, so it held.
- After the load was removed, CPU was idle within about 90 s, but replicas **stayed at 3 for 4.5 minutes** (the 300 s window), then went **3 → 2** (`All metrics below target`).

![Step 9 screenshot](../../screenshots/lab8/s9.png)

<br>

#### Step 10: Scale the data plane from the AWS side

Before: min 2 / max 4 / desired 2. `update-nodegroup-config --scaling-config minSize=2,maxSize=6,desiredSize=3` failed with an **S3** error (`POST requires either ?uploads…`): Floci does not implement the operation, and the request falls through to its S3 handler. `list-updates` returned nothing. The course's Known Issues page documents this for Lab 08, and the alternative it names, the Step 8-9 HPA drill, was already done. That drill proves load changes the pod count, not the node count. The record stays at 2/4/2, and the cluster at its two agent nodes.

![Step 10 screenshot](../../screenshots/lab8/s10.png)

<br>

#### Step 11: `nodeSelector` (Checkpoint 4, part)

The node group's labels are on its two nodes; the k3s server is deliberately unlabelled.

- **`workload=usms`:** moved both enrolment pods onto the agents.
- **`workload=nonexistent`:** left the new pod `Pending` (`0/3 nodes are available: 3 node(s) didn't match Pod's node affinity/selector`). The old pods kept serving, protected by `maxUnavailable: 0`, and a request still got an answer.
- **Restoring the value:** returned to the existing ReplicaSet.

The `nodeSelector` was then written into `manifests/lab-07/20-enrolment.yaml` by hand, because the lab's Python snippet would not have matched this file. `kubectl diff` showed no spec difference.

![Step 11 screenshot](../../screenshots/lab8/s11.png)

<br>

#### Step 12: PodDisruptionBudgets (Checkpoint 4)

`usms-gateway-pdb` (minAvailable 1) allows **0** disruptions; `usms-enrolment-pdb` (maxUnavailable 1) allows **1**. The enrolment PDB had already been declared by Lab 07 Exercise 4 in another file, so its ownership moved to Lab 08's file, leaving one object in one file. The eviction subresource answered `TooManyRequests: Cannot evict pod as it would violate the pod's disruption budget`, while `kubectl delete pod` went through and the pod was replaced. The dry-run drain cordoned nothing.

![Step 12 screenshot](../../screenshots/lab8/s12.png)

<br>

#### Step 13: Rung one, ClusterIP and `port-forward`

`curl` to the gateway's ClusterIP from the host had no route. `kubectl port-forward svc/usms-gateway 18080:80` reached `/`, `/enrolment/` and `/results/`, one pod through the API server. It stopped answering as soon as the command ended.

![Step 13 screenshot](../../screenshots/lab8/s13.png)

<br>

#### Step 14: Rung two, NodePort (Checkpoint 5)

`usms-results-np` (`80:30080/TCP`, pinned) is a **second** Service on the **same** pods. All three node addresses answered on 30080, including `usms-eks-node-1`, which hosted no results pod. `localhost:30080` did not answer, because the port was not published. The node addresses themselves are reachable from this Linux host over the Docker bridge, much as EC2 nodes are inside a VPC.

![Step 14 screenshot](../../screenshots/lab8/s14.png)

<br>

#### Step 15: Rung three, LoadBalancer

Re-applying a full Service manifest made the gateway `type=LoadBalancer clusterIP=10.43.209.227 nodePort=32161 external=172.17.0.3`. k3s's klipper load balancer fulfilled it, later on all three nodes. I re-pointed the localhost forwarder from Lab 07 to the lab's mapping (`8081` → 80, `8082` → 443), and **`curl localhost:8081/` reached the gateway**. 8082 answers nothing, because the Service has no 443 port. The three AWS annotations are inert locally and explained in the notes.

![Step 15 screenshot](../../screenshots/lab8/s15.png)

<br>

#### Step 16: Rung four, Ingress (Checkpoint 6)

There is no IngressClass and no controller pod, because Floci starts k3s with `--disable=traefik`. `usms-portal-ingress` is stored with three Prefix paths and all five `alb.ingress.kubernetes.io` annotations, but `CLASS <none>` and no `ADDRESS`: the no-controller case. The three routes did answer on `localhost:8081`, but through the **gateway LoadBalancer**, not the Ingress. The notes give the written alternative: the four `elbv2` calls, in order, that the AWS Load Balancer Controller would make.

![Step 16 screenshot](../../screenshots/lab8/s16.png)

<br>

#### Step 17: Practical 2 and Practical 4, compared with both running

Captured side by side:
- **ECS:** 2/2 on `usms-enrolment:2` behind `usms-enrolment-tg`, a scalable target at 2..10, and three scaling policies;
- **EKS:** the Deployments, HPA, Services, Ingress and PDBs.

The scaling and exposure tables and the two prose paragraphs are in the notes.

![Step 17 screenshot](../../screenshots/lab8/s17.png)

<br>

#### Step 18: Persistence (Checkpoint 7)

After `floci-down.sh` and `floci-up.sh` the result was **`PERSISTENCE PROVEN`**: the HPA bounds, both PDBs, every Service type and nodePort (30080 pinned) and the Ingress paths were identical.

Unlike Lab 07 Step 22, the cluster was not deleted. Floci's log shows no "Stopped k3s" line, because since the reboots `eks-recover.sh`, not Floci, has started the k3s container. The configuration survived because the cluster kept running, not because Floci persists Kubernetes state.

The restart stopped one EC2 instance and left another's container exited; both were restarted. `eks-recover.sh` was also extended before the test: it rejoins the nodes before applying manifests, keeps the node group's current size, and re-applies `manifests/lab-08/` without the load generator.

![Step 18 screenshot](../../screenshots/lab8/s18.png)

<br>

#### Step 19: `configs/lab-08.env`

There are **19** exports: `hpa: 2..8 at 50% cpu, scale-in window 300s`, `nodeport: 30080` and `gateway: LoadBalancer`. Two values are documented in the file itself:
- `USMS_INGRESS_CLASS` is empty, because there is no controller (an exception the lab expects);
- `USMS_SVC_GATEWAY_NODEPORT` is 32199, corrected after Exercise 2.

`USMS_NODEGROUP_*` read 2/4/2, because the resize is unsupported.

![Step 19 screenshot](../../screenshots/lab8/s19.png)

<br>

#### Step 20: Commit (Checkpoint 8)

`git status --short` showed nothing under `outputs/`, and `git check-ignore -v outputs/lab-08-baseline.txt` named `.gitignore:8:outputs/*`. The commit includes the updated `manifests/lab-07/20-enrolment.yaml` and `40-gateway.yaml`.

![Step 20 screenshot](../../screenshots/lab8/s20.png)
![Step 20 commit screenshot](../../screenshots/lab8/s20b.png)

<br>

#### Section 8.1: `verify-lab-08.sh`

Built verbatim from the lab, with the same `outputs/.gitkeep` fix as Labs 04 to 07. Result: **`PASS=33 FAIL=1`**. The one failure is `node group maxSize was raised to 6`, the unsupported resize. The smoke test passed.

`verify-lab-07.sh` had to change its exact replica checks (2, 2, 1) to floors, because Lab 08's HPAs and Exercise 2 legitimately change those counts. It is back to `PASS=30 FAIL=0`.

![Section 8.1 screenshot](../../screenshots/lab8/s21.png)

<br>

#### Section 8.2: `lab-08-cleanup.sh`

Built verbatim from the lab; it passes `bash -n` and was **not** run. Section 15's clean-up was done: `usms-loadgen` deleted, Exercise 3's objects deleted, no `.bak` files, and no node cordoned.

![Section 8.2 screenshot](../../screenshots/lab8/s22.png)

<br>

#### Independent exercises

All five are documented in `labs/lab-08-eks-scaling/exercises.md`:

1. `usms-results-hpa` (2..6, 60%, a 180 s window, at most +2 pods per 30 s), dry-run first. Two HPAs report real percentages.
2. The gateway is drainable with **two replicas**, without weakening the PDB, so `ALLOWED DISRUPTIONS` is now 1, with one pod on each agent. This exposed a second "two files, one object" conflict: Lab 07's file still declared the gateway Service and silently demoted it to ClusterIP. That is fixed, and both diffs are clean.
3. Both faults were found with commands:
   - the missing request did **not** give `<unknown>`; the API server defaulted it to the 200m limit, so the pods were `Guaranteed`;
   - `minReplicas` equals `maxReplicas`, giving `TooFewReplicas`.
   Each fix is one field, and the objects were deleted afterwards.
4. A second Ingress joined the portal's ALB through an IngressGroup: a `results.usms.rtc.bt` host with only `/results`, restricted by a source-IP condition, and no second LoadBalancer Service. The cost and failure modes are reasoned through.
5. `lab-08-scaling-evidence.json` (valid, from live calls, with the node group resize stated as unavailable) and the IRSA readiness file (three holders, bucket ARN from the policy, bucket absent, the `usms-enrolment-sa` annotation and why it is not the node role). The 265-word "ECS or Kubernetes" argument is in the notes.

![Exercise 1](../../screenshots/lab8/ex1.png)
![Exercise 2](../../screenshots/lab8/ex2.png)
![Exercise 3](../../screenshots/lab8/ex3.png)
![Exercise 4](../../screenshots/lab8/ex4.png)
![Exercise 5](../../screenshots/lab8/ex5.png)

---

## 6. Results and Evidence

### 6.1 CLI Output

**Screenshot 1: the HPA scaling 2 → 3 under load and back to 2 after the 300 s window (Checkpoint 3, Step 9)**

![Checkpoint 3](../../screenshots/lab8/s9.png)

*Image Source: `aws-floci-course/screenshots/lab8/s9.png`*

<br>

**Screenshot 2: the eviction API refused by the PDB, and a plain delete allowed (Checkpoint 4, Step 12)**

![Checkpoint 4](../../screenshots/lab8/s12.png)

*Image Source: `aws-floci-course/screenshots/lab8/s12.png`*

<br>

**Screenshot 3: the gateway as a LoadBalancer, reached on localhost:8081 (Step 15)**

![Step 15](../../screenshots/lab8/s15.png)

*Image Source: `aws-floci-course/screenshots/lab8/s15.png`*

<br>

**Screenshot 4: `verify-lab-08.sh` (Section 8.1)**

![verify-lab-08](../../screenshots/lab8/s21.png)

*Image Source: `aws-floci-course/screenshots/lab8/s21.png`*

<br>

All screenshots referenced in Section 5 are stored in `aws-floci-course/screenshots/lab8/`.

### 6.2 AWS Console Verification

Not applicable. Floci is a CLI-only emulator with no web console.

---

## 7. Analysis and Discussion

Scaling and exposure are in place and verified:

- an HPA that was **observed** scaling out under real load and holding capacity through its scale-in window;
- a second HPA;
- an enforced `nodeSelector`;
- two PDBs, with the eviction API's behaviour demonstrated;
- the whole exposure ladder, with the LoadBalancer rung reachable on `localhost:8081`;
- `PERSISTENCE PROVEN` across a Floci restart.

`verify-lab-08.sh` reports `PASS=33 FAIL=1`, and every earlier verifier is at its baseline.

**Observed, recorded, conceptual.**

- **Observed:** manual and declarative scaling; drift; QoS classes and pod replacement; the HPA scaling out and in on real metrics; the stabilisation window; `nodeSelector` enforcement; the eviction API refusing while `delete` went through; ClusterIP, `port-forward`, NodePort on every node; and a LoadBalancer fulfilled and reached.
- **Recorded only:** the AWS annotations on the Service and Ingresses, and the node group's scaling configuration. The resize could not even be recorded.
- **Conceptual:** the AWS Load Balancer Controller turning the Ingresses into one ALB, the Cluster Autoscaler and Karpenter, custom metrics, and the cost.

The most useful findings came from **the lab's own design**. Twice, Lab 08 declared an object that a Lab 07 file still declared: the enrolment PDB, and the gateway Service. The second showed the cost exactly as Step 5 warns. A routine `kubectl apply` of an unrelated change demoted the gateway to ClusterIP, `localhost:8081` went dark, and nothing reported an error. The fix was the same both times: each object lives in exactly one file. Re-promoting changed the auto-allocated nodePort (32161 → 32199), which is the lab's own argument for pinning.

Issues encountered and how each was resolved:

- **`update-nodegroup-config` unsupported:** identified by its S3 error, matched to the course's known issue, and its documented alternative used. It accounts for the one verifier failure.
- **No ingress controller:** recorded as the no-controller case, with the `elbv2` mapping written out.
- **Routes answering on 8081:** attributed honestly to the LoadBalancer Service, not the Ingress.
- **Lab 07's verifier:** its exact replica counts conflicted with Lab 08's autoscaling, so it now checks floors.
- **Step 18 restart side effects:** one stopped instance and one exited container, both restarted.
- **Exercise 3's hint:** contradicted by the cluster's request defaulting; the actual behaviour was proven with the Deployment's and the pods' specs side by side.

---

## 8. Reflection

**1. What did you learn about this AWS service?**

That scaling on EKS is two independent loops. The HPA moved `replicas` from 2 to 3 and back within minutes, entirely inside the cluster, while the node group's size is an AWS-side number that nothing connects to it. That is why Cluster Autoscaler and Karpenter exist. I learned that the HPA's percentage is of the pod's **request**, not the node, and what that means if someone changes the request. I learned that every Service type contains the one below it, and that an Ingress is only intent until a controller acts on it. On EKS, that controller is what turns one manifest into Lab 05's ALB.

**2. What challenges did you encounter?**

Keeping the repository and the cluster in agreement. I watched `kubectl apply` silently undo a scale, then silently demote the gateway Service, because two files declared the same object. Both times nothing failed; only checking showed it. The other challenge was honesty about the emulator: separating what the LoadBalancer Service did from what the Ingress did not do, and recording the unsupported node group resize instead of working around it.

**3. How would you apply this service in a real-world cloud environment?**

For each service:
- HPAs on CPU, or on request rate through a metrics adapter, with requests set from load tests and `behavior` tuned for fast scale-out and slow scale-in;
- PDBs everywhere, with at least two replicas so drains can proceed;
- Karpenter (or Cluster Autoscaler) so `Pending` pods add nodes;
- one Ingress or IngressGroup per environment, so ten services share one ALB.

Every manifest has exactly one owner in Git, and every change goes through `kubectl diff`.

**4. What additional concepts or features would you like to explore?**

Karpenter's NodePools, the Prometheus and CloudWatch metrics adapters for HPA scaling on request rate, KEDA for scheduled and queue-based scaling (the Kubernetes answer to Lab 06's scheduled actions), the AWS Load Balancer Controller's TargetGroupBinding, and GitOps (Argo CD or Flux), which removes drift by making Git the only writer.

---

## 9. Conclusion

The objectives were achieved on support path A, with one documented exception:

- `usms-enrolment` scales automatically between 2 and 8 on 50% of its 50m request, observed 2 → 3 under load and back after the 300-second window; `usms-results` has its own HPA;
- a `nodeSelector` and two PodDisruptionBudgets constrain placement and disruption, with their limits demonstrated;
- the gateway is reachable through every rung of the exposure ladder, including `localhost:8081` as a LoadBalancer, and two Ingresses declare the routing an ALB would implement;
- the configuration survived a restart, and `configs/lab-08.env` records it.

The exception is the AWS side: the node group could not be resized on this Floci build (a course-documented known issue), so node scaling is reasoned about, not observed.

Key concepts learned: the four dimensions of scaling; the HPA's algorithm, denominator and `behavior`; QoS classes; the two control loops; PDBs and voluntary disruption; the Service type ladder; and Ingress as declarative ALB configuration. Skills developed include load-testing an autoscaler and reading its decisions, diagnosing with `describe` conditions and events, keeping manifests the single source of truth, and stating precisely which claims an emulator supports.

---

## 10. Appendix

| Item | Path |
|---|---|
| Lab 08 manifests | `aws-floci-course/manifests/lab-08/` (`10-hpa-enrolment`, `11-hpa-results`, `20-loadgen`, `30-pdb-gateway`, `40-service-nodeport`, `50-service-loadbalancer`, `60-ingress`, `61-ingress-results`) |
| Lab 07 manifests changed | `manifests/lab-07/20-enrolment.yaml` (nodeSelector; PDB moved to Lab 08), `40-gateway.yaml` (2 replicas; Service moved to Lab 08) |
| Generated names and numbers | `aws-floci-course/configs/lab-08.env` |
| Exercises write-up | `aws-floci-course/labs/lab-08-eks-scaling/exercises.md` |
| Lab 10 readiness file | `aws-floci-course/labs/lab-08-eks-scaling/lab10-readiness.txt` |
| Notes, comparison tables, limitations, review questions | `aws-floci-course/notes/lab-08-notes.md` |
| Scripts | `aws-floci-course/scripts/utilities/verify-lab-08.sh`, `hpa-watch.sh`; updated `eks-recover.sh`, `verify-lab-07.sh` |
| Cleanup script (not run) | `aws-floci-course/scripts/cleanup/lab-08-cleanup.sh` |
| Evidence files (git-ignored) | `aws-floci-course/outputs/lab-08-*` |
| All screenshots | `aws-floci-course/screenshots/lab8/` |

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
