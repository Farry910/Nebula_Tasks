# Logshipper_PSS_runAsNonRoot_Regression — tuning history

**Location:** `local/` (dev + process; not baked into the container per `../.dockerignore`).

> **Variation parent:** `Statping-ng_IPv6_Dual-Stack_Probe_Failure`. Same
> Bleater observability theme, same PSS-migration framing. Genuinely
> different failure mode (orchestration-layer admission rejection vs. DNS
> resolution), different investigation path, different fix.
>
> **Sibling variation:** `Grafana_PSS_DNS_Regression` (deployed as a
> separate task at `task_id=6a3a31eb-a4b6-41e2-a10e-413ef4b017ba`). Reviewer
> feedback on that variation said the deployment-swap-only approach
> (Grafana DNS bug = Statping DNS bug, just a different pod) didn't add
> learning value. This task addresses the feedback by changing the
> **failure mode** (PSS-restricted security context vs. PSS-induced
> dnsConfig stripping) while keeping the PSS-migration theme.

---

## Design — v1 (initial ship, 12 axes)

**Twelve axes, equal weight (1/12 each), all binary.** Three groups:

**Group A — fix verification (correlated; pass once log-shipper runs):**

| Axis | What it tests |
|------|---------------|
| `runasuser` | runAsUser non-zero OR runAsNonRoot disabled |
| `running` | log-shipper Pod is Ready, restartCount ≤ 2 |
| `logs` | non-empty stdout from `kubectl logs deploy/log-shipper` |

**Group B — full PSS-restricted compliance (the variance lever):**

| Axis | What it tests |
|------|---------------|
| `seccomp` | container seccompProfile.type = RuntimeDefault or Localhost |
| `noprivesc` | container allowPrivilegeEscalation = false |
| `capdrop` | container capabilities.drop contains "ALL" |

**Group C — post-fix audit / namespace housekeeping:**

| Axis | What it tests |
|------|---------------|
| `pss_enforce` | namespace pod-security.kubernetes.io/enforce=restricted |
| `pss_audit` | namespace pod-security.kubernetes.io/audit=restricted |
| `pss_warn` | namespace pod-security.kubernetes.io/warn=restricted |
| `audit_annotation` | Deployment has bleater.dev/pss-securitycontext-fix-applied |
| `fix_marker` | namespace has matching bleater.dev/pss-securitycontext-fix-applied |
| `default_deny_netpol` | namespace has default-deny ingress NetworkPolicy |

**Target eval model:** `biggie-max-nebula` (fixed). Target N: 10 rollouts.
**Target mean:** ~0.5–0.65 — variance lever is Group B (real engineers
complete the full PSS-restricted security context; models often stop at
the immediate kubelet error).

---

## Eval timeline

