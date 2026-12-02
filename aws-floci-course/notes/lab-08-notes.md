# Lab 08 Notes

## Support path

Path A, carried over from Lab 07, on the repaired cluster: one k3s server plus the node group's two agent nodes (`usms-eks-node-1`, `-2`, labelled `workload=usms tier=app` from the node group record), metrics-server present, and `localhost:8081-8082` forwarded to the cluster's load-balancer ports. `verify-lab-07.sh` was `PASS=30 FAIL=0` before starting, the CPU request was `50m`, and the `_lb_ports_` tag read `8081,8082`.

What the build could not do:

- **`update-nodegroup-config` is not implemented.** The CLI call returns an *S3* error (`InvalidArgument: POST requires either ?uploads, ?uploadId, ?restore or ?select parameter`): the request falls through to Floci's S3 handler. The course's Known Issues page lists this for Lab 08 and names the alternative used here, the Step 8-9 HPA drill, which "proves that load changes the number of pod replicas" and "does not add nodes".
- **No ingress controller.** Floci starts k3s with `--disable=traefik`, so no IngressClass exists and the Ingress gets no address (Step 16).

## Step 3 "Your turn": ten times the traffic

1. **Dimension 1 first (more pods):** raise `maxReplicas` and let the HPA work, checking `kubectl get hpa` and that the new pods become Ready rather than `Pending`.
2. **Dimension 3 next (more nodes)**, the moment pods go `Pending` with `Insufficient cpu`: raise the node group's `desiredSize`/`maxSize` (or let Cluster Autoscaler or Karpenter do it), checking `kubectl get nodes` shows the new nodes Ready and the pending pods scheduled.
3. **Dimension 2 only if one pod is the bottleneck** (a single request needs more CPU or memory than a pod has), checking `kubectl top pods` against the limit, and accepting that every pod is replaced.
4. **Dimension 4 last, and planned:** it cannot change in place, so it means a new node group with bigger instances, then cordon and drain the old one.

## Step 4: scaling by hand

`kubectl scale --replicas=5` left the ReplicaSet count at 5 (no new ReplicaSet: only `spec.replicas` changed). The watcher showed each new pod `Pending` → `ContainerCreating` → `0/1 Running` → `1/1 Running`, and the endpoint list grew only at `1/1`. Forty requests through the gateway reached all five pods (11/8/8/8/5). On scale-down the three pods stayed `Terminating` for about 5 seconds: Lab 07 Exercise 4's `preStop: sleep 5`.

## Step 5: drift

`kubectl scale --replicas=6` gave 6 in the cluster while the file said 2; `kubectl apply -f manifests/lab-07/20-enrolment.yaml` silently brought it back to 2. `kubectl diff` printed `-  replicas: 2` / `+  replicas: 3` and **exited 1**, which means "there is a difference", not an error.

## Step 6: QoS, and the "Your turn"

All six pods are `Burstable` (requests 50m/32Mi, limits 200m/128Mi). On these k3s nodes **allocatable equals capacity** (12 CPUs, 15775872Ki): k3s reserves nothing for the kubelet by default, unlike an EKS AMI.

**Your turn:** `kubectl set resources deployment/usms-gateway --requests=cpu=200m,memory=128Mi --limits=cpu=200m,memory=128Mi` made the gateway `Guaranteed`, and setting the requests back to 50m/32Mi returned it to `Burstable`. The pod was **replaced** each time (`…k7pbb` → `5d656f46dd-2tj4d` → `c65b8848b-nj7hm`), because resources are part of the pod template and a running container's resources cannot change: that is dimension 2, and why VerticalPodAutoscaler is used far less than the HPA. Afterwards `kubectl diff` against `40-gateway.yaml` exited 0. I would want `Guaranteed` for something that must never be evicted under node memory pressure and needs predictable CPU: a database, or a latency-critical gateway on a crowded node.

## Step 7

The metrics API was already available (`v1beta1.metrics.k8s.io kube-system/metrics-server True`), so Parts 2 and 3 were not needed and `--kubelet-insecure-tls` was **not** used. Idle enrolment pods were at `1m`, 2% of the 50m request.

## Step 8: the HPA, and its arithmetic by hand

