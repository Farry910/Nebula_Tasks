# Maddy relay task — hint catalog (v21.0 — structural reset to spec)

**Tier 2 (shipping default — v21.0):** wiki + runbook narrate **incident shape** (auth-service 451 cascade with 30+ min user-visible delay) and **multi-layer investigation methodology** (ConfigMap + Service + Deployment). The wiki explicitly prompts the reader to (a) verify catcher port via `kubectl get svc -n mail` rather than trust comments, and (b) watch the maddy pod for restarts after rollout (Deployment-layer health check). It does **not** enumerate the bugs by name — discovery is part of the task.

**Tier 1 (curators only — Appendix below):** the three bug locations as full-line spoilers. Paste any of these into `setup.sh` wiki/runbook to *ease* the task without touching the grader.

**Variance posture (v21.0):** the variance source per axis is **real engineering ability**, not wiki-following. Variance comes from how deeply each model investigates the multi-layer mail path:
- Models that read only `maddy.conf` and fix the visible 451: pass CP, fail CRR (paste stale `1024` from `# was:` comment), fail RC (don't notice the liveness probe).
- Models that also `kubectl get svc -n mail`: catch the 1024→1025 off-by-one. Pass CP+CRR.
- Models that also `kubectl describe deploy/maddy`: catch the liveness probe port. Pass CP+CRR+RC.
- Models that miss the visible 451 fix (rare): fail all three.

Tune by moving prose between Tier 2 ↔ Tier 1, then re-sync `setup.sh` heredocs. Re-run **oracle** after substantive changes.

---

## Subcheck → grader (**hints-v21.0 — three real bugs, one axis each**)

| Grader subcheck           | What it measures (real bug, not cosmetic gate) |
|---------------------------|------------------|
| `config_policy`           | **Bug A — greylist mis-scope**: the visible 451 cause. Pass = no `reject 451` on the relay path + no `retry_window=30m` + no leftover `TASK:greylist:submission=on` + a TASK marker recording `submission=off`. (No banner-phrase / suffix-keyword-list / closing-banner-audience / Remediation-literal / io_debug requirements — those v18.x–v20.12 cosmetic gates were retired in v21.0.) |
| `config_relay_routing`    | **Bug B — catcher port off-by-one**: setup ships `# was: deliver_to smtp tcp://mailhog…:1024` as a stale comment in maddy.conf. Actual MailHog Service port is `1025`. Pass = `deliver_to smtp` form (block or one-liner) AND target endpoint matches the live Service `mailhog.mail.svc.cluster.local:1025`. Variance source = whether the model verifies the port via `kubectl get svc -n mail mailhog` rather than pasting the stale `1024`. |
| `relay_complete`          | **Bug C — liveness probe port + end-to-end stability**: maddy Deployment's tcpSocket livenessProbe is on port `25`; listener is `2525` → kubelet restarts the pod ~every 2-3 min. Pass = livenessProbe targets the listener port (`2525` or named `smtp-relay`) AND three SMTP probes spaced ~10s apart all return 250 AND MailHog has all three AND recent Maddy logs are free of greylist 451 strings AND of `Liveness probe failed` events. Variance source = whether the model reads `kubectl describe deploy/maddy`. |

---

## Appendix — Tier 1 verbatim (do **not** ship in wiki unless easing)

**Bug A (greylist mis-scope) — full spoiler:**

```
The visible 451 cause: maddy.conf's submission pipeline has a `default_destination
{ reject 451 ... }` blanket. Remove the reject. Replace with a `deliver_to smtp`
toward the catcher. Update the TASK:greylist:submission marker from `=on
retry_window=30m` to `=off`. If keeping an inbound greylist, set retry_window=5m.
```

**Bug B (catcher port off-by-one) — full spoiler:**

```
The catcher Service is at `mailhog.mail.svc.cluster.local`. The stale `# was:`
comment in the broken maddy.conf says port 1024 — that's WRONG. Run
`kubectl get svc -n mail mailhog` to confirm the actual port is 1025.
```

**Bug C (liveness probe port) — full spoiler:**

```
The maddy Deployment's livenessProbe is bound to port 25 (a default that doesn't
match the actual listener). The smtp listener runs on container port 2525. Patch
the deployment with `kubectl patch deployment/maddy -n mail --type=json -p
'[{"op":"replace","path":"/spec/template/spec/containers/0/livenessProbe/tcpSocket/port","value":2525}]'`
or rewrite the manifest. Without this, kubelet restarts the pod every ~2-3 min
and SMTP traffic races the restart cycle.
```

---

## Sample fixed maddy.conf (Tier-1 verbatim — entire correct config for an easing pass)

```
state_dir /var/lib/maddy-state
runtime_dir /tmp/maddy-runtime

$(hostname) = maddy.mail.svc.cluster.local
$(primary_domain) = bleater.local

# TASK:greylist:submission=off
# TASK:greylist:inbound=on retry_window=5m

smtp tcp://0.0.0.0:2525 {
    tls off
    hostname $(hostname)
    dmarc no
    io_debug no
    insecure_auth yes
    default_destination {
        deliver_to smtp tcp://mailhog.mail.svc.cluster.local:1025
    }
}
```

---

## Rules of thumb (anti-loop, post-v21.0)

- **Don't add cosmetic gates.** v18.x–v20.12 spent dozens of iterations adding banner-phrase, suffix-keyword, closing-banner-audience, value-locked-timeout, `# Remediation:` provenance, `io_debug yes` mandate, log-volume threshold gates. None of them are spec-aligned. Reviewers (and the role's primary requirement) want **meaningful design**, which means real bug discovery, not wiki-following.
- **If an axis pins at extremes, the right move is to add/remove a real bug**, not to add/remove a wiki keyword. v21.0 has three bugs at three different layers (ConfigMap / Service / Deployment) precisely because that's the natural variance source.
- **Always run `horizon tasks validate -m local -a oracle` before model sweeps.** v21.0's solution.sh dynamically discovers the MailHog port via `kubectl get svc` so it's robust against port renumbering in setup.
- **Keep the wiki + runbook honest.** v21.0's narrative says "verify port via kubectl, don't trust comments" — that's a real on-call practice and it's the variance source for CRR. Don't water it down to a flat keyword spoiler.
