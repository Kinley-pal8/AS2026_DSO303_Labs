# Lab 08 - Independent Exercises

All commands were run from `aws-floci-course/` against Floci 1.7.0 (support path **A**) on the three-node cluster (k3s server plus the node group's two agent nodes). Captured output is in `outputs/lab-08-ex*.txt` (git-ignored).

---

## Exercise 1 - Basic: a second autoscaler

`usms-results` already declares `cpu: 50m` (Lab 07 Step 14). `manifests/lab-08/11-hpa-results.yaml`:

```yaml
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: usms-results-hpa
  namespace: usms
spec:
  scaleTargetRef: { apiVersion: apps/v1, kind: Deployment, name: usms-results }
  minReplicas: 2
  maxReplicas: 6
  metrics:
    - type: Resource
      resource: { name: cpu, target: { type: Utilization, averageUtilization: 60 } }
  behavior:
    scaleUp:
      stabilizationWindowSeconds: 0
      policies: [ { type: Pods, value: 2, periodSeconds: 30 } ]
    scaleDown:
      stabilizationWindowSeconds: 180
```

```bash
kubectl apply --dry-run=client -f manifests/lab-08/11-hpa-results.yaml   # created (dry run)
kubectl apply -f manifests/lab-08/11-hpa-results.yaml
```

```text
NAME                 REFERENCE                   TARGETS       MINPODS   MAXPODS   REPLICAS
usms-enrolment-hpa   Deployment/usms-enrolment   cpu: 2%/50%   2         8         2
usms-results-hpa     Deployment/usms-results     cpu: 2%/60%   2         6         2
scaleUp={"policies":[{"periodSeconds":30,"type":"Pods","value":2}],"selectPolicy":"Max","stabilizationWindowSeconds":0} scaleDownWindow=180
```

Two HPAs, both reporting real percentages.

**Why 60% and not 50%:** results is read-mostly. Its requests are cheap, uniform reads of published marks, with no write that holds a transaction open. So it can run each pod hotter before latency suffers, and wasting fewer idle pods matters more than the fast reaction enrolment needs when registration opens.

---

## Exercise 2 - Intermediate: make the gateway drainable

**Before:** `usms-gateway-pdb  minAvailable 1  ALLOWED DISRUPTIONS 0`. A single replica cannot be both protected and drainable.

**The fix leaves the PDB alone.** It gives the workload a spare: `replicas: 1` → `replicas: 2` in `manifests/lab-07/40-gateway.yaml`, applied from the file.

```text
-  replicas: 1
+  replicas: 2   # Lab 08 Exercise 2: two replicas so usms-gateway-pdb (minAvailable 1) allows one disruption
usms-gateway-c65b8848b-g72st   1/1   Running   usms-eks-node-1
usms-gateway-c65b8848b-m5ctk   1/1   Running   usms-eks-node-2
usms-gateway-pdb   1   N/A   1                      <- ALLOWED DISRUPTIONS 1
```

`minAvailable: 1` is unchanged. The two pods landed on **different nodes** without any of Lab 07 Exercise 4's three tools, because the scheduler's default scoring spreads pods of one ReplicaSet. If they had shared a node, I would have added the same `topologySpreadConstraints` (`ScheduleAnyway`) that enrolment uses. With only one node, I would have said that two replicas still make the PDB drainable but cannot survive losing that node.

**What the exercise exposed:** the apply printed `service/usms-gateway configured`, and the gateway was back to **ClusterIP**, with `localhost:8081` no longer answering. `40-gateway.yaml` still declared Lab 07's ClusterIP Service, which Step 15's `50-service-loadbalancer.yaml` was meant to replace. Two files owned one object, and the routine apply of one silently undid the other: Step 5's drift lesson in a new form. I removed the Service from `40-gateway.yaml`, leaving a comment pointing at its owner, and re-applied `50-service-loadbalancer.yaml`:

```text
type=LoadBalancer  clusterIP=10.43.209.227  nodePort=32199  external=172.17.0.3 172.17.0.4 172.17.0.5
manifests/lab-07/40-gateway.yaml: 0 spec-level differences
manifests/lab-08/50-service-loadbalancer.yaml: 0 spec-level differences
```

Both `kubectl diff`s are clean. The auto-allocated nodePort changed 32161 → 32199, the lab's argument for pinning ports that anything outside depends on, and `configs/lab-08.env` was corrected.

---

## Exercise 3 - Problem solving: the autoscaler that will not act

The manifest was applied exactly as given (saved in `outputs/lab-08-ex3-usms-reports.yaml`) and diagnosed in this order:

| # | Command | What it revealed |
|---|---|---|
| 1 | `kubectl get hpa usms-reports-hpa` | `cpu: 0%/70%   MINPODS 4   MAXPODS 4   REPLICAS 4` |
| 2 | `kubectl describe hpa` (three conditions) | `AbleToScale True ReadyForNewScale`; `ScalingActive True ValidMetricFound`; **`ScalingLimited True TooFewReplicas`**; event `New size: 4; reason: Current number of replicas below Spec.MinReplicas` |
| 3 | `kubectl get pods -o custom-columns=…QOS…CPUREQ…` | every pod **`Guaranteed`**, request **200m** |
| 4 | `kubectl get deploy usms-reports -o jsonpath='{…resources}'` against the pod's | Deployment: `{"limits":{"cpu":"200m","memory":"128Mi"}}`; pod: the same limits **plus** `"requests":{"cpu":"200m","memory":"128Mi"}` |

**Cause 1, the missing CPU request.** The Deployment declares limits but no request, so the API server **defaulted the request to the limit**. On this cluster that did *not* produce the `<unknown>` the hint predicts: the HPA silently measured against 200m, four times the 50m the course's services use. Every pod became `Guaranteed`, and the target meant "70% of 200m". The fault is real but quiet. Clusters that put a default request on a namespace with a LimitRange, or a pod with no limits either, are where `<unknown>` / `missing request for cpu` appears. **Fix (one field):** `resources.requests.cpu: 50m`.

**Cause 2, prevents action even with perfect metrics.** `minReplicas: 4` and `maxReplicas: 4` leave the clamp exactly one possible value; `ScalingLimited TooFewReplicas` shows the computed count being forced back to 4. **Fix (one field):** `maxReplicas: 8`.

After both fixes, the pods were `Burstable` with `50m`, and the HPA showed `cpu: 0%/70%  MINPODS 4  MAXPODS 8`: a percentage with room to move. (It still reads `TooFewReplicas` at idle, because an idle service wants fewer than its floor of 4. Lowering `minReplicas` would be a design choice, not a fault.) **CLEAN UP:** `kubectl delete deployment,hpa usms-reports usms-reports-hpa` was run.

---

## Exercise 4 - Challenge: expose the results service properly

**The existing Ingress is the wrong shape** for this brief. It puts `/enrolment` on the same public address and rule set as `/results`, which is exactly the exposure the Examinations Office does not want enrolment to share.

**Design: one more Ingress, on the same ALB.** `manifests/lab-08/61-ingress-results.yaml`:

```yaml
metadata:
  name: usms-results-ingress
  annotations:
    alb.ingress.kubernetes.io/group.name: usms-portal          # join the portal's ALB
    alb.ingress.kubernetes.io/group.order: "10"
    alb.ingress.kubernetes.io/scheme: internet-facing
    alb.ingress.kubernetes.io/target-type: ip
    alb.ingress.kubernetes.io/listen-ports: '[{"HTTP": 80}]'
    alb.ingress.kubernetes.io/healthcheck-path: /healthz
    alb.ingress.kubernetes.io/conditions.usms-results: >
      [{"field":"source-ip","sourceIpConfig":{"values":["10.200.0.0/16"]}}]
spec:
  rules:
    - host: results.usms.rtc.bt
      http:
        paths:
          - { path: /results, pathType: Prefix, backend: { service: { name: usms-results, port: { number: 80 } } } }
```

I also added `group.name: usms-portal` (order 20) to the portal Ingress, so the controller merges both into **one ALB**.

| Requirement | How | Rung |
|---|---|---|
| Stable address | A DNS name, `results.usms.rtc.bt`, CNAMEd to the ALB's DNS name. The ALB name outlives pods, nodes and Services | Ingress (4) |
| Normal HTTP port | Listener 80 (`listen-ports`) | Ingress (4) |
| A path of its own | Host rule `results.usms.rtc.bt` + `/results` → `usms-results` | Ingress (4), over a ClusterIP Service (1) |
| Reachable from the university network only | A `source-ip` listener-rule condition with the university's CIDR. `10.200.0.0/16` is a placeholder the Examinations Office supplies | Ingress (4) |
| Enrolment not given the same exposure | The results rule names only `usms-results`, so no host-and-path combination on this rule reaches enrolment | n/a |
| No second load balancer | IngressGroup: both Ingresses become rules on one ALB. **No second `type: LoadBalancer` Service, because every LoadBalancer Service is its own NLB and its own bill**, while the Ingress rides the ALB that already exists | not rung 3 at all |

No NodePort is needed, because `target-type: ip` registers pod IPs directly.

**What this build demonstrated, and what it could not:** both Ingresses are stored with the shared group, the results host, `/results` and the source-IP condition. `kubectl get svc --field-selector spec.type=LoadBalancer` lists only `usms-gateway`, and `usms-results` answers on its ClusterIP. Nothing acts on the Ingresses, because no controller exists (Floci starts k3s with `--disable=traefik`). On real EKS the **AWS Load Balancer Controller** reads these annotations; the `group.name`, `conditions.*` and `scheme` annotations are what implement the sharing and the source restriction.

**Cost.** One ALB is billed whatever the number of rules: an hourly charge plus LCUs (in us-east-1, about USD 0.0225 an hour, roughly USD 16 a month, before traffic). The extra cost of this design is **one more listener rule and target group on the existing ALB, close to nothing**. A second `LoadBalancer` Service would add a second load balancer and its own hourly charge, every hour, for one endpoint.

**If the cluster were unavailable.** The ALB itself is outside the cluster and keeps its address and DNS name, but its targets are pod IPs. If the pods or nodes are gone, every target turns unhealthy and the Examinations Office gets **HTTP 503** from a load balancer that still exists. If only the control plane is down, running pods keep serving, but nothing can change: no new targets register, no scaling happens, and the Ingress cannot be edited.

---

## Exercise 5 - Integration: the artefacts Lab 10 needs

**Part 1, `outputs/lab-08-scaling-evidence.json`.** Assembled by a Python script from live calls: `kubectl get hpa … -o json`, `kubectl get deploy … -o json`, `aws eks describe-nodegroup`, and a live attempt at `update-nodegroup-config`. It passes `python3 -m json.tool` (3,118 bytes) and holds:

- the HPA's full spec and status (`currentMetrics: averageUtilization 2, averageValue 1m`);
- the Deployment's replicas (2 desired, 2 ready) and its `nodeSelector`;
- the node group's `scalingConfig` (2/4/2), plus an explicit `resizeAvailable: false` with the error text and a note naming the known issue, so the absence is stated, not omitted;
- a UTC timestamp.

**Part 2, `outputs/lab-08-lab06-readiness.txt`.** Re-derived from IAM, not copied from Lab 07:

```text
policy ARN      : arn:aws:iam::000000000000:policy/USMSStudentDataReadWrite  (default version v1)
roles carrying it: usms-ec2-app-role, usms-ecs-task-role, usms-eks-node-role
bucket ARN      : arn:aws:s3:::usms-student-data   (read out of the policy document)
bucket exists   : NO - head-bucket fails; Lab 10 creates it
IRSA ServiceAccount: usms/usms-enrolment-sa (exists)
  eks.amazonaws.com/role-arn: arn:aws:iam::000000000000:role/usms-enrolment-irsa-role
```

The annotated role would be a **new** role, `usms-enrolment-irsa-role`, trusting the cluster's OIDC provider for `sub = system:serviceaccount:usms:usms-enrolment-sa` and carrying `USMSStudentDataReadWrite`. It is **not** `usms-eks-node-role`, for two reasons:

- the node role trusts `ec2.amazonaws.com`, not a web identity, so no ServiceAccount token can assume it;
- its permissions already reach every pod on every node, which is what IRSA exists to avoid.

Both files are git-ignored (`.gitignore:8:outputs/*`). A copy, holding no secrets, is in `labs/lab-08-eks-scaling/lab10-readiness.txt`.

**Part 3:** "ECS or Kubernetes for USMS" is appended to `notes/lab-08-notes.md` (265 words): ECS on Fargate, three observations from Practicals 2 and 4, and the strongest argument against it.