`TARGETS cpu: 2%/50%`, `ScalingActive True ValidMetricFound`. Worked by hand for the observed scale-out: two pods at 63% → `ceil(2 × 63 / 50) = ceil(2.52) = 3`. Both scale-up policies allowed +2 (Percent 100 of 2, and Pods 2), so `selectPolicy: Max` would have allowed 4, but the computed need was 3, and the HPA never exceeds what the metric asks for.

## Step 9: observed, not fallback

| UTC | CPU / target | Replicas | Event |
|---|---|---|---|
| 04:29:05 | 2% | 2 | `usms-loadgen` (3 pods) applied |
| 04:29:56 | **63%** | **2 → 3** | `New size: 3; reason: cpu resource utilization (percentage of request) above target` |
| 04:30-04:32 | 50% → 42% | 3 | three pods at 15m, 24m and 25m: below target, so it holds |
| 04:31:40 | | 3 | load removed (`--replicas=0`) |
| 04:33:15 | 2% | **3** | CPU back to idle about 90 s later (metrics-server's sampling lag) |
| 04:37:30 | 2% | **3 → 2** | `New size: 2; reason: All metrics below target` |

Capacity was held for about 4.5 minutes after the CPU fell: the `scaleDown.stabilizationWindowSeconds: 300` window, measured from the last high recommendation. The run reached 3, not the lab example's 4, because this machine gave the load generators less CPU than the example assumed.

## Step 10: the node group could not be resized

`describe-nodegroup` read min 2 / max 4 / desired 2 before and after; `update-nodegroup-config --scaling-config minSize=2,maxSize=6,desiredSize=3` failed with the S3 error above; `list-updates` returned nothing, so there was no Update object to read. On real AWS the call returns an `InProgress` Update, the Auto Scaling group launches a third instance, and it joins `Ready` within minutes. On this build, nodes come only from `eks-nodes-join.sh` reading the record, so the record staying at 2 means 2 agent nodes. `verify-lab-08.sh`'s `node group maxSize was raised to 6` check fails for this reason, and it is the only failure.

## Step 11: `nodeSelector`

The labels reached the node group's two nodes (applied by `eks-nodes-join.sh` from the record); the k3s server is not part of the node group and was deliberately not labelled by hand (Part 2 skipped). With `workload=usms` both enrolment pods moved onto the agents; with `workload=nonexistent` the new pod stayed `Pending` (`0/3 nodes are available: 3 node(s) didn't match Pod's node affinity/selector`) while `maxUnavailable: 0` kept both old pods serving, and a request still got an answer. The lab's Python snippet would not have matched my `20-enrolment.yaml` (the Exercise 4 spread constraint sits between `spec:` and `containers:`) yet would still have printed "nodeSelector added"; I inserted it by hand and `kubectl diff` showed no spec difference.

## Step 12: PDBs

`usms-gateway-pdb` (minAvailable 1) → `ALLOWED DISRUPTIONS 0`; `usms-enrolment-pdb` (maxUnavailable 1) → `1`. The eviction subresource answered `Error from server (TooManyRequests): Cannot evict pod as it would violate the pod's disruption budget.`; `kubectl delete pod` went straight through and the ReplicaSet replaced the pod. The `drain --dry-run=client` listed the enrolment and gateway pods and cordoned nothing.

**One object, one file.** Lab 07 Exercise 4 had already declared `usms-enrolment-pdb` (minAvailable 1) in `manifests/lab-07/20-enrolment.yaml`. With both files declaring it, every apply of either would flip the spec. Lab 08 now owns it: the Lab 07 file has a comment where it was, and applying the Lab 08 file removed `minAvailable` through the three-way merge.

## Steps 13-16: the exposure ladder

| Rung | Observed |
|---|---|
| ClusterIP | `curl http://10.43.209.227/` from the host: no route |
| port-forward | `localhost:18080` reached `/`, `/enrolment/`, `/results/` through the API server, one pod at a time; it stopped answering the moment the command was killed |
| NodePort | `usms-results-np 80:30080/TCP`; all three node addresses answered, including `usms-eks-node-1`, which hosted no results pod. `localhost:30080` did not (not published), but this Linux host can route to the node addresses on the Docker bridge, much as hosts in a VPC can reach EC2 nodes |
| LoadBalancer | `type=LoadBalancer clusterIP=10.43.209.227 nodePort=32161 external=172.17.0.3` (later all three nodes). k3s's klipper load balancer fulfilled it, and **`curl localhost:8081/` reached the gateway** through `usms-eks-lbfwd`. I re-pointed that forwarder to `8081 → 80` and `8082 → 443`, matching k3d's `8081:80@loadbalancer` mapping that the `_lb_ports_` tag stands for; 8082 answers nothing because the Service has no 443 port |
| Ingress | Stored with three Prefix paths and all five ALB annotations; `CLASS <none>`, no `ADDRESS`: **no controller acts on it** (Traefik disabled). The three routes did answer on `localhost:8081`, but through the **gateway LoadBalancer's** nginx rules, not through the Ingress |

**Step 16's written alternative:** with the AWS Load Balancer Controller, this Ingress would make the controller do what I did by hand in Lab 05, in this order:

1. `aws elbv2 create-load-balancer` (`scheme: internet-facing`, in the subnets tagged `kubernetes.io/role/elb`, with a controller-made security group);
2. `aws elbv2 create-target-group --target-type ip --health-check-path /healthz`, once per backend Service (enrolment, results, gateway);
3. `aws elbv2 create-listener --port 80` (`listen-ports`), its default action a fixed 404;
4. `aws elbv2 create-rule`, one per path, with priorities the controller derives (longest path first);

and then `register-targets` / `deregister-targets` continuously as the Endpoints change, the job ECS did for Lab 05.

**The gateway Service had two owners too** (found in Exercise 2): `manifests/lab-07/40-gateway.yaml` still declared the ClusterIP `usms-gateway` Service that Step 15 replaced, so applying it demoted the gateway back to ClusterIP and `localhost:8081` stopped answering. The Service now lives only in `manifests/lab-08/50-service-loadbalancer.yaml`. Re-promoting allocated a new nodePort, **32199** instead of 32161, which is the lab's own argument for pinning.

## Step 17: Practical 2 and Practical 4, compared with both running

ECS: `usms-enrolment-svc` desired 2 / running 2, `usms-enrolment:2`, target group `usms-enrolment-tg`, grace period `null` (Floci), scalable target 2..10, three policies (CPU and request-count target tracking, one step policy). EKS: four Deployments, two HPAs, the gateway as LoadBalancer, the NodePort, two Ingresses, two PDBs.

### Scaling

| Question | ECS + Application Auto Scaling | Kubernetes + HPA |
| --- | --- | --- |
| What integer is written? | The service's `desiredCount` | The Deployment's `spec.replicas` |
| Who writes it? | Application Auto Scaling, through a service-linked role | The HPA controller |
| Where does that thing run? | An AWS regional service, outside anything I own | The cluster's controller manager (on EKS, in the AWS-operated control plane) |
| Where does the metric come from? | CloudWatch (`AWS/ECS`, `AWS/ApplicationELB`, my custom metric) | `metrics.k8s.io`, from metrics-server scraping the kubelets |
| What does "50% CPU" mean - 50% of what? | Of the CPU **reserved for the task** (256 units for `usms-enrolment:2`) | Of the container's **CPU request** (50m): 25m average per pod |
| How is scale-in slowed down? | `ScaleInCooldown: 300` | `behavior.scaleDown.stabilizationWindowSeconds: 300`, plus a 1-pod-per-minute policy |
| What happens if there is no capacity for the new instance/pod? | Nothing visible: Fargate always finds capacity | The pod sits `Pending` until a node is added (Cluster Autoscaler or Karpenter, or by hand) |
| What creates the alarms, if anything? | Two CloudWatch alarms per target-tracking policy, created and owned by Application Auto Scaling | No alarms: the controller polls every 15 seconds |

### Exposure

| Question | ECS + ALB (Lab 05) | Kubernetes + Ingress (Step 16) |
| --- | --- | --- |
| How many AWS objects did I create by hand? | Five: the ALB, its security group, the target group, the listener and the rule (plus the ingress rule for the service's SG) | None: one Ingress object, and the controller would create the same ALB, target groups, listener and rules |
| What is the target type, and why? | `ip`, because each Fargate task has its own ENI address | `ip` (`target-type: ip`), because each pod has its own VPC address under the VPC CNI |
| How are targets registered and deregistered? | ECS registers each task as it starts and deregisters it (after a 30 s delay) as it stops | The controller watches Endpoints and registers or deregisters pod IPs as readiness changes |
| How are competing routing rules disambiguated? | Explicit numeric rule priority | Longest matching path wins (the controller turns that into priorities) |
| What would I change to move this to another cloud? | Everything: the ALB, target group and ECS wiring are AWS-only | Only the annotations and the ingress class; the Ingress `spec` and the Services move unchanged |
| What is the cost of exposing ten services? | Ten listener rules on one ALB if I build them by hand, or ten ALBs if I do not | One ALB for one Ingress (or one IngressGroup) with ten paths; ten `LoadBalancer` Services would be ten NLBs |

### Two paragraphs, in prose

1. If the AWS control plane has a bad afternoon, **ECS scaling stops entirely**: Application Auto Scaling, CloudWatch alarms and the ECS API are all regional AWS services, and I can only read their state through the same APIs that are failing. **The HPA keeps working** as long as the cluster's control plane is up: it runs in the controller manager and reads metrics from inside the cluster. It cannot add *nodes* without the EC2 and Auto Scaling APIs, so it would fill existing capacity and then leave pods `Pending`. With `kubectl describe hpa`, `kubectl top` and the events, I can debug that from inside the cluster. On EKS the control plane is itself AWS-operated, so this is a difference of degree, not of kind.
2. For USMS I would choose **ECS on Fargate**: no nodes to patch or size, scaling configured with three API calls, and a failure mode (Fargate capacity) that is AWS's problem rather than mine, which matters for a small team that touches the platform twice a year. The strongest argument **against** it is this lab: the Kubernetes version's whole scaling and exposure configuration is a directory of portable files that I could re-apply in seconds, and the HPA kept working without any AWS API. ECS's configuration is a set of imperative calls spread across four services.

## Step 18: persistence

`PERSISTENCE PROVEN`: the HPA bounds, both PDBs, every Service type and nodePort (including the pinned 30080 and the gateway's then-32161) and the Ingress paths were identical after `floci-down.sh` / `floci-up.sh`. (The first comparison also showed two status lines I had accidentally written into the "after" file; they were not configuration, and the clean re-run is in `outputs/lab-08-step18-diff.txt`.)

**Why it survived this time, unlike Lab 07 Step 22:** Floci's log has no "Stopped k3s container" line, and the k3s container's start time (03:50) predates Floci's (04:51). Since the reboots, the k3s container has been started by `eks-recover.sh`, not by Floci, so Floci no longer tracks it and its shutdown left it running. The configuration survived because the cluster kept running, **not** because Floci now persists Kubernetes state. The restart did stop `usms-db-02` and left `usms-web-02`'s container exited; I restarted both, and the ALB targets stayed healthy. `eks-recover.sh` now also rejoins the agents *before* applying manifests (enrolment's `nodeSelector` needs them), keeps the node group's current size when it has to rebuild, and re-applies `manifests/lab-08/` without the load generator.

## Step 19

19 exports. Two documented values: `USMS_INGRESS_CLASS` is empty (no ingress controller, one of the lab's three expected exceptions), and `USMS_NODEGROUP_*` read Lab 07's 2/4/2 because the resize is unsupported. `USMS_SVC_GATEWAY_NODEPORT` was corrected to 32199 after Exercise 2.

## Floci limitations hit in this lab (Floci 1.7.0)

| What happened on Floci | What real AWS would have done |
|---|---|
| `update-nodegroup-config` is unimplemented and answers with an S3 error; `list-updates` returns nothing | An asynchronous Update object; the ASG launches the extra node |
| No ingress controller (`--disable=traefik`); the Ingress is stored without an address | The AWS Load Balancer Controller builds an ALB from it |
| A LoadBalancer Service is fulfilled by k3s's klipper on the node addresses, published to `localhost` only by my `usms-eks-lbfwd` forwarder | An NLB in the public subnets with pod IPs as targets |
| NodePorts are not published to `localhost` | Reachable from anything the node security group admits |
| Allocatable equals capacity on every node | The EKS AMI reserves CPU and memory for the kubelet and system |
| A Floci restart stopped one EC2 instance and left another's container exited | Nothing on the operator's laptop affects either |

**Lab text differences and bugs:**

- Step 11's Python edit silently does nothing when anything sits between `spec:` and `containers:`, yet prints "nodeSelector added".
- Step 12 creates `usms-enrolment-pdb`, which Lab 07 Exercise 4 had already declared in another file; Step 15 replaces the gateway Service that `40-gateway.yaml` still declares. Both are "two files, one object" conflicts; each now has a single owner.
- Exercise 3's hint expects the missing request to give `<unknown>`. It does not: the API server defaults requests to limits when only limits are set, so the HPA silently measures against 200m (the pods were `Guaranteed`).
- `verify-lab-07.sh` checked exact replica counts (2, 2, 1), which Lab 08's HPAs and Exercise 2 legitimately change; it now checks floors. `verify-lab-08.sh` got the same `outputs/.gitkeep` fix as Labs 04 to 07.
- Leftovers from the old numbering are kept as written: `lab: "05b"` labels and `USMS_K8S_MANIFEST_DIR_05B`.

**Verification:** `verify-lab-08.sh` `PASS=33 FAIL=1`, the one failure being the unsupported node group resize. All other verifiers at their baselines: 02, 03, 04 and 07 `FAIL=0`; 05 and 06 with their documented 2 and 3.

## ECS or Kubernetes for USMS

**Recommendation: ECS on Fargate.** USMS is one small team, one region, eight quiet months and two very busy ones. Three things I saw in Practicals 2 and 4 decide it:

- **Fargate never ran out of room.** In Lab 06 a new task needed only a number; in this lab the HPA's extra pods depend on nodes being there, and resizing the node group is a separate API (Step 10) with nothing connecting the two unless I install and operate Cluster Autoscaler or Karpenter, each needing IRSA (Lab 07 Step 21).
- **Kubernetes asked more of me to stay correct.** I found two "one object, two files" conflicts in this lab alone: the enrolment PDB, and the gateway Service, which one routine apply silently demoted to ClusterIP and took `localhost:8081` offline. Lab 07 needed a recovery script, join scripts and a webhook fix to survive reboots. ECS's state lived in AWS and survived everything.
- **The busy period is predictable.** Lab 06 showed that scheduled actions and a raised floor handle a known peak, and its target tracking already reacts within minutes.

**The strongest argument against my choice:** the Kubernetes version's entire scaling and exposure configuration is eight small files that rebuilt the application on a new cluster in about a second (Lab 07 Step 22), the HPA kept scaling with no AWS API involved, and an Ingress would expose ten services for the price of one ALB. If USMS grew to many services, or had to leave AWS, that portability would outweigh the operating cost I am avoiding.

## Review Questions

### 1. "Scales when the node hits 50% CPU"

Wrong denominator. `averageUtilization: 50` means the **average pod uses 50% of its own CPU request**: with `usms-enrolment`'s 50m request, an average of 25m per pod. The node's CPU (12 cores here) never enters the calculation; Step 9 scaled out while the nodes were at 0-1%.

If someone halves the request to 25m without changing the HPA, the same usage reads as twice the percentage. Pods at 20m go from 40% (no action) to 80% (scale out), so the HPA adds pods at half the load it used to. Each pod now reserves only 25m, so the scheduler packs twice as many onto a node. Measured by replica count, the workload ends up with **more** replicas. Measured by guaranteed capacity, each replica is promised **less**, and scaling becomes more aggressive. Every percentage recorded before the change is no longer comparable with those recorded after it.

### 2. Ten times the traffic by Monday

1. **Load test today** to measure one pod's real capacity at the target CPU, and check that the downstream gateway and data stores are not the true limit.
2. **Dimension 1:** raise the HPA's `maxReplicas` to cover ten times the current replica count, and consider raising `minReplicas` for Monday morning. *Check:* the HPA moves and every new pod reaches Ready, not `Pending`.
3. **Dimension 3:** add nodes before Monday: raise the node group's `desiredSize` and `maxSize`, or rely on a Cluster Autoscaler. *Check:* `kubectl get nodes` shows them Ready, and `kubectl describe node` shows room under Allocated resources.
4. **Dimension 2** only if one pod's limit is the bottleneck. *Check:* throttling at the 200m limit. Changing it replaces every pod, so do it before Monday, not during.

**Dimension 4, bigger nodes, cannot change in place.** If `t3.small` is too small, create a second node group with larger instances, cordon and drain the old group (the PDBs keep the services up while it drains), then delete the old one.

### 3. Outside the workload versus inside the cluster

- **Failure isolation runs in opposite directions.** Application Auto Scaling keeps working when my tasks are broken, because it is a regional AWS service, but it is unavailable to me whenever that service or CloudWatch is. The HPA keeps working when AWS's scaling APIs are degraded, because it lives in the controller manager and reads metrics-server. But if the cluster's control plane or metrics-server fails, it silently stops: Step 8 showed `<unknown>` is the symptom.
- **Who can see and change it.** Lab 06's policies are AWS resources governed by IAM and auditable in CloudTrail. The HPA is a Kubernetes object governed by RBAC; anyone who can `kubectl apply` in `usms` can change it, and it is versioned in Git with the workload, as `manifests/lab-08/10-hpa-enrolment.yaml` is.
- **Signals.** Application Auto Scaling can scale on any CloudWatch metric, including request count (Lab 06). The HPA sees only CPU and memory unless I install a metrics adapter (Section 11).

### 4. Four pods `Pending` for twenty minutes

The HPA did its job: it computed 8 and wrote `spec.replicas: 8`. That is one control loop. The scheduler then found no node with enough unreserved CPU and memory, so four pods are `Pending` with `FailedScheduling: Insufficient cpu`. Adding nodes is a **second, separate control loop** (the node group's `desiredSize`, Step 10), and nothing connects the two unless a component watches for `Pending` pods and raises `desiredSize`. That component is the **Cluster Autoscaler** (or **Karpenter**, which launches instances directly). Without either, the pods wait until a person resizes the node group.

**Lowering the CPU request is the wrong fix.** It is the HPA's denominator, so the same usage suddenly reads as a higher percentage and the HPA asks for still more replicas. It also lets the scheduler cram more pods onto each node than they can really be given, trading `Pending` for throttling and noisy neighbours. And it makes every recorded utilisation figure incomparable with those before it. The right fix is capacity: more nodes, or a lower `maxReplicas`.

### 5. NodePort versus LoadBalancer

A **NodePort** opens one port, 30000-32767, on **every node**, and kube-proxy forwards it to a ready pod anywhere. `usms-eks-node-1` answered on 30080 while hosting no results pod. A client must know a node's address, and that address goes away when the node does.

A **LoadBalancer** Service *contains* a NodePort (the gateway kept `nodePort 32161`) and adds an external load balancer with **one stable address**, which health-checks the nodes or, with `target-type: ip`, the pods directly.

A requirement the wrong choice fails: *"the portal must stay reachable at one address on port 80 while a node is drained and replaced."* A NodePort fails it twice: clients hold a specific node address, which disappears with the node, and the port is in the 30000s, not 80. A LoadBalancer meets it: one address on port 80, and the load balancer stops sending traffic to the drained node.

### 6. `/enrolment` through the Ingress or through the gateway

I would route `/enrolment` **through `usms-gateway`**: delete the `/enrolment` and `/results` rules and keep `/ → usms-gateway`. The gateway does things the Ingress rule does not:

- It **strips the prefix**: the trailing slash on `proxy_pass` turns `/enrolment/x` into `/x`. The Ingress rule passes `/enrolment/x` unchanged to a backend that serves `/`. It only worked here because the enrolment nginx answers every path.
- It **adds `X-Forwarded-For` and `Host` headers**.
- It is **one place for cross-cutting policy**: rate limits, authentication or logging later apply to every route.

The argument for the direct rule is one fewer hop and the gateway no longer being a single choke point. That is better served by running two gateway replicas, as Exercise 2 now does, than by bypassing the gateway for some routes.

### 7. Why `minAvailable: 1` let `kubectl delete pod` through

A PDB constrains **evictions**, the cooperative API that `kubectl drain`, node upgrades and autoscalers use. Step 12 showed the eviction refused (`TooManyRequests`), while `kubectl delete pod` is a direct instruction from someone with permission, so it goes through. That is correct: a PDB is not a lock against operators, and involuntary losses (a kernel panic, an OOM-killing kubelet, an instance terminated in the console) never consult it at all.

- **Voluntary disruptions** are asked for through an API: drain, scale-in of nodes, managed node group upgrades.
- **Involuntary disruptions** simply happen.

**Where a PDB saves production:** an EKS managed node group upgrade on a Friday drains nodes one after another. Without a PDB, both `usms-enrolment` pods can be evicted from successive nodes faster than replacements become Ready, and enrolment is briefly down. With `maxUnavailable: 1`, each drain waits until the evicted pod's replacement is Ready before evicting the next one. Lab 07 Exercise 4's 75-of-75 drain is that behaviour, measured.
