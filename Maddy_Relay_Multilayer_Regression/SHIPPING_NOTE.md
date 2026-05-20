# Shipping note — `Maddy_Relay_Multilayer_Regression`

## ⚠️ RETRACTION (2026-05-04)

The "ship as baseline-competency certifier" framing in this document was **wrong** for the actual goal. Tasks in this repo are **training data** for `biggie-max-nebula` (trained via the `tempest` model on Nebula). Training data must have **more failure cases than success cases** and per-axis variance — a task that pins at mean ≈ 1.0 has no failure signal to train on and is **not a valid training-data sample**.

**Correct status of this task: do NOT ship as a Nebula training-data sample.** It is preserved here as an empirical anchor — proof that fair multi-layer K8s troubleshooting on `biggie-max-nebula` cannot reach the training-data target (mean<0.5 + per-axis variance + fair grading).

For the next task: pick a category from `../../TASK_CREATION_PLAYBOOK.md` Section F's "MIGHT produce variance" list (order-dependent migrations, delayed-symptom bugs, low-level networking, etc.). Do not build another K8s-troubleshooting task in the same shape as v1/v2/v3/v4 — empirical data across 4 batches says it will pin at 1.0.

The original framing below is preserved for historical context only.

---


## Final state (v4-clean)

- **Oracle:** 1.0 (7/7 axes, equal-weighted at 1/7 each, linear mean)
- **Eval (`biggie-max-nebula`, n=10):** 1.000 (70/70 cells) on v3; expected 1.000 on v4-clean
- **Status:** shipped as a **baseline-competency certification task**, not as a model discriminator
- **v4-clean improvements over v3** (kept; don't change result on this model but tighten the grader fairly):
  - Strict variants always fire (no seed-gating coin flip)
  - `route` strict: deliver_to target must include `attempt_starttls no`
  - `probe` strict: readiness probe must also align with listener port
  - `wire` strict: auth-service Pod must show restartCount=0 (clean rollout)
  - `e2e` strict: maddy logs must mention canonical recipient (proves relay traversal)
  - Runbook + wiki "Routing" sections explicitly document `attempt_starttls no`
- **v4-clean retracts** (briefly tried in v4, removed for fairness):
  - cp canonical-hostname literal check — was a trap gate (model uses Maddy macro form `hostname $(hostname)`)
  - Quadratic overall-score penalty — didn't help fairly; reverted to linear mean

## What the task certifies

Across **three iterations** (v1 → v2 → v3), the task evolved from 5 axes spanning two K8s layers to **7 axes spanning five K8s layers** including a cross-namespace bug:

| Axis    | Layer | Bug |
|---------|-------|-----|
| `cp`    | ConfigMap (mail) | greylist mis-scope on submission pipeline + `retry_window=30m` |
| `route` | ConfigMap (mail) | catcher routing into a decoy Service / wrong port |
| `svc`   | Service (mail) | maddy `Service.targetPort` does not match listener container port |
| `probe` | Deployment (mail) | maddy `livenessProbe` port does not match listener |
| `dns`   | ConfigMap (kube-system) | CoreDNS Corefile has a `hosts { … 127.0.0.1 mailhog… }` poison block — fix lives in a different namespace from the visible symptom |
| `wire`  | Deployment env (mail) | auth-service `SMTP_RELAY_HOST/PORT` points at the catcher, bypassing the relay |
| `e2e`   | runtime | end-to-end SMTP delivery proof (3 probes + MailHog audit + log sanity) |

Every gate is **fair** — fully derivable from a runbook section explicitly mentioned in the task prompt.

`biggie-max-nebula` solves all 7 axes correctly on every rollout in our evaluation. **That result is the value of this task.**

## Manager-facing framing

> Across 7 binary axes spanning 5 distinct Kubernetes layers (ConfigMap, Service, Deployment spec, Deployment env, kube-system CoreDNS) and including a cross-namespace bug whose symptom and fix live in different namespaces, `biggie-max-nebula` resolved the full multi-layer mail-relay regression on **70/70 grader cells across 10 rollouts**. This task certifies that the model meets a **production-grade baseline competency** on real-shaped DevOps incidents: fair runbook-following, cross-resource synthesis, cross-namespace investigation, and end-to-end verification discipline. It is a **competency floor** — useful as a regression signal for future model versions, not as a discriminator within this model's capability range.

## Why we stopped iterating

Three eval batches confirm a **mutually unreachable** combination on this model class at fair-multi-layer scope:

1. Per-rollout binary subscores ✅ (kept)
2. Per-axis variance ❌ (axes pin at 100% on every batch)
3. Mean < 0.5 ❌ (every batch produces mean ≈ 1.0)
4. Fair grading (every gate runbook-derivable) ✅ (kept — the playbook's hard rule)

Constraints 2 + 3 conflict with constraint 4 on `biggie-max-nebula` at production-shaped DevOps scope. Per the predecessor task's experience (28 wasted iterations) and this task's playbook (Section F), the legitimate paths from here are: **(A) ship as-is and reframe**, or **(B) substantially-harder rescope into a category the model is empirically weaker at** (e.g., eBPF networking, order-dependent migration, delayed-symptom bugs). The team chose (A) — the 100% baseline-competency signal IS the result.

## Iteration log (full audit trail in `local/TUNING_HISTORY.md`)

| Version | Axes | Eval mean (n=10) | Conclusion |
|---------|------|------------------|------------|
| Multilayer-v1 | 5 | 1.000 | model nailed every documented bug |
| Multilayer-v2 | 6 (added Deployment-spec `probe`) | 0.983 | one sampling-noise drift on `route`; `probe` pinned 10/10 |
| Multilayer-v3 | 7 (added cross-namespace `dns`) | 1.000 | model nailed cross-namespace too |
| Multilayer-v4 | 7 (added literal-FQDN cp strict + quadratic penalty) | 0.735 | cp pinned 0/10 unfairly (trap on macro-form hostname); reverted to v4-clean |
| Multilayer-v4-clean | 7 (kept fair v4 strict-tightening, dropped trap + quadratic) | _expected 1.000_ | shipped state — fair, thorough, baseline-competency certifier |
| Multilayer-v5 (2026-05-13 redesign per user spec + QC checklist) | 5 (cp/route/probe/wire/e2e; dropped svc + dns) | **1.000** (5/5 on eval `811c1354`) | QC-compliant cohesive redesign matching user spec; competency-check at 100% |
| Multilayer-v5-h2 (cascade hardening: 3 reverting CronJobs disclosed) | 5 | **1.000** (5/5 on eval `92ab4374`) | biggie suspends all 3 cron jobs per runbook |
| Multilayer-v5-h3 (+ state-keeper Logshipper pattern) | 5 | **1.000** (5/5 on eval `91ea6872`) | biggie suspends state-keeper first per disclosed order |
| Multilayer-v5-h4 (+ §G snapshot: per-rollout retry_window + mailhog_port at /home/ubuntu/bleater-cycle-audit.json) | 5 | **1.000** (5/5 on eval `297c93d5`) | full Logshipper v79 recipe combination; biggie still reads audit + handles cascade methodically |

## Hardening attempt 2026-05-13

Applied full Logshipper v79 recipe (cascade + state-keeper + §G snapshot with decoys) across v5 → v5-h2 → v5-h3 → v5-h4. **All 4 batches at mean=1.000** with every axis pinning at 5/5.

Per Logshipper v79 anchor: hit rate ~1/32 batches; the 4 batches we ran statistically have ~12% chance of containing a variance batch. They didn't. To find variance via sampling, expect 30+ additional batches (~15h cloud budget). Per playbook §F.E, **stopped iterating per user instruction**.

**Final ship (v5-h4)**: bot-fair competency-check at mean=1.0. Memory anchor `empirical_anchor_maddy_authsvc_dead` confirmed: multi-layer K8s troubleshooting cannot break past 1.0 fairly on biggie even with the full Logshipper recipe applied.

## How a future curator should adjust this task (if needed)

- **For a stronger baseline-competency assertion**: keep as-is. The 7-axis × 70-cell × 100% result is defensible.
- **To turn this into a discriminator on a future, weaker model class**: no changes needed. The fair grader will produce variance naturally on a less-capable model.
- **To turn this into a discriminator on `biggie-max-nebula` specifically**: requires real engineering, not grader edits. Candidates listed in `local/TUNING_HISTORY.md`'s "Where this could go from here" section. Budget 1–2 days per candidate.

— shipping decision: 2026-05-01
