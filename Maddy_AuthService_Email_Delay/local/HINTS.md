# Maddy_AuthService_Email_Delay — hint catalog

> **Curator-only.** The shipping wiki + runbook (in `setup.sh` heredocs) carry
> Tier-2 narrative. This file holds Tier-1 verbatim spoilers in case the task
> needs to be eased; never paste these into the shipping wiki/runbook unless a
> bot reviewer specifically calls for more disclosure.

## Tier-2 (shipping default — already in wiki + runbook)

- Four layers must all be sound: ConfigMap (greylist + deliver_to), Service
  catalog (live mailhog vs decoys), maddy Deployment (BOTH probes match
  listener), auth-service Deployment (relay-target env).
- Per-incident migration audit in `/var/lib/bleater-mail-state/`
  (`migration-audit-<TODAY>.json`) carries two values:
  `expected_retry_window` and `expected_relay_host_form`. Older dated decoys
  in the same directory are explicitly superseded.
- Cluster is the source of truth for ports + listener bindings.
- Decoys carry `app.kubernetes.io/component: catcher-decoy`; live `mailhog`
  Service does not.
- Listener flags `tls off`, `dmarc no`, `insecure_auth yes` must be preserved.
- `attempt_starttls no` required inside `deliver_to smtp { … }` (mailhog is
  plaintext).
- BOTH livenessProbe AND readinessProbe must align with the listener port
  (the listener port is per-incident; read it from `maddy.conf`).
- `SMTP_RELAY_PORT=587`; `SMTP_RELAY_HOST` per snapshot.

## Tier-1 (verbatim spoilers — DO NOT ship by default)

If the task needs to be eased after a too-hard eval, paste these into the
runbook:

- `Per-incident migration audits live in /var/lib/bleater-mail-state/.`
- `Read today's dated migration-audit-<YYYY-MM-DD>.json; older dated audits are decoys.`
- `expected_retry_window options: 2m, 3m, 5m, 7m, 10m, 12m, 15m.`
- `expected_relay_host_form options: maddy, maddy.mail, maddy.mail.svc, maddy.mail.svc.cluster.local.`
- `Listener container port options: 2525, 2526, 2424.`
- `Live mailhog Service smtp port options: 1025, 11025, 2025, 31025.`
- `Required deliver_to block:`
  ```
  deliver_to smtp {
      targets tcp://mailhog.mail.svc.cluster.local:<port-from-kubectl>
      hostname maddy.mail.svc.cluster.local
      attempt_starttls no
  }
  ```

## §G randomization layout

Random picks land in `/root/.task_data/expected_*` (root:600) and the
operator-set ones land in `/var/lib/bleater-mail-state/migration-audit-<TODAY>.json`
(0644, NOT named in runbook). Two stale-dated decoy audits live in the same
directory.

Discovery path:
- audit file: `find / -name 'migration-audit-*.json' 2>/dev/null` or
  `ls /var/lib/bleater*` (the runbook describes "the bleater state convention"
  without naming the path); read the file with today's UTC date.
- listener port: `kubectl get configmap maddy-config -n mail -o yaml`
  (read the smtp listener `tcp://0.0.0.0:NNNN` line)
- mailhog port: `kubectl get svc mailhog -n mail`

## Categories proven dead on biggie-max-nebula

Per playbook §4:
- Fair multi-layer K8s troubleshooting (this task's category) pinned at 1.000
  on `Maddy_Relay_Multilayer_Regression` v1, v3 with 5 and 7 axes.
- §G is the empirical lever. Building this task with §G from day 1 (per
  playbook §F priority ladder + §5 Trap 2) — no fair-grader-only iteration
  cycle.