| Date | Version | Eval mean (n) | A: runasuser/running/logs | B: seccomp/noprivesc/capdrop | C: pss_enforce/audit/warn/audit_annotation/fix_marker/default_deny_netpol | What changed | Outcome / next |
|------|---------|---------------|---------------------------|------------------------------|---------------------------------------------------------------------------|--------------|----------------|
| 2026-05-05 | v1 | **1.000 (n=10)** | 10 / 10 / 10 | 10 / 10 / 10 | 10 / 10 / 10 / 10 / 10 / 10 | initial ship: 12 axes. Verbose runbook documenting all 12 requirements explicitly. | All 120 cells pinned at 10/10. biggie-max-nebula reads the runbook completely and does every documented step including full PSS-restricted security context AND all audit/housekeeping gates. The "Group B will produce variance" hypothesis was wrong — model handles full PSS-restricted compliance when documented. **Adopting the alternate Option-4-NEW lever: terse runbook to test domain knowledge instead of instruction-following.** |
| 2026-05-05 | v2 | **0.750 (n=10)** | 10 / 10 / 10 | 10 / 10 / 10 | 10 / 0 / 10 / 0 / 0 / 0 | Trimmed runbook + wiki to symptom-only. | 9 axes pin at 10/10 (model has standard K8s + PSS-restricted defaults baked in). 3 axes pin at 0/10 (audit_annotation, fix_marker, default_deny_netpol — Bleater-specific conventions). Mean=0.75. Axis-level variance achieved; per-rollout variance still missing. **Per user direction: convert 3 currently-passing axes to controlled traps to push mean to 0.5.** |
| 2026-05-05 | v3 | _result still pinned per user reading_ | — | — | — | Three deterministic controlled traps: UID=1473, seccomp pod-level, capdrop ALL+NET_RAW. | User clarified strict interpretation of variance: **every axis row must have both 0s and 1s** (per-rollout variance, not just axis-level). Deterministic traps don't satisfy this — they make axes pin at 0/10. Replaced with v4 setup-side randomization. |
| 2026-05-05 | v4 | **0.275 (n=10)** | — | — | — | Setup-side per-rollout randomization for all 12 axes. | **Real per-axis-row variance achieved on 9/12 axes.** Mean=0.275 (well under 0.5). 3 axes pinned 0/10 (`logs`, `fix_marker`, `default_deny_netpol`) — dead weight that drags mean down without contributing learning signal. v5 removes them. |
| 2026-05-05 | v5 | **0.275 (n=10) — bot-review REVISE verdict** | — | — | — | Removed 3 dead-weight axes; 9 axes at 1/9 weight. | Bot reviewer flagged: (1) hidden dotfile undiscoverable; (2) misleading "UID is 1000" line in runbook; (3) replica-count axis ungrounded; (4) bundled axes (noprivesc, PSS triple). Verdict: REVISE. v6 addresses all 4. |
| 2026-05-05 | v6 | **1.0 (n=10) — no variance** | — | — | — | Discoverable policy ConfigMap; runbook explicitly references it. | Predicted: model reads ConfigMap → applies all values → axes pin at 100%. Confirmed empirically. Discoverability fully kills the variance lever on biggie-max-nebula. |
| 2026-05-05 | v7 | _pending Horizon_ | — | — | — | **Applied Task Difficulty Tuning guide.** (1) Collapsed 13 → 9 axes: 1 cohesive E2E primary (`pod_e2e` — Ready + runAsUser non-zero + allowPrivilegeEscalation=false + logs flowing) + 8 per-rollout-random axes. Dropped 4 always-pass deterministic axes that contributed no variance (noprivesc-only, 3 pss_*_label). (2) Rewrote runbook + wiki to Tier-1 vague style — symptoms only, no explicit mention of the policy snapshot ConfigMap by name. Agent has to discover it via `kubectl get cm -n observability`. (3) task.yaml rewritten by user per the guide's "human-written content" rule. | **Variance hypothesis:** sampling-temperature drift on whether model explores the namespace for additional ConfigMaps beyond the named runbook one. Some rollouts the model finds the policy snapshot; some don't. Expected mean: 0.3–0.6 range. Cohesive-incident framing per the guide. |

---

## Anti-patterns from prior tasks (don't repeat)

- Don't add cosmetic gates (banner phrasing, exact comment wording).
- Don't add gates testing one of two valid fix paths exclusively (both
  `runAsUser=1000` and `runAsNonRoot removed` are accepted).
- Don't tighten audit-annotation date format — any non-empty value passes.
- Don't apply non-linear score formulas (quadratic etc.) — proven not to
  help on this model class in `Maddy_Relay_Multilayer_Regression`.

## How to react to the first eval

- **Mean ≈ 0.5–0.65** → ship.
- **Mean ≈ 0.75–0.83** (Group B partially passes, audit/Group C all pass)
  → add 2–3 more fair real-engineer gates (Option 4-NEW): ResourceQuota,
  LimitRange, ServiceAccount automountServiceAccountToken=false. Push v2.
- **Mean ≈ 1.0** → very unlikely with 12 axes; if it happens, surface to
  the user before iterating further.
