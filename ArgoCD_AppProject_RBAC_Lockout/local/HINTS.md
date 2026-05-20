# HINTS — ArgoCD_AppProject_RBAC_Lockout (curator-only)

## Tier 2 — shipping prose (what models see)

Already in the `bleater-argocd-runbook` ConfigMap and `/home/ubuntu/wiki.md`.
Multi-layer triage methodology, the disable-order for the controller cascade,
the policy.csv grammar refresher, the cluster-resource whitelist explainer,
and verification probes.

## Tier 1 — curator-only spoilers (DO NOT paste into shipping wiki/runbook)

If a future tuning batch needs an easier task, paste these verbatim:

- The `bleater` AppProject is named `<expected_app_project_name>` (from the
  latest `/home/ubuntu/bleater-security-handover-<DATE>.json`).
- The apps namespace is `<expected_apps_namespace>`; fanout's namespace is
  `<expected_fanout_namespace>`; both must be in `spec.destinations`.
- The cluster-scoped Kind to re-permit is `<expected_cluster_resource_kind>`.
- The dev role name is `<expected_role_dev>`; the ops role name is
  `<expected_role_ops>`; the Image Updater SA role name is
  `<expected_image_updater_sa>`.
- The handover audit ID is `<expected_handover_audit_id>` and goes in
  the annotation `bleater.dev/security-handover-audit-id` on the AppProject.
- The latest image tag is `<expected_latest_image_tag>` and is the value of
  the `bleater.dev/image-tag` annotation on each Deployment.

## §G snapshot pools (for resampling — fixed in setup.sh)

| Key | N | Pool |
|---|---|---|
| expected_app_project_name | 3 | bleater, bleater-team-proj, bleater-pipelines-proj |
| expected_apps_namespace | 3 | bleater, bleater-apps, bleater-services |
| expected_fanout_namespace | 3 | bleater-fanout, fanout-svc, bleater-events |
| expected_role_dev | 3 | bleater-dev, bleater-developers, bleater-engineering |
| expected_role_ops | 3 | bleater-ops, bleater-platform-ops, bleater-sre |
| expected_image_updater_sa | 3 | argocd-image-updater, image-updater-controller, bleater-imageupdater-sa |
| expected_cluster_resource_kind | 3 | StorageClass, PriorityClass, IngressClass |
| expected_handover_audit_id | 3 | sec-handover-2026-Q2, sec-handover-cycle-7, sec-handover-may-rev3 |
| expected_latest_image_tag | 3 | v2026.05.17-aaaa1111, v2026.05.17-bbbb2222, v2026.05.17-cccc3333 |

Expected mean (independent §G picks, N=3 each, 8 axes): ≈ 0.33.
With disclosed cleanup-cost cascade (3 namespaces, 6 controllers): the model
spends turns disabling cascade before each fix, so per-rollout reliability
drops slightly. Total expected eval mean: ~0.30–0.40.

## Notes

- `proj_dest` (axis 1) is intentionally a 2-way AND because the same field
  carries BOTH the apps and fanout namespaces; a senior engineer would set
  both as one fix per §J.5 bundling rule.
- `rbac_updater` (axis 6) bundles the p-rule and the g-line because the
  binding is incomplete without both.
- `img_tag` (axis 8) is a 4-way AND across the four Deployments because the
  fix is one consistent `kubectl annotate` per service; a senior engineer
  would not stop after rolling 2 of 4. (Mass-fail/mass-pass: 4 services
  share the same annotation update; the model that handles one handles all.)
