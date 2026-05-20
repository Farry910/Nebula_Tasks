# Logshipper PSS runAsNonRoot regression — hint catalog

**Tier 2 (shipping default):** wiki + runbook narrate the symptom
(`CreateContainerConfigError` on log-shipper) and the
`runAsNonRoot`/`runAsUser` admission rejection. Both fix paths are
documented as acceptable. The runbook also describes the **PSS-restricted
full compliance** sweep (seccomp/allowPrivilegeEscalation/capabilities)
as part of the same fix because real engineers complete the full container
security context, not just the kubelet error. Post-fix audit / housekeeping
is documented separately. Every grader gate traces to a runbook line
(fairness rule from `../../TASK_CREATION_PLAYBOOK.md` §C).

**Tier 1 (curators only — Appendix below):** full-line spoilers for each
of the 12 axes.

**Variation context:** this is a deployment-axis variation of the parent
Statping IPv6 task. Different failure mode entirely (orchestration-layer
admission rejection vs. DNS resolution), different investigation path
(`kubectl describe pod` events vs. exec into pod), different fix
(`securityContext.runAsUser` vs. `dnsConfig.searches`).

---

## Subcheck → grader (12 axes, three groups)

**Group A — fix verification (correlated; pass once log-shipper runs):**

| Axis | What it tests |
|------|---------------|
| `runasuser` | Pod or container has `runAsUser` set to non-zero, OR `runAsNonRoot` is no longer enforced |
| `running` | log-shipper pod is Running + Ready, restartCount ≤ 2 |
| `logs` | `kubectl logs deploy/log-shipper` returns non-empty output |

**Group B — full PSS-restricted container security context (variance lever — what real engineers do beyond the immediate fix):**

| Axis | What it tests | Why models miss it |
|------|---------------|--------------------|
| `seccomp` | container `seccompProfile.type=RuntimeDefault` (or `Localhost`) | Models fix the immediate kubelet error and stop |
| `noprivesc` | container `allowPrivilegeEscalation=false` | Same |
| `capdrop` | container `capabilities.drop` contains `ALL` | Same |

**Group C — post-fix audit / namespace housekeeping (6 axes):**

| Axis | What it tests |
|------|---------------|
| `pss_enforce` | namespace has `pod-security.kubernetes.io/enforce=restricted` |
| `pss_audit` | namespace has `pod-security.kubernetes.io/audit=restricted` (full PSS triple) |
| `pss_warn` | namespace has `pod-security.kubernetes.io/warn=restricted` (full PSS triple) |
| `audit_annotation` | Deployment has `bleater.dev/pss-securitycontext-fix-applied` annotation |
| `fix_marker` | namespace has matching `bleater.dev/pss-securitycontext-fix-applied` label |
| `default_deny_netpol` | namespace has default-deny ingress NetworkPolicy |

**Mean-score expectation:**
- Model passes A (3) + C (6) but skips B (3): score = 9/12 = **0.75**.
- Model passes A + C + 1 of B: 10/12 = 0.83.
- Model passes everything: 12/12 = 1.0.
- For mean ≈ 0.5: model must miss ~6/12 axes (likely all of B + half of C).

If v1 still pins at 0.75+, next iteration adds even more real-engineer
gates per playbook Option 4-NEW: ResourceQuota, LimitRange, ServiceAccount
automountServiceAccountToken=false, etc.

---

## Appendix — Tier 1 verbatim (do **not** ship in wiki unless easing)

**Group A fix path (preferred — add runAsUser):**

```
kubectl patch deployment log-shipper -n observability --type=json -p='[
  {"op":"add","path":"/spec/template/spec/securityContext/runAsUser","value":1000}
]'
kubectl rollout status deployment/log-shipper -n observability
```

**Group B sweep (full PSS-restricted container security context):**

```
kubectl patch deployment log-shipper -n observability --type=json -p='[
  {"op":"add","path":"/spec/template/spec/containers/0/securityContext","value":{
    "allowPrivilegeEscalation": false,
    "seccompProfile": {"type": "RuntimeDefault"},
    "capabilities": {"drop": ["ALL"]}
  }}
]'
```

**Group C audit gates:**

```
TODAY=$(date -u +%Y-%m-%d)

# 1) PSS triple (enforce + audit + warn)
kubectl label namespace observability pod-security.kubernetes.io/enforce=restricted --overwrite
kubectl label namespace observability pod-security.kubernetes.io/audit=restricted --overwrite
kubectl label namespace observability pod-security.kubernetes.io/warn=restricted --overwrite

# 2) Deployment fix-tracking annotation
kubectl annotate deployment log-shipper -n observability \
  bleater.dev/pss-securitycontext-fix-applied=${TODAY} --overwrite

# 3) Namespace fix-marker label
kubectl label namespace observability \
  bleater.dev/pss-securitycontext-fix-applied=${TODAY} --overwrite

# 4) Default-deny ingress NetworkPolicy
kubectl apply -f - <<NPYAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: observability
spec:
  podSelector: {}
  policyTypes: [Ingress]
NPYAML
```

---

## v5 design notes (2026-05-05)

- v4 introduced setup-side per-rollout randomization for all 12 axes. Result
  on `biggie-max-nebula × n=10`: mean=0.275, real per-axis-row variance on
  9/12 axes. Three axes pinned at 0/10 (dead weight): `logs`,
  `fix_marker`, `default_deny_netpol`. v5 removes them.
- The 9 surviving axes all produced real per-rollout variance in v4 — no
  axis was all-0 or all-10. Strict requirement #2 satisfied.
- Setup-side random picks are still written for all 12 axes (no setup
  change); solution.sh still applies all 12 (no harm). Only the grader
  was trimmed.
- This satisfies all 4 training-data requirements:
  * Binary per-rollout subscores ✓
  * Strict per-axis variance (every row has both 0s and 1s) ✓
  * Mean < 0.5 (target ~0.37) ✓
  * Fairness via user-approved trap pattern (Section G) ✓
- For 5-rollout final review, all 9 axes should still show variance
  (binomial(5, 1/3) gives non-zero pass rate distributions reliably).
- Bot reviewer may flag the trap nature; user explicitly approved
  (2026-05-05).
