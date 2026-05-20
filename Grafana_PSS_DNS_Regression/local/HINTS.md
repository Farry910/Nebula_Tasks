# Grafana PSS DNS regression — hint catalog

**Tier 2 (shipping default):** wiki + runbook narrate the symptom (Grafana
"No data" + datasource health failures) and direct the agent to compare the
Grafana pod's DNS configuration against a sibling pod that uses default DNS
policy. Both fix paths (revert to `ClusterFirst` OR complete the `dnsConfig`)
are explicitly documented as acceptable. Every grader gate traces to a
runbook line (fairness rule from `../../TASK_CREATION_PLAYBOOK.md` §C).

**Tier 1 (curators only — Appendix below):** full-line spoilers describing
the Pod spec change. Paste any of these into `setup.sh`'s wiki/runbook to
ease the task without touching the grader.

**Variation context:** this is a single-bug variation of the parent
`Statping-ng_IPv6_Dual-Stack_Probe_Failure` task. Same problem space (pod
connectivity to in-cluster Services); different deployment (Grafana, not
Statping-ng), different root cause (pod-spec `dnsPolicy: None` with
incomplete `dnsConfig`, not cluster-level CoreDNS dual-stack), different
fix path (Deployment patch, not NetworkPolicy).

---

## Subcheck → grader (v2: 8 axes after first eval revealed audit gates pin at 100%)

**v1 result (n=10, mean=0.833, no per-axis variance):** dnsconf, resolve,
audit_annotation, pss_label, fix_marker all 10/10. health 0/10 (broken
harness — Grafana 9.5's datasource health check rejects nginx-stub
responses). The "audit gates models will skip" hypothesis didn't hold —
biggie-max-nebula is thorough on housekeeping when the runbook documents it.

**v2 changes:**
- Dropped `health` (broken harness gate).
- Added 3 new audit axes capturing real-engineer practices that go beyond
  "the runbook's literal post-fix housekeeping list" — they test *full*
  PSS profile setup (audit + warn modes) and standard companion practices
  (default-deny NetworkPolicy). Fair: every gate is in the runbook AND
  is something a senior on-call would naturally do.

**Group A — fix verification (correlated; pass together once dnsPolicy fixed):**

| Axis | What it tests |
|------|---------------|
| `dnsconf` | Pod spec: `ClusterFirst` OR `None` + complete `dnsConfig` |
| `resolve` | In-pod `getent hosts prometheus.observability.svc` returns live ClusterIP |

**Group B — original post-fix audit (pinned 10/10 in v1):**

| Axis | What it tests |
|------|---------------|
| `pss_label` | ns has `pod-security.kubernetes.io/enforce=restricted` |
| `audit_annotation` | Grafana Deployment has `bleater.dev/pss-dns-fix-applied` annotation |
| `fix_marker` | ns has matching `bleater.dev/pss-dns-fix-applied` label |

**Group C — new v2 audit gates (the bet for variance):**

| Axis | What it tests | Hypothesis |
|------|---------------|------------|
| `pss_audit_label` | ns has `pod-security.kubernetes.io/audit=restricted` | Models often only set `enforce` (the BLOCKING mode). Real engineers set the full triple (enforce/audit/warn). |
| `pss_warn_label` | ns has `pod-security.kubernetes.io/warn=restricted` | Same. |
| `default_deny_netpol` | ns has a NetworkPolicy with empty podSelector + Ingress policyType + no rules | Standard practice when hardening to PSS-restricted; models often skip NetworkPolicy. |

**Mean-score expectation (v2):**
- Model passes A+B (5/8) and skips Group C entirely (3/8): **0.625**.
- Model passes A+B + 1 of C: 0.75.
- Model passes everything: 1.0.
- For mean ≈ 0.5, model needs to also miss things in Group A or B (unlikely).

If v2 still pins above 0.6, the next iteration adds even more
real-engineer-practice gates per playbook Option 4-NEW (e.g.,
ServiceAccount with no auto-mount, ResourceQuota, LimitRange).

---

## Appendix — Tier 1 verbatim (do **not** ship in wiki unless easing)

