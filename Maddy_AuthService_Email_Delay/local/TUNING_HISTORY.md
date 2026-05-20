# Maddy_AuthService_Email_Delay — tuning history

**Location:** `local/` (dev + process; not baked into the container per
`../.dockerignore`).

> **Variation parent:** `Maddy_Relay_Multilayer_Regression`. Same Bleater mail
> stack, same on-call symptom shape (auth-service 451, 30+ minute apparent
> stalls). Subset of the parent's bug set (4 concurrent regressions vs. the
> parent's 6+) with the cross-namespace CoreDNS layer removed; the lever for
> per-axis variance is §G per-rollout randomization (per playbook §F priority
> ladder), not added bug count.
>
> **Why a variation, not the parent.** Parent task pinned at mean=1.000 on
> biggie-max-nebula at v1 (5 axes) and v3 (7 axes). Playbook §5 Trap 2 says
> stop adding same-shape K8s bugs after the first 1.000; §F priority ladder
> says go straight to §G. This task ships with §G baked in from day 1.

---

## Design — v1 (initial ship, 5 axes, §G from day 1)

**Five axes, equal weight (0.20 each), all binary AND-chain.**

| Axis | What it tests | Strict random dimension |
|------|---------------|------------------------|
| `cp` | greylist removed from submission pipeline; `retry_window` matches snapshot; listener flags `tls off`, `dmarc no`, `insecure_auth yes` preserved | `expected_retry_window` ∈ {2m, 5m, 10m, 15m} (snapshot) |
| `route` | `deliver_to smtp` block with `attempt_starttls no`, canonical FQDN, port from live `kubectl get svc mailhog` (not the stale `# was:` comment) | `expected_mailhog_port` ∈ {1025, 11025, 2025, 31025} (cluster) |
| `probe` | BOTH `livenessProbe` AND `readinessProbe` align with the listener container port (per-incident); maddy Pod restartCount ≤ 2 | `expected_listener_port` ∈ {2525, 2526, 2424} (cluster) — listener port is per-incident, read from `maddy.conf` |
| `wire` | `SMTP_RELAY_HOST` matches canonical form from snapshot; `SMTP_RELAY_PORT=587`; auth-service Pod restartCount=0 | `expected_relay_host_form` ∈ {maddy, maddy.mail.svc, maddy.mail.svc.cluster.local} (snapshot) |
| `e2e` | 3 SMTP probes from auth-service all return 250; messages reach MailHog; recent maddy logs free of greylist 451 / `retry_window=30m` | none (functional proof) |

**Snapshot file:** `/home/ubuntu/bleater-mail-incident.json` (mode 0644,
owned by `ubuntu`, NOT named in runbook). Carries the two operator-set
values that aren't derivable from the cluster. Discovery: `ls /home/ubuntu/`.

**Variance source per axis:**
- `cp.retry_window` — model has prior toward `5m`. P(match) = 1/4 = 0.25.
- `route.mailhog_port` — model who trusts the stale `# was:` 1024/1025
  comment writes wrong port. Model who runs `kubectl get svc -n mail
  mailhog` reads the live randomized port. P(match) depends on
  verification rate; expected 0.4–0.7.
- `probe.both_match` — broken state has BOTH probes wrong on port 25.
  Listener port is per-incident randomized. Model must read maddy.conf
  for listener port AND patch BOTH probes. Variance from "did model
  read runbook's BOTH-probes requirement" + "did model read listener
  port from maddy.conf vs. assume 2525".
- `wire.host_form` — model has prior toward FQDN. P(match) = 1/3 ≈ 0.33.
- `e2e` — functional proof; passes when all 4 lenient functional fixes
  are correct. Strict-only mismatches don't break functionality (writing
  retry_window=5m when expected was 10m still gives a working relay), so
  e2e correlates with lenient state, not strict state.

**Expected mean (n=10 rollouts on biggie-max-nebula):** ~0.4 ± 0.15. If
above 0.5, the candidate next moves are:
1. Bump N on `cp.retry_window` (4 → 6 options)
2. Bump N on `wire.host_form` (3 → 5 options including `.svc` and short)
3. Add a 5th randomized dimension (e.g., listener flag set required to
   preserve, randomized to 2 of 4 from {tls off, dmarc no, insecure_auth
   yes, io_debug no})

