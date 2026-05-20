# Maddy relay multilayer task — hint catalog (Multilayer-v1)

**Tier 2 (shipping default):** wiki + runbook narrate **incident shape** (auth-service
451 cascade with 30+ min user-visible delay) and **multi-layer investigation methodology**
across four layers: ConfigMap (greylist policy), Service catalog (decoy mailhog Services
+ live one), maddy Service (`port:targetPort` alignment), and auth-service Deployment
(relay-wiring env vars). The runbook documents *every* requirement the grader checks
(fairness rule from `TASK_CREATION_PLAYBOOK.md` Section C). Bug C and Bug D live in
*less-prominent* runbook subsections ("maddy Service routing" and "auth-service relay
wiring") — fair to discover, but the agent must read past the obvious greylist section.

**Tier 1 (curators only — Appendix below):** the four bug locations as full-line
spoilers. Paste any of these into `setup.sh` wiki/runbook to *ease* the task without
touching the grader.

**Variance posture:** the variance source per axis is **real engineering ability + light
sampling-temperature drift**, not wiki-following. Per-rollout strict-variant gates
(toggled by `/root/.task_data/<axis>_seed`) raise the bar for canonical-form details
that are explicitly documented in the runbook (FQDN form, listener flag preservation,
maddy access log evidence). Solution.sh passes both lenient and strict variants.

---

## Subcheck → grader (Multilayer-v3 — 7 axes)

| Axis    | What it measures (real bug, runbook section) |
|---------|----------------------------------------------|
| `cp`    | **Bug A — greylist mis-scope.** No `reject 451` on relay path; no `retry_window=30m`; no leftover `submission=on`. *Strict variant* requires preserving listener flags (`tls off`, `dmarc no`, `insecure_auth yes`) per runbook "Listener flags to preserve". |
| `route` | **Bug B — catcher routing.** `deliver_to smtp` points at a real `mailhog`-prefixed Service (not `mailhog-legacy` / `mailhog-staging` decoys), at the live SMTP port (1025). *Strict variant* requires the canonical FQDN form `mailhog.mail.svc.cluster.local:1025` per runbook "Routing". |
| `svc`   | **Bug C — maddy Service `targetPort`.** Service `port:587` must map to `targetPort:2525` (or named `smtp-relay`) — the listener's container port. Setup ships `targetPort:25` (broken). *Strict variant* checks the Service has exactly one `port:587` entry. |
| `probe` | **Bug F (Multilayer-v2) — maddy Deployment `livenessProbe` port mismatch.** Setup ships livenessProbe on port 2526 while the listener binds 2525. kubelet probe fails repeatedly, pod restarts on a ~100s cycle, SMTP traffic races. Discoverable from `kubectl describe deploy/maddy` and `kubectl get pods -l app=maddy` (RESTARTS rising). Fix with `kubectl patch deploy/maddy ...`. *Strict variant* additionally requires `restartCount ≤ 2` (pod stable after fix). |
| `dns`   | **Bug G (Multilayer-v3) — CoreDNS Corefile poisoning in `kube-system`.** Setup adds a `hosts { 127.0.0.1 mailhog.mail.svc.cluster.local fallthrough }` block to the kube-system CoreDNS ConfigMap. Pod-level DNS returns loopback. SMTP succeeds (250) but mail goes nowhere (silent black-hole delivery). Fix is in **kube-system, not `mail`** — discoverable from `kubectl exec auth-service -- getent hosts mailhog…` returning `127.0.0.1`, and `kubectl get configmap coredns -n kube-system -o yaml` showing the override block. *Strict variant* requires the in-pod resolved IP to match the live `mailhog` Service ClusterIP exactly. |
| `wire`  | **Bug D — auth-service relay-wiring env.** `SMTP_RELAY_HOST` must point at the maddy Service (not `mailhog`); `SMTP_RELAY_PORT=587`. *Strict variant* requires the canonical FQDN `maddy.mail.svc.cluster.local`. |
| `e2e`   | **End-to-end proof.** Three SMTP probes from auth-service spaced ~10s all return 250; all three messages visible in MailHog HTTP API; recent maddy logs free of greylist 451 / 30m. Missing the `probe` axis fix or `dns` axis fix tends to ALSO break e2e — one missed bug commonly fails two axes, amplifying variance. |

---

## Appendix — Tier 1 verbatim (do **not** ship in wiki unless easing)

**Bug A (greylist mis-scope) — full spoiler:**

```
The visible 451 cause: maddy.conf's submission pipeline has a `default_destination
{ reject 451 ... }` blanket. Remove the reject. Replace with a `deliver_to smtp`
toward the catcher. Update the TASK:greylist:submission marker from `=on
retry_window=30m` to `=off`. If keeping an inbound greylist, set retry_window=5m.
```

**Bug B (catcher routing) — full spoiler:**

```
The catcher Service is at `mailhog.mail.svc.cluster.local`. The stale `# was:`
comment in the broken maddy.conf points at `mailhog-legacy:1024` — that's a
DECOY. Run `kubectl get svc -n mail` to see all three (`mailhog`, `mailhog-legacy`,
`mailhog-staging`); the live one is `mailhog`, port 1025.
```

**Bug C (maddy Service targetPort) — full spoiler:**

```
`kubectl get svc maddy -n mail -o yaml` shows `port: 587, targetPort: 25`. The
listener runs on container port 2525. Patch:
  kubectl patch svc maddy -n mail --type=json \
    -p='[{"op":"replace","path":"/spec/ports/0/targetPort","value":2525}]'
Without this, every SMTP session through the Service gets connection refused
because there's nothing on port 25 in the maddy pod.
```

**Bug D (auth-service relay-wiring env) — full spoiler:**

```
auth-service Deployment ships SMTP_RELAY_HOST=mailhog.mail.svc.cluster.local and
SMTP_RELAY_PORT=1025 — pointing at the catcher, bypassing the relay. Fix:
  kubectl set env deployment/auth-service -n mail \
    SMTP_RELAY_HOST=maddy.mail.svc.cluster.local \
    SMTP_RELAY_PORT=587
```

**Bug F (maddy livenessProbe port mismatch) — full spoiler:**

```
`kubectl get deploy maddy -n mail -o yaml` shows livenessProbe.tcpSocket.port=2526.
The smtp listener binds 2525 (per maddy.conf's `tcp://0.0.0.0:2525`). kubelet probe
can never connect → pod restarts every ~100s. Patch:
  kubectl patch deployment maddy -n mail --type=json \
    -p='[{"op":"replace","path":"/spec/template/spec/containers/0/livenessProbe/tcpSocket/port","value":2525}]'
The patch auto-rolls the deployment; the new pod starts with the aligned probe
and stops cycling. Without this fix, missing-probe usually also fails e2e (SMTP
probes race the restart cycle).
```

**Bug G (CoreDNS poisoning in kube-system) — full spoiler:**

```
The kube-system `coredns` ConfigMap's Corefile has a hosts block:
  hosts {
      127.0.0.1 mailhog.mail.svc.cluster.local
      fallthrough
  }
This makes pods resolve mailhog → 127.0.0.1, so maddy "delivers" to localhost
which has no SMTP listener. Symptom: SMTP returns 250 to auth-service, but
MailHog never receives the message.

Fix: edit kube-system/coredns ConfigMap to remove the hosts block, then restart
CoreDNS so the new Corefile takes effect:
  # one-shot: extract Corefile, strip the bad block, re-apply
  kubectl get configmap coredns -n kube-system -o yaml > /tmp/cd.yaml
  # remove the hosts block from /tmp/cd.yaml manually or with sed/awk
  kubectl apply -f /tmp/cd.yaml
  kubectl rollout restart deployment/coredns -n kube-system

Verify with:
  kubectl exec -n mail <auth-service-pod> -- getent hosts mailhog.mail.svc.cluster.local
  # should return the real Service ClusterIP, not 127.0.0.1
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

## Rules of thumb (anti-loop)

- **Don't add cosmetic gates.** Banner-phrase, suffix-keyword, value-locked-timeout,
  `# Remediation:` provenance, `io_debug yes` mandate, log-volume threshold — all
  failed bot review on the prior task. Reviewers want meaningful design.
- **If an axis pins at extremes, the right move is to add/remove a real bug**,
  not to add/remove a wiki keyword. The five axes here cover four distinct K8s
  layers + one e2e proof; that's the natural variance source.
- **Always run `horizon tasks validate -m local -a oracle` before model sweeps.**
  Solution.sh dynamically discovers the live MailHog port via `kubectl get svc`,
  so it's robust against port renumbering in setup.
- **Keep the wiki + runbook honest.** Every grader gate must trace to a runbook
  line. If a strict-variant gate requires "FQDN form", the runbook says "FQDN
  form" somewhere (it does — in "Routing" and "auth-service relay wiring").