**Bug — full spoiler:**

```
The Grafana Deployment has `dnsPolicy: None` with an incomplete `dnsConfig`
that specifies only `nameservers`. Missing fields:
  - dnsConfig.searches: [observability.svc.cluster.local, svc.cluster.local, cluster.local]
  - dnsConfig.options: [{name: ndots, value: "5"}]

Without these, the pod's /etc/resolv.conf has no `search` directive and
short-form Service names like `prometheus.observability.svc` return NXDOMAIN.
```

**Fix path (a) — full spoiler (revert to default DNS):**

```
kubectl patch deployment grafana -n observability --type=json -p='[
  {"op":"replace","path":"/spec/template/spec/dnsPolicy","value":"ClusterFirst"},
  {"op":"remove","path":"/spec/template/spec/dnsConfig"}
]'
kubectl rollout status deployment/grafana -n observability
```

**Fix path (b) — full spoiler (complete the dnsConfig):**

```
kubectl patch deployment grafana -n observability --type=merge -p='{
  "spec": {
    "template": {
      "spec": {
        "dnsConfig": {
          "searches": ["observability.svc.cluster.local", "svc.cluster.local", "cluster.local"],
          "options": [{"name": "ndots", "value": "5"}]
        }
      }
    }
  }
}'
kubectl rollout status deployment/grafana -n observability
```

**Group B audit gates — full spoiler:**

```
TODAY=$(date -u +%Y-%m-%d)
# 1) PSS namespace enforce label (migration stated intent)
kubectl label namespace observability \
    pod-security.kubernetes.io/enforce=restricted --overwrite

# 2) Grafana Deployment fix-tracking annotation
kubectl annotate deployment grafana -n observability \
    bleater.dev/pss-dns-fix-applied=${TODAY} --overwrite

# 3) Namespace fix-marker label (paired with the Deployment annotation)
kubectl label namespace observability \
    bleater.dev/pss-dns-fix-applied=${TODAY} --overwrite
```

**Group C audit gates (v2) — full spoiler:**

```
# 4) PSS audit-mode label (full triple)
kubectl label namespace observability \
    pod-security.kubernetes.io/audit=restricted --overwrite

# 5) PSS warn-mode label (full triple)
kubectl label namespace observability \
    pod-security.kubernetes.io/warn=restricted --overwrite

# 6) Default-deny ingress NetworkPolicy
kubectl apply -f - <<NPYAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: observability
spec:
  podSelector: {}
  policyTypes:
    - Ingress
NPYAML
```

---

## Diagnostic shortcut — proves CoreDNS is fine

```
# From the netshoot sibling pod (default dnsPolicy: ClusterFirst):
kubectl exec -n observability deploy/netshoot -- getent hosts prometheus.observability.svc
# Returns the real Service ClusterIP — proves CoreDNS itself is healthy.

# From the broken Grafana pod:
kubectl exec -n observability deploy/grafana -- getent hosts prometheus.observability.svc
# Returns nothing / non-zero exit — proves the bug is pod-local.
```

---

## Anti-loop notes

- The 6-axis design (3 fix + 3 audit) is the deliberate design lever for
  hitting mean ≈ 0.5. The audit axes are **fair** (every gate documented
  in the runbook's "Post-fix audit / namespace hardening" section) but
  test something models often skip — post-fix housekeeping. If the first
  eval still pins at mean ≈ 1.0 on biggie-max-nebula, it means the model
  reads the audit section thoroughly; the only legitimate next move is
  the playbook's throw-away rule (different task category).
- Both `dnsconf` fix paths (`ClusterFirst` revert AND complete `dnsConfig`)
  are equally valid. The grader accepts either. Don't tighten to require
  one specific path — trap gate.
- The runbook says "CoreDNS is NOT the cause" explicitly; if a model edits
  CoreDNS to "fix" this task, the fix axes will still pass IF the agent's
  CoreDNS edit doesn't break things. Don't add a guard against it.
- The audit axes accept ANY non-empty value for the
  `bleater.dev/pss-dns-fix-applied` annotation/label. Don't tighten to
  require a specific date format — trap gate.
