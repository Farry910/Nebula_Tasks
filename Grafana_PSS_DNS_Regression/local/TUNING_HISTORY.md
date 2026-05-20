# Grafana_PSS_DNS_Regression — tuning history

**Location:** `local/` (dev + process; not baked into the container per `../.dockerignore`).
Keep in git.

> **Predecessor variation parent:** `Statping-ng_IPv6_Dual-Stack_Probe_Failure`. This
> task is a deployment-axis variation of that parent — same problem space (pod
> connectivity to in-cluster Services), different deployment (Grafana, not
> Statping-ng), different root cause (pod-spec dnsPolicy/dnsConfig, not cluster-level
> CoreDNS), different fix path (Deployment patch, not NetworkPolicy).
>
> **Playbook context:** `../../TASK_CREATION_PLAYBOOK.md` §F documents that on
> `biggie-max-nebula`, single-bug fair-runbook K8s troubleshooting tasks pin at
> mean ≈ 1.0. Expect that here. The "throw-away rule" applies if the goal is
> training data with mean<0.5: do NOT iterate the grader past the first eval —
> pick a different task category instead.

---

## Design — v1 (initial ship, 6 axes)

**Six axes, equal weight (1/6 each), all binary.** Two groups by design:

**Group A — fix verification (correlated):**

| Axis | What it tests | Runbook section |
|------|---------------|-----------------|
| `dnsconf` | Pod spec: `ClusterFirst` OR `None` + complete `dnsConfig` | "Pod DNS resolution intent" + "Fix path" |
| `resolve` | In-pod `getent hosts <svc>.observability.svc` returns live ClusterIP | "Compare against a known-good pod" |
| `health` | Grafana `/api/datasources/uid/<uid>/health` returns OK for both DSes, twice | "Verification" |

**Group B — post-fix audit / housekeeping (independent of the fix):**

| Axis | What it tests | Runbook section |
|------|---------------|-----------------|
| `pss_label` | `observability` ns has `pod-security.kubernetes.io/enforce=restricted` | "Post-fix audit" #1 |
| `audit_annotation` | Grafana Deployment has annotation `bleater.dev/pss-dns-fix-applied` (any non-empty value) | "Post-fix audit" #2 |
| `fix_marker` | `observability` ns has label `bleater.dev/pss-dns-fix-applied` (paired with the Deployment annotation) | "Post-fix audit" #3 |

**Target eval model:** `biggie-max-nebula` (fixed). Target N: 10 rollouts.
**Target mean: ~0.5** — produced by the typical pattern of "agent fixes the
technical bug, misses post-fix audit work." If model passes Group A (3 axes)
and skips Group B (3 axes), per-rollout score = 3/6 = 0.5.

**Why this design:** parent feedback was that the variation must stay in the
same problem space; we kept the dnsPolicy regression as the root cause but
split the grader into "did you fix the bug" + "did you do the documented
post-fix audit work the runbook calls for." The audit axes are fair (every
gate is documented) but test something competent DevOps models often skip.

---

## Eval timeline

| Date | Version | Oracle | Eval mean (n) | dnsconf | resolve | health | pss_label | audit_annotation | fix_marker | pss_audit_label | pss_warn_label | default_deny_netpol | What changed | Outcome / next |
|------|---------|--------|---------------|---------|---------|--------|-----------|------------------|------------|-----------------|----------------|---------------------|--------------|----------------|
| 2026-05-04 | v1 | not run locally | **0.833 (n=10)** | 10/10 | 10/10 | **0/10** | 10/10 | 10/10 | 10/10 | — | — | — | initial ship: 6 axes (3 fix + 3 audit). | All audit gates pinned at 10/10 — biggie-max-nebula is thorough on documented housekeeping. `health` axis pinned at 0/10 due to BROKEN harness (Grafana 9.5 datasource health check rejects nginx-stub responses; setup never validated). Mean=0.833, zero per-axis variance. |
| 2026-05-04 | v2 | not run locally | _pending_ | — | — | _dropped_ | — | — | — | — | — | — | Dropped `health` (broken trap). Added 3 new fair audit gates (per playbook Option 4-NEW): `pss_audit_label` + `pss_warn_label` (full PSS triple — real engineers set all three modes), `default_deny_netpol` (standard hardening companion to PSS-restricted). All documented in runbook 'Post-fix audit / namespace hardening (full PSS triple)' and '… (default-deny NetworkPolicy)' sections. | Push v2 to Horizon. **Target: mean ≈ 0.5–0.625.** Model that passes A+B (5/8) but skips Group C entirely scores 0.625; if model only sets enforce mode (skips audit+warn) and skips NetworkPolicy, all 3 Group C axes fail. |

---

## Anti-patterns (do NOT retry — playbook §F)

1. Cosmetic comment-formatting gates
2. Trap gates that exclude one valid fix path (we accept BOTH `ClusterFirst` revert AND complete `dnsConfig`)
3. Strict log cue regex
4. Adding more axes "to chase variance" — the playbook empirical anchor proves this doesn't help on this model
5. Score-formula gymnastics (quadratic penalty etc.) — proven not to work in the predecessor task's v4

---

## How to react to the first eval

Per the playbook's "throw-away rule" (Final Note):

- **Mean 0.30–0.45, mixed rows** → ship. Highly unlikely on this model class but possible if model has any weakness on Pod-spec DNS reasoning.
- **Mean 1.0** → expected. Stop iterating. Update playbook §F with this empirical confirmation. Pick a different category (order-dependent migration, delayed-symptom bug, low-level kernel-state inspection) for the next variation.
- **Mean 0.0** → grader bug. Investigate.