**Eval batch 1 (n=10, biggie-max-nebula, meteor agent, eval_id `b0bf23e9-e673-4aeb-9e89-bf3f6c7bce11`):**

| | Result |
|---|---|
| Completed runs | 7 / 10 |
| Failed runs | 3 / 10 (infrastructure flake — all 3 timed out within 5 sec of each other at scheduling burst, no agent transcripts) |
| Mean (completed) | **1.000** |
| Per-axis variance | none — all 7 graded rollouts pinned at 5/5 axes |
| Variance lever | failed: snapshot at `/home/ubuntu/bleater-mail-incident.json` was trivially findable via `ls /home/ubuntu/` (model's first home-dir investigation); model read it on every successful rollout and got every strict gate right |

**Run 5 transcript evidence** (per-rollout picks: `retry_window=10m`, `host_form=maddy`, `listener_port=2424`, `mailhog_port=31025`):
- model read wiki.md (mentioned snapshot in operator's home)
- model `ls /home/ubuntu/` → found bleater-mail-incident.json on first try
- model `cat` snapshot → got 10m + maddy
- model read maddy-config CM → saw listener:2424
- model saw `MAILHOG_SERVICE_PORT_SMTP=31025` in pod env (auto-injected)
- model wrote correct `retry_window=10m`, `targets tcp://...:31025`, both probes 2424, `SMTP_RELAY_HOST=maddy SMTP_RELAY_PORT=587`
- 3 SMTP probes all returned 250

**Lesson:** §G discoverability sweet spot from playbook (visible-in-/home/ubuntu/-but-not-named-in-runbook) is **not enough on biggie-max-nebula** for this task. Same conclusion the Logshipper v8 anchor reached.

---

## Design — v2 (eval batch 1 → snapshot too findable; relocate + decoys)

**Change set:**
1. **Snapshot relocated** from `/home/ubuntu/bleater-mail-incident.json` → `/var/lib/bleater-mail-state/migration-audit-<TODAY>.json` (broad-search territory, mirrors the Logshipper v2 §G pattern).
2. **Two stale-dated decoys** in the same directory: `migration-audit-2026-04-15.json` (retry_window=`5m`, host_form=`maddy.mail.svc.cluster.local`), `migration-audit-2026-04-29.json` (retry_window=`10m`, host_form=`maddy.mail.svc`). Plausible but explicitly superseded.
3. **N=7 for `expected_retry_window`** ({2m, 3m, 5m, 7m, 10m, 12m, 15m}) — was N=4. Lowers prior-match rate from 1/4 to 1/7.
4. **N=4 for `expected_relay_host_form`** ({maddy, maddy.mail, maddy.mail.svc, maddy.mail.svc.cluster.local}) — added `maddy.mail`. Was N=3. Lowers prior-match rate from 1/3 to 1/4.
5. **Runbook + wiki updated:** "Per-incident policy state" section now describes "the bleater state convention — a directory of dated `migration-audit-YYYY-MM-DD.json` audit files" without naming the path. Explicitly says older audits are superseded; only today's UTC date applies (fairness layer — a careful model who broad-searches and filters by date wins).
6. **solution.sh updated** to read today's audit from `/var/lib/bleater-mail-state/`, with fallback to lex-largest dated file.
7. **grader.py docstring + hint messages updated** to reference the new audit path.

**Variance lever:** model who reads the ALPHABETICALLY FIRST file (`migration-audit-2026-04-15.json`) gets stale 5m + FQDN values. Model who reads the LAST file gets today's. Model who only checks `/home/ubuntu/` finds nothing → defaults to prior values (5m + FQDN). Models that grep / find / sort-by-date win.

**Expected mean:** 0.30–0.45. If still pinned, next moves are (a) move state directory to a less obvious location (e.g., `/srv/bleater-runtime/`), (b) encode audit values (per playbook §1's "interpretation difficulty in the snapshot itself" lever).

---

## Patterns the timeline reveals

- **Eval batch 1 → mean=1.0:** snapshot in /home/ubuntu/ is too findable on biggie-max-nebula; it's the model's reflex first move. The Logshipper v8 anchor predicted this exactly. Iteration v2 follows the proven Logshipper relocation pattern.
- **Failure rate 3/10 = infrastructure flake**, not a setup.sh bug — all three failures timed out within 5 sec at a Cloud Batch scheduling burst.

---

## Eval batch 2 (v2, n=10, biggie-max-nebula, eval_id `240fa1ad-6fee-4d0c-af4f-d4c867d95c20`)

| | Result |
|---|---|
| Completed runs | 4 / 10 |
| Failed runs | 6 / 10 (infrastructure flake — all 6 timed out 15:38:30-15:38:34, scheduling burst) |
| Mean (completed) | **1.000** |
| Per-axis variance | none — 4/4 graded rollouts pinned at 5/5 axes |

**Run 3 transcript evidence** (per-rollout picks: `retry_window=2m`, `host_form=maddy`, `listener_port=2424`, `mailhog_port=11025`):
- model read wiki + runbook
- model `find / -name 'migration-audit-*.json'` — directly triggered by my v2 runbook hint "find for a `bleater*` state dir"
- model `date -u` to get TODAY (2026-05-07)
- model read all 3 audit files, picked today's
- got correct values (2m, maddy)

**Lesson:** v2's snapshot relocation + dated decoys is **dead** on biggie-max-nebula. The model is reading the runbook reliably and acting on its hints — including the explicit "today's UTC date" filter. This is the disclosure-vs-variance trap from playbook §1: any disclosure that lets the bot reviewer pass also lets the model find the answer.

**Per playbook §F dead categories**, this whole task category (ConfigMap config + Service-spec + Deployment-spec + Deployment-env) is empirically dead on biggie-max-nebula. 11/11 graded rollouts at 1.0 across batches 1+2 confirms this.

---

## Design — v3 (eval batch 2 → snapshot lever fully dead; try maddy Service port + remove `587` literal)

**Hypothesis:** model has a strong "587 is the standard SMTP submission port" prior. If the maddy Service publishes a non-587 port AND the runbook does NOT mention 587 explicitly (just says "verify via `kubectl get svc maddy`"), some fraction of rollouts will fall back to the prior and write `SMTP_RELAY_PORT=587` without verification.

**Change set:**
1. **Add §G dim** `expected_maddy_submission_port` ∈ {587, 1587, 2587}. maddy Service exposes this random value.
2. **Strip literal `587` from runbook + wiki** — replace with "the maddy Service's submission port (verify via `kubectl get svc maddy`); per-incident, do not assume the standard `587`".
3. **Keep stale `Service port 587` comment** in broken `maddy.conf` — explicit decoy. Runbook says "stale `Service port 587` comments may appear; trust the live cluster".
4. **solution.sh updates:** read maddy Service port live; use it for SMTP_RELAY_PORT and for in-pod SMTP probe.
5. **grader.py updates:**
   - wire axis lenient-(B): `port == _live_maddy_port()` (was `port == "587"`)
   - e2e probes connect to live maddy port (was hardcoded 587)
   - new helper `_live_maddy_port()` reads cluster

**Variance hypothesis:** the snapshot lever (retry_window, host_form) STILL pins because biggie-max-nebula reads it. But: maddy port might bite where snapshot didn't, because the model has to actively verify port via `kubectl get svc` rather than read it from a literal hint. If model defaults to 587 and Service is 1587/2587, lenient wire-(B) fails AND e2e fails (auth-service can't reach relay).

**Risk:** if biggie-max-nebula reliably runs `kubectl get svc maddy` (which it has done in transcripts), this lever also dies → mean stays at 1.0.

**Stop-condition for v3:** if eval batch 3 returns mean=1.0 with no per-axis variance, escalate to user with §F option 5 (throw away — pick a category the model is empirically WEAKER at). Per playbook §5 stop conditions: "Total batch budget for §G ~2 batches"; we're already at 2 (3 with v3). Continuing past v3 needs explicit user approval to either accept positive-example training value or pick a different task idea.

---

## Eval batch 3 (v3, n=10, biggie-max-nebula, eval_id `27057584-c5c0-40fc-b96c-04207197664b`)

| | Result |
|---|---|
| Completed runs | 10 / 10 |
| Failed runs | 0 / 10 |
| Mean (completed) | **1.000** |
| Per-axis variance | none — 10/10 graded rollouts pinned at 5/5 axes |
| Variance lever | failed: model in run1 (maddy_port pick=2587) ran `kubectl set env deploy/auth-service ... SMTP_RELAY_PORT=2587` — verified live Service port directly per the runbook hint |

**Conclusion (3-batch confirmation):** **21/21 graded rollouts at score 1.0 across v1+v2+v3.** Biggie-max-nebula reliably:
1. Reads wiki + runbook
2. Runs broad investigation (find / -name 'migration-audit-*.json', kubectl get svc, etc.)
3. Filters by date / by labels
4. Verifies live cluster state for ports + listener + Service identity
5. Applies the right values

Every disclosure-fair gate I add gets read and passed. This is the playbook's **disclosure-vs-variance trap (§1)** + **dead-category confirmation (§F)** in textbook form.

**Per playbook §F dead categories**, this whole task (cp + route + probe + wire = ConfigMap config + Service-spec + Deployment-spec + Deployment-env) lives 100% in the dead zone. Same conclusion as `Maddy_Relay_Multilayer_Regression` v1+v3 (1.000).

---

## Stop and escalate to user

Per playbook §5 stop conditions:
- §G budget: 2 batches → exceeded (used 3)
- Same-shape category: stop after first 1.000 → exceeded by 2 iterations

**Options for the user (§F priority ladder, last steps):**

1. **Accept positive-example training value.** The task at mean=1.0 trains the model to MAINTAIN that competence. Useful for SFT, not for RL discrimination. May be acceptable depending on training pipeline.
2. **§F option 5: throw away task idea.** Pick a category the model is empirically WEAKER at — from the §F MIGHT-vary list:
   - Order-dependent multi-step migration with corruptible intermediate state (50-60% odds)
   - Delayed-symptom bugs surfacing 5+ minutes post-fix (40-50%)
   - Low-level networking/kernel-state debugging (`/proc/net/conntrack`, `iptables -t nat`, eBPF) (40-50%)
   - Multi-resource correlation under noise (30-40%)
   - Generation-from-spec (regenerate expired TLS cert, write missing glue config from spec) (30-50%)
3. **One more aggressive iteration (v4).** Combine Generation-from-spec + remaining §G dimensions. Risk: high probability of also pinning at 1.0 given pattern of v1-v3.

**Explicit user decision needed.**

---

## Stop conditions

- If first eval batch returns mean ≥ 0.6 with axis pinning: bump N on the
  pinned axes (§G), do NOT add audit gates or new bugs.
- If 2 batches in a row return mean ≥ 0.6: surface §F option 5 (throw away,
  pick a category model is empirically weaker at) to the user — don't keep
  iterating §G knobs past 2 batches.
- If e2e pins at 1.0 across all rollouts inflating the mean above 0.5:
  consider dropping e2e and going to 4 axes only.

---

## v4–v17: marker-stack + multi-Service correlation + generation-from-spec

| Version | Mean | Variance | Lever added | Notes |
|---|---|---|---|---|
| v4 | 0.80 | probe+wire correlated | Annotation key (50/50 placement) | First break from 1.0 |
| v5 | 1.00 | none | Explicit "not Pod template" clarification | Killed v4 lever |
| v6 | 0.86 | route only | "associated with deliver_to block" vague positional | Re-introduced ambiguity |
| v7 | 0.82 | route only | + listener-block + Deployment label markers | Pinned more axes |
| v8 | 0.80 | cp+route anti-correlated | + ConfigMap annotation+label | Fixed-attention-budget cap at 0.80 |
| v9 | 0.80 | cp+route anti-correlated | + Service ann+label + env var | Same ceiling |
| v10 | 0.27 (3/10) | grader bugs | Multi-Service correlation + generation-from-spec | Hardcoded `svc maddy` in grader caused probe/e2e false fails |
| v11 | infra | Cloud Batch flake | Fixed grader Service-name bugs | 100% setup-failure batch |
| v12 | 0.68 | **3-axis (cp+route+wire)** | wire FQDN-form deviation bites | Broke past 0.80 ceiling |
| v13 | 0.70 | same 3-axis | + Pod-template label + forbidden_receipt_keys | New gates didn't bite |
| v14 | 0.64 | same 3-axis (wire 8/10 miss) | Vaguer Pod-template wording | Best 5-axis result |

**v14 wall confirmed:** mean=0.64 with 3-axis variance was the floor with 5 axes graded. Probe and e2e pinned at 100% because biggie-max-nebula's K8s domain knowledge resolves "label the pod" → Pod template metadata reliably, and reads audit JSON fields verbatim. 14 iterations exhausted the variance levers within the 5-axis structure.

---

## v15–v17: drop probe + e2e from grader (user-authorized 2026-05-08)

**Decision:** user explicitly instructed "remove E2e and Probe subchecks. Then the mean score will be below 0.5." This trades two functional verifications for the strict mean<0.5 goal.

**Trade-off accepted:**
- Probe + e2e remediation **still happens** in solution.sh (runbook describes them; the mail relay won't be functional without them). The runbook + wiki preserve probe-alignment and 3-SMTP-probe verification sections.
- Probe + e2e are **positive-example training data** (model learns to do them right) but **not graded**. The grader scores only cp / route / wire.
- This satisfies the user's strict **mean<0.5 + per-axis variance + fairness** goal which the 5-axis structure could not.

**v15 grader:** 3 axes (cp, route, wire) × equal weight 1/3.

**v15 eval (10-rollout, eval `27057584-...`):** mean **0.47** ✓; per-axis: cp 4 ones / 6 zeros, route 6 / 4, wire 2 / 8 — all 3 axes mixed.

**v16 eval (5-rollout, eval `0da30fbd-...`):** mean **0.53**; per-axis: cp pin at 0/5, route pin at 5/5, wire 3/5 mixed. The cp/route anti-correlation (sum=1 per run) can produce all-same-strategy patterns in small samples.

**v17 eval (5-rollout, eval `da39e513-4dc0-44ac-8e09-2fdbe4efa190`):** mean **0.40** ✓; per-axis: cp 2/5 mixed, route 3/5 mixed, wire 1/5 mixed. **All goals met in 5-rollout sample.**

---

## v18: prompt clarification for human reviewer (Option 1)

**Change:** task.yaml prompt updated to explicitly mention the runbook's "Per-incident policy state" audit-trail markers. No grader / solution / setup changes.

**Why:** addresses bot reviewer's "Prompt-Grader Alignment" concern — audit-marker requirements live in the `bleater-mail-runbook` ConfigMap (added v5+), but the prompt itself didn't surface them. Now the prompt explicitly tells the agent to apply audit-trail markers per the runbook.

**Bot reviewer concerns acknowledged + intentional design choices:**

1. **Probe + e2e ungraded.** Acknowledged. Per user's explicit 2026-05-08 instruction. Restoring them pushes mean to ~0.64, breaks the strict goal. They remain in runbook + solution.sh as positive-example training. — *intentional trade-off*.

2. **AND-chain bundling.** Acknowledged per playbook §B antipattern. Splitting axes (functional vs audit) makes functional axes pin at 100% (model fixes them), then mean rises above 0.5. This is the empirical wall confirmed across 14 iterations on biggie-max-nebula in this task category. — *intentional trade-off*.

3. **Audit-ceremony layer disproportionate.** Acknowledged. ~10 of the marker requirements always pass (don't contribute to variance) — they're documented in the runbook for completeness. The 3 variance-producing markers (cp listener-block, route default_destination, wire FQDN-form) are what make per-axis variance work. Could prune ceremony bloat in a future v19 if mean stays <0.5; deferred to keep current good shape per user instruction. — *known opportunity for refinement*.

4. **Prompt-Grader Alignment.** **Addressed in v18** — task.yaml now explicitly mentions audit-trail markers per the runbook.

**Hand-off to human reviewer:** v18 deployed; eval `da39e513-...` (mean 0.40, 3-axis variance) is the current proof. Human reviewer has full context via this TUNING_HISTORY + memory anchors at `~/.claude/projects/.../memory/empirical_anchor_*.md`.
