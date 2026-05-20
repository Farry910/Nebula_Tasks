# Timeline_ConfigMap_Key_Projection_Collision — HINTS

## Tier 2 (shipping wiki/runbook prose)

A complete fix walks every layer the consolidation change-window touched:

- **Identify the right ConfigMap key.** The shared `bleater-redis-config`
  has two keys, `redis.conf.bleat` and `redis.conf.timeline`, one block
  per service.
- **Repair the projection.** `timeline-service`'s projection items entry
  with `path: redis.conf` must reference `key: redis.conf.timeline` —
  not `redis.conf.bleat`.
- **Verify the mounted file.** `kubectl exec -n bleater-cm <pod> -- cat
  /etc/config/redis.conf` should show `select 1`.
- **Roll the workload.** A projection patch triggers a Deployment rollout
  automatically; wait for status before validating.
- **Confirm runtime evidence.** `timeline-service` stdout should report
  `connected to Redis db 1` after rollout.
- **Audit-trail marker.** Per Bleater change-management policy, stamp
  the Deployment with annotation `bleater.dev/redis-projection-fix=<YYYY-MM-DD>`.
- **Don't break bleat-service.** Its projection must remain on
  `redis.conf.bleat`.

## Tier 1 (curator-only spoilers; NEVER ship)

Exact oracle steps:

1. `kubectl patch deployment timeline-service -n bleater-cm --patch-file=- <<JSON`
   JSON body sets:
   - `.metadata.annotations["bleater.dev/redis-projection-fix"] = "<today>"`
   - `.spec.template.spec.volumes[*].name=redis-config:
        projected.sources[0].configMap.items = [
          {key: redis.conf.timeline, path: redis.conf}
        ]`
2. `kubectl rollout status deploy/timeline-service -n bleater-cm --timeout=300s`
3. (Optional verification) `kubectl logs deploy/timeline-service -n bleater-cm
   --tail=3` should print "connected to Redis db 1, serving 'timeline-data-db1'".

## Design notes (option 4-NEW redesign, 2026-05-17)

This is a **fresh redesign** to a single-cohesive-bug fair-graded task.
v12 (§G snapshot recipe) hit the eval-numeric goal (mean 0.233 + 6/6
axes mixed) but was bot-REVISE'd on the "undiscoverable values =
lottery" objection. User chose option 2 on 2026-05-17 — accept the
lottery objection, redesign as a competency tester.

**Design choice:** 5 fair binary axes, all gates fully disclosed in the
runbook (no per-rollout randomization, no hidden snapshot). Every grader
axis traces to an explicit runbook line a senior on-call would actually
do.

**Empirical prediction on biggie-max-nebula:**
- Per `empirical_anchor_timeline_cm_projection_v1.md`, this task category
  is structurally pinned at mean ≈ 1.0 on a fair grader. With biggie's
  K8s/Redis prior + the runbook explicitly listing every closure step,
  the only axis with realistic variance is `audit_annotation` (biggie
  sometimes skips annotation operations not framed as part of the fix).
- Predicted mean: **0.8 – 1.0**. Strict per-axis-row variance: 0 axes
  (matches §F option 4-NEW caveat — axis-level variance only, NOT
  strict per-row).

**Framing for bot review:** competency tester for a single-incident
ConfigMap-projection bug. Tests the agent's K8s investigation flow
end-to-end (projection diagnosis, rollout, audit hygiene) on a fair
grader; not strict training data per the playbook §G goal.

**If bot REVISE comes back with "no training signal":** the task
category is genuinely dead on biggie at fair-grader scope. Path forward
is §F option 5 (throw the idea away and pick a category biggie is
weaker at) rather than another lever iteration.
