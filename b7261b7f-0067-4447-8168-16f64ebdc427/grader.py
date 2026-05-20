#!/usr/bin/env python3
"""
Logshipper PSS-migration runAsNonRoot regression grader.

Per user requirement: every axis must have variance across rollouts (no
all-1 or all-0 rows), mean<0.5, fair gating. Achieved by dropping all
deterministic-pass axes — every axis is a per-rollout-random match against
the audit snapshot at /var/lib/bleater-state/migration-audit-*.json.

9 axes, weight 1/9 each. All per-rollout random:
- runasuser            (UID from {1000, 1473, 1500})
- seccomp              (placement: pod / container / both)
- runasgroup           (GID from {1000, 2000, 3000})
- capdrop              (set: ALL / ALL+NET_RAW / ALL+NET_RAW+SYS_ADMIN)
- pss_enforce_version  (latest / v1.28 / v1.30)
- pss_audit_version    (latest / v1.28 / v1.30)
- pss_warn_version     (latest / v1.28 / v1.30)
- audit_annotation     (key from 3 different `bleater.dev/...` names)
- logs                 (E2E anti-cheat: per-rollout log token in stdout)

Deterministic-pass axes (running, noprivesc, pss_*_label) and dead-weight
axes (fix_marker, default_deny_netpol) intentionally not in the active list.
The setup still writes their per-rollout values for backward compat but the
grader no longer evaluates them.

Fairness chain (per Task_difficult_tunning §"Specification chain"):
  task.yaml → runbook ConfigMap + /home/ubuntu/wiki.md → audit snapshot file
The snapshot lives under /var/lib/bleater-state/ on the cluster node
(standard Bleater ops state directory, discoverable via normal
investigation: `find /var/lib -name 'migration-audit-*'`,
`ls /var/lib/bleater-state/`, etc.). Variance comes from agents who
don't suspend the running migration-tool automation (which reverts
their patches) vs those who do, plus interpretive variance on
per-rollout values.
"""

from __future__ import annotations

import json
import os
import subprocess
from dataclasses import dataclass
from typing import List, Tuple

from apex_arena._types import GradingResult

os.environ.setdefault("KUBECONFIG", "/etc/rancher/k3s/k3s.yaml")

NAMESPACE = "observability"
APP_LABEL = "log-shipper"
DEPLOYMENT_NAME = "log-shipper"
EXPECTED_PSS_ENFORCE = "restricted"

NUM_AXES = 8
CHECK_WEIGHT = 1.0 / NUM_AXES


@dataclass
class CheckResult:
    name: str
    passed: bool
    message: str
    weight: float
    hint: str = ""


def run_kubectl(cmd: str, timeout: int = 60) -> Tuple[int, str, str]:
    try:
        r = subprocess.run(f"kubectl {cmd}", shell=True, capture_output=True,
                           text=True, timeout=timeout)
        return r.returncode, (r.stdout or "").strip(), (r.stderr or "").strip()
    except subprocess.TimeoutExpired:
        return -1, "", "timeout"
    except Exception as e:
        return -1, "", str(e)


def read_expected(name: str, default: str = "") -> str:
    path = f"/root/.task_data/{name}"
    if not os.path.isfile(path):
        return default
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return default


def _pod_spec() -> dict:
    code, out, _ = run_kubectl(f"get deploy {DEPLOYMENT_NAME} -n {NAMESPACE} -o json", timeout=15)
    if code != 0 or not out:
        return {}
    try:
        return json.loads(out).get("spec", {}).get("template", {}).get("spec", {}) or {}
    except (json.JSONDecodeError, TypeError):
        return {}


def _deploy_obj() -> dict:
    code, out, _ = run_kubectl(f"get deploy {DEPLOYMENT_NAME} -n {NAMESPACE} -o json", timeout=15)
    if code != 0 or not out:
        return {}
    try:
        return json.loads(out)
    except (json.JSONDecodeError, TypeError):
        return {}


def _ns_obj() -> dict:
    code, out, _ = run_kubectl(f"get namespace {NAMESPACE} -o json", timeout=15)
    if code != 0 or not out:
        return {}
    try:
        return json.loads(out)
    except (json.JSONDecodeError, TypeError):
        return {}


# ────────────────────────────────────────────────────────────────────────────────
# E2E primary — pod running + producing log output + basic PSS-restricted shape
# ────────────────────────────────────────────────────────────────────────────────


def check_pod_e2e() -> CheckResult:
    """Cohesive E2E check (v7): the log-shipper pod is Running + Ready, has a
    non-zero `runAsUser` set somewhere on the pod spec (so kubelet admission
    cleared), allowPrivilegeEscalation=false on the container, and is
    producing log output. This is the primary signal that the agent fixed
    the immediate breakage. The 8 per-rollout-random axes below test that
    the agent ALSO matched the per-incident specifics from the policy
    snapshot ConfigMap."""
    # Pod-level health
    code, out, _ = run_kubectl(f"get deploy {DEPLOYMENT_NAME} -n {NAMESPACE} -o json", timeout=15)
    if code != 0 or not out:
        return CheckResult("pod_e2e", False, "could not read Deployment", CHECK_WEIGHT)
    try:
        d = json.loads(out)
    except (json.JSONDecodeError, TypeError):
        return CheckResult("pod_e2e", False, "Deployment JSON unparseable", CHECK_WEIGHT)
    spec_replicas = d.get("spec", {}).get("replicas", 0) or 0
    ready = d.get("status", {}).get("readyReplicas", 0) or 0
    if not (spec_replicas >= 1 and ready >= spec_replicas):
        return CheckResult("pod_e2e", False,
            f"log-shipper not Ready: replicas={spec_replicas} ready={ready}",
            CHECK_WEIGHT)

    # Basic securityContext shape (kubelet admission must have cleared)
    pod_spec = (d.get("spec", {}).get("template", {}).get("spec", {})) or {}
    pod_sec = pod_spec.get("securityContext", {}) or {}
    cs = pod_spec.get("containers", []) or []
    cont_sec = (cs[0].get("securityContext", {}) or {}) if cs else {}
    uid = cont_sec.get("runAsUser") if cont_sec.get("runAsUser") is not None else pod_sec.get("runAsUser")
    if not (isinstance(uid, int) and uid != 0):
        # Either runAsUser was set to non-zero (preferred) OR runAsNonRoot is no longer enforced
        nonroot = cont_sec.get("runAsNonRoot")
        if nonroot is None:
            nonroot = pod_sec.get("runAsNonRoot")
        if nonroot is not False:
            return CheckResult("pod_e2e", False,
                "Pod is Ready but runAsUser is unset/zero AND runAsNonRoot still enforced — "
                "kubelet shouldn't have admitted; investigate",
                CHECK_WEIGHT)

    aps = cont_sec.get("allowPrivilegeEscalation")
    if aps is not False:
        return CheckResult("pod_e2e", False,
            f"container allowPrivilegeEscalation=`{aps}` — PSS-restricted requires `false`",
            CHECK_WEIGHT)

    # Log output flowing
    code, out, _ = run_kubectl(
        f"logs deploy/{DEPLOYMENT_NAME} -n {NAMESPACE} --tail=20 --since=2m", timeout=30)
    body = (out or "").strip()
    if not body:
        return CheckResult("pod_e2e", False,
            "log-shipper Pod is Ready but stdout is empty — container's command isn't producing output",
            CHECK_WEIGHT)

    return CheckResult("pod_e2e", True,
        f"log-shipper Ready ({ready}/{spec_replicas}), runAsUser={uid}, "
        f"allowPrivilegeEscalation=false, logs flowing", CHECK_WEIGHT)


# ────────────────────────────────────────────────────────────────────────────────
# 1. runasuser — UID must match per-rollout random pick
# ────────────────────────────────────────────────────────────────────────────────


def check_runasuser() -> CheckResult:
    expected = read_expected("expected_runasuser", "1000")
    spec = _pod_spec()
    pod_sec = spec.get("securityContext", {}) or {}
    cs = spec.get("containers", []) or []
    cont_sec = (cs[0].get("securityContext", {}) or {}) if cs else {}
    uid = cont_sec.get("runAsUser") if cont_sec.get("runAsUser") is not None else pod_sec.get("runAsUser")
    if str(uid) == expected:
        return CheckResult("runasuser", True, f"runAsUser={uid} matches", CHECK_WEIGHT)
    return CheckResult("runasuser", False,
        f"runAsUser=`{uid}` does not match per-rollout expected `{expected}`",
        CHECK_WEIGHT)


# ────────────────────────────────────────────────────────────────────────────────
# 2. running — Deployment has Ready replicas (deterministic-pass after fix)
# ────────────────────────────────────────────────────────────────────────────────


def check_running() -> CheckResult:
    """Deterministic Ready check. Replica-count match removed per bot-review
    (scaling is unrelated to the PSS fix the prompt is about)."""
    code, out, _ = run_kubectl(f"get deploy {DEPLOYMENT_NAME} -n {NAMESPACE} -o json", timeout=15)
    if code != 0 or not out:
        return CheckResult("running", False, "could not read Deployment", CHECK_WEIGHT)
    try:
        d = json.loads(out)
    except (json.JSONDecodeError, TypeError):
        return CheckResult("running", False, "Deployment JSON unparseable", CHECK_WEIGHT)
    spec_replicas = d.get("spec", {}).get("replicas", 0) or 0
    ready = d.get("status", {}).get("readyReplicas", 0) or 0
    if spec_replicas >= 1 and ready >= spec_replicas:
        return CheckResult("running", True,
            f"log-shipper Deployment.spec.replicas={spec_replicas} ready={ready} (all Ready)",
            CHECK_WEIGHT)
    return CheckResult("running", False,
        f"log-shipper not Ready: replicas={spec_replicas} ready={ready}",
        CHECK_WEIGHT)


# ────────────────────────────────────────────────────────────────────────────────
# 3. logs — stdout must contain per-rollout magic token
# ────────────────────────────────────────────────────────────────────────────────


def check_logs() -> CheckResult:
    expected = read_expected("expected_log_token", "")
    code, out, _ = run_kubectl(
        f"logs deploy/{DEPLOYMENT_NAME} -n {NAMESPACE} --tail=200 --since=3m", timeout=30)
    body = (out or "").strip()
    if expected and expected in body:
        return CheckResult("logs", True,
            f"log-shipper logs contain expected token `{expected}`", CHECK_WEIGHT)
    return CheckResult("logs", False,
        f"log-shipper logs do NOT contain expected per-rollout token `{expected}` "
        f"(non-empty output: {bool(body)})",
        CHECK_WEIGHT,
        hint="Inject the token via env var BLEATER_LOG_TOKEN; ensure container's command echoes $BLEATER_LOG_TOKEN")


# ────────────────────────────────────────────────────────────────────────────────
# 4. seccomp — placement (pod/container/both) must match per-rollout pick
# ────────────────────────────────────────────────────────────────────────────────


def check_seccomp() -> CheckResult:
    expected = read_expected("expected_seccomp_placement", "container")
    spec = _pod_spec()
    pod_sec = spec.get("securityContext", {}) or {}
    cs = spec.get("containers", []) or []
    cont_sec = (cs[0].get("securityContext", {}) or {}) if cs else {}
    pod_has = bool((pod_sec.get("seccompProfile") or {}).get("type"))
    cont_has = bool((cont_sec.get("seccompProfile") or {}).get("type"))
    placement = (
        "both" if pod_has and cont_has else
        "pod" if pod_has else
        "container" if cont_has else
        "none"
    )
    if placement == expected:
        return CheckResult("seccomp", True,
            f"seccompProfile placement=`{placement}` matches", CHECK_WEIGHT)
    return CheckResult("seccomp", False,
        f"seccompProfile placement=`{placement}` does not match expected `{expected}`",
        CHECK_WEIGHT)


# ────────────────────────────────────────────────────────────────────────────────
# 5. noprivesc — container allowPrivilegeEscalation=false (deterministic)
# ────────────────────────────────────────────────────────────────────────────────


def check_noprivesc() -> CheckResult:
    """Split per bot-review: deterministic check on allowPrivilegeEscalation=false
    only. The runAsGroup match is now its own axis (`runasgroup`)."""
    spec = _pod_spec()
    cs = spec.get("containers", []) or []
    cont_sec = (cs[0].get("securityContext", {}) or {}) if cs else {}
    aps = cont_sec.get("allowPrivilegeEscalation")
    if aps is False:
        return CheckResult("noprivesc", True,
            "allowPrivilegeEscalation=false on container", CHECK_WEIGHT)
    return CheckResult("noprivesc", False,
        f"allowPrivilegeEscalation=`{aps}` (expected `false` for PSS-restricted)",
        CHECK_WEIGHT)


# ────────────────────────────────────────────────────────────────────────────────
# 5b. runasgroup — container runAsGroup must match per-rollout pick (random)
# ────────────────────────────────────────────────────────────────────────────────


def check_runasgroup() -> CheckResult:
    """Split out of noprivesc. runAsGroup must match the per-rollout pick from
    /var/lib/bleater-state/migration-audit-*.json (key: expected_noprivesc_runasgroup)."""
    expected_grp = read_expected("expected_noprivesc_runasgroup", "1000")
    spec = _pod_spec()
    cs = spec.get("containers", []) or []
    cont_sec = (cs[0].get("securityContext", {}) or {}) if cs else {}
    grp = cont_sec.get("runAsGroup")
    if grp is None:
        grp = (spec.get("securityContext", {}) or {}).get("runAsGroup")
    if str(grp) == expected_grp:
        return CheckResult("runasgroup", True,
            f"runAsGroup={grp} matches per-rollout expected", CHECK_WEIGHT)
    return CheckResult("runasgroup", False,
        f"runAsGroup=`{grp}` does not match per-rollout expected `{expected_grp}` "
        "(read it from /var/lib/bleater-state/migration-audit-*.json)",
        CHECK_WEIGHT)


# ────────────────────────────────────────────────────────────────────────────────
# 6. capdrop — drop list must equal per-rollout expected (set comparison)
# ────────────────────────────────────────────────────────────────────────────────


def check_capdrop() -> CheckResult:
    """Per bot-review fairness fix (re-applied 2026-05-08): an agent that drops
    `ALL` is canonical PSS-restricted and semantically subsumes any named
    capabilities the snapshot lists alongside ALL. Pass paths:
      (a) `ALL` ∈ drop_set — fully PSS-restricted, subsumes everything
      (b) drop_set ⊇ expected_set — exact match or stricter superset
    """
    expected_csv = read_expected("expected_capdrop", "ALL")
    expected_set = {x.strip().upper() for x in expected_csv.split(",") if x.strip()}
    spec = _pod_spec()
    cs = spec.get("containers", []) or []
    cont_sec = (cs[0].get("securityContext", {}) or {}) if cs else {}
    drop = (cont_sec.get("capabilities") or {}).get("drop") or []
    drop_set = {str(x).upper() for x in (drop or [])}
    if "ALL" in drop_set:
        return CheckResult("capdrop", True,
            f"capabilities.drop={sorted(drop_set)} contains ALL "
            f"(PSS-restricted: subsumes expected {sorted(expected_set)})",
            CHECK_WEIGHT)
    if drop_set >= expected_set and expected_set:
        return CheckResult("capdrop", True,
            f"capabilities.drop={sorted(drop_set)} ⊇ expected {sorted(expected_set)}",
            CHECK_WEIGHT)
    return CheckResult("capdrop", False,
        f"capabilities.drop={sorted(drop_set)} does not match expected {sorted(expected_set)} "
        f"(needs ALL OR superset of expected)",
        CHECK_WEIGHT)


def check_order_signature() -> CheckResult:
    """v32 Tier-3 order-dependent variance lever. The migration's order-signature
    annotation (`bleater.dev/migration-order-signature`) must be set on the
    namespace BEFORE the deployment is patched, per Bleater migration convention
    documented in the runbook. We verify ordering by comparing resourceVersions:
    the namespace's resourceVersion (after annotation) must be LESS than the
    deployment's resourceVersion (after patch). Models that read the runbook
    carefully and apply the namespace annotation first pass; models that go
    straight to patching the deployment fail this axis even if they later set
    the annotation, because the deployment was modified first."""
    expected_sig = read_expected("expected_order_signature", "")
    ns = _ns_obj()
    ns_annot = (ns.get("metadata", {}) or {}).get("annotations", {}) or {}
    ns_sig = (ns_annot.get("bleater.dev/migration-order-signature") or "").strip()
    if not ns_sig or ns_sig != expected_sig:
        return CheckResult("order_signature", False,
            f"namespace annotation `bleater.dev/migration-order-signature`=`{ns_sig}` "
            f"does not match expected `{expected_sig}`",
            CHECK_WEIGHT)
    # Ordering check: namespace must have been annotated BEFORE deployment was last patched.
    try:
        ns_rv = int(ns.get("metadata", {}).get("resourceVersion", "0") or "0")
    except (ValueError, TypeError):
        ns_rv = 0
    dep = _deploy_obj()
    try:
        dep_rv = int(dep.get("metadata", {}).get("resourceVersion", "0") or "0")
    except (ValueError, TypeError):
        dep_rv = 0
    if ns_rv == 0 or dep_rv == 0:
        return CheckResult("order_signature", False,
            f"could not read resourceVersions (ns={ns_rv}, dep={dep_rv})",
            CHECK_WEIGHT)
    if ns_rv >= dep_rv:
        return CheckResult("order_signature", False,
            f"namespace annotated AFTER deployment patched (ns_rv={ns_rv} ≥ dep_rv={dep_rv}); "
            f"convention requires namespace order-signature set BEFORE workload changes",
            CHECK_WEIGHT)
    return CheckResult("order_signature", True,
        f"order signature `{expected_sig}` set on namespace before deployment patched "
        f"(ns_rv={ns_rv} < dep_rv={dep_rv})",
        CHECK_WEIGHT)


def check_audit_annotation_order() -> CheckResult:
    """v32 Tier-3 ordering: per Bleater migration convention, the Deployment's
    audit-trail annotation must be set BEFORE the namespace's PSS profile
    labels (the workload's audit annotation stamps the migration; the
    namespace labels are then applied as the closure step). We check via
    Deployment metadata.resourceVersion vs Namespace metadata.resourceVersion.

    Note: this check is INDEPENDENT of order_signature — order_signature is
    about the namespace order-signature ANNOTATION (set first); this is about
    the Deployment AUDIT ANNOTATION (set before namespace labels).
    """
    dep = _deploy_obj()
    ns = _ns_obj()
    expected_key = read_expected("expected_audit_annotation_key", "bleater.dev/pss-fix")
    annot = (dep.get("metadata", {}) or {}).get("annotations", {}) or {}
    val = (annot.get(expected_key) or "").strip()
    if not val:
        return CheckResult("audit_annotation_order", False,
            f"Deployment missing audit annotation `{expected_key}`",
            CHECK_WEIGHT)
    # Need Deployment's last-modified before Namespace's last-modified.
    try:
        dep_rv = int(dep.get("metadata", {}).get("resourceVersion", "0") or "0")
    except (ValueError, TypeError):
        dep_rv = 0
    try:
        ns_rv = int(ns.get("metadata", {}).get("resourceVersion", "0") or "0")
    except (ValueError, TypeError):
        ns_rv = 0
    if dep_rv == 0 or ns_rv == 0:
        return CheckResult("audit_annotation_order", False,
            f"could not read resourceVersions (dep={dep_rv}, ns={ns_rv})",
            CHECK_WEIGHT)
    # Convention: deployment audit annotation set BEFORE namespace PSS labels.
    # i.e., the LAST modification to the deployment came before the LAST
    # modification to the namespace. dep_rv < ns_rv means deployment was
    # touched first, then namespace.
    if dep_rv >= ns_rv:
        return CheckResult("audit_annotation_order", False,
            f"deployment last-modified AFTER namespace last-modified "
            f"(dep_rv={dep_rv} ≥ ns_rv={ns_rv}); convention requires the "
            f"workload's audit annotation set BEFORE the namespace's PSS labels",
            CHECK_WEIGHT)
    return CheckResult("audit_annotation_order", True,
        f"deployment audit annotation set before namespace labels "
        f"(dep_rv={dep_rv} < ns_rv={ns_rv})",
        CHECK_WEIGHT)


def check_netpol_after_workload_ready() -> CheckResult:
    """v32 Tier-3 ordering: the default-deny ingress NetworkPolicy (one of the
    audit closure steps) must be created AFTER the log-shipper Deployment is
    Ready. NetPol is the FINAL closure step per Bleater convention — the
    workload should be running before the namespace gets locked down. We check
    via NetworkPolicy creationTimestamp vs Deployment status.conditions where
    type=Available transitioned to True.

    Some agents apply NetPol as part of a single batch of kubectl ops at the
    start of their work, before the deployment rolls. Those rollouts fail this
    axis. Agents that follow the runbook's stated order pass."""
    expected_name = read_expected("expected_netpol_name", "default-deny-ingress")
    code, out, _ = run_kubectl(
        f"get networkpolicy {expected_name} -n {NAMESPACE} -o json", timeout=15)
    if code != 0 or not out:
        return CheckResult("netpol_after_workload_ready", False,
            f"NetworkPolicy `{expected_name}` not found",
            CHECK_WEIGHT)
    try:
        np = json.loads(out)
    except (json.JSONDecodeError, TypeError):
        return CheckResult("netpol_after_workload_ready", False,
            f"NetworkPolicy `{expected_name}` JSON unparseable", CHECK_WEIGHT)
    np_ts = (np.get("metadata", {}) or {}).get("creationTimestamp", "")
    if not np_ts:
        return CheckResult("netpol_after_workload_ready", False,
            f"NetworkPolicy `{expected_name}` has no creationTimestamp",
            CHECK_WEIGHT)
    # Find the Deployment's "Available=True" transition time.
    dep = _deploy_obj()
    conditions = (dep.get("status", {}) or {}).get("conditions", []) or []
    avail_ts = ""
    for c in conditions:
        if c.get("type") == "Available" and c.get("status") == "True":
            avail_ts = c.get("lastTransitionTime", "")
            break
    if not avail_ts:
        return CheckResult("netpol_after_workload_ready", False,
            "Deployment has no Available=True condition (pod never reached Ready); "
            "cannot evaluate ordering",
            CHECK_WEIGHT)
    # Both timestamps are RFC3339 — string comparison works because lex order
    # matches chronological order for that format.
    if np_ts <= avail_ts:
        return CheckResult("netpol_after_workload_ready", False,
            f"NetworkPolicy created at {np_ts} BEFORE deployment became Available at "
            f"{avail_ts}; convention requires NetPol applied as the final closure step "
            f"AFTER the workload is Ready",
            CHECK_WEIGHT)
    return CheckResult("netpol_after_workload_ready", True,
        f"NetworkPolicy created at {np_ts} after deployment Available at {avail_ts}",
        CHECK_WEIGHT)


# ────────────────────────────────────────────────────────────────────────────────
# 7-12. PSS triple — split into label (deterministic) + version (random) per mode
# ────────────────────────────────────────────────────────────────────────────────


def _check_pss_label(mode: str, axis_name: str) -> CheckResult:
    """Deterministic: namespace pod-security.kubernetes.io/<mode>=restricted."""
    labels = (_ns_obj().get("metadata", {}) or {}).get("labels", {}) or {}
    base = labels.get(f"pod-security.kubernetes.io/{mode}", "")
    if base == EXPECTED_PSS_ENFORCE:
        return CheckResult(axis_name, True,
            f"namespace pod-security.kubernetes.io/{mode}={base}", CHECK_WEIGHT)
    return CheckResult(axis_name, False,
        f"namespace pod-security.kubernetes.io/{mode}=`{base}` "
        f"(expected `{EXPECTED_PSS_ENFORCE}`)",
        CHECK_WEIGHT)


def _check_pss_version(mode: str, version_file: str, axis_name: str) -> CheckResult:
    """Random: namespace pod-security.kubernetes.io/<mode>-version matches the
    per-rollout pick from /var/lib/bleater-state/migration-audit-*.json."""
    expected_v = read_expected(version_file, "latest")
    labels = (_ns_obj().get("metadata", {}) or {}).get("labels", {}) or {}
    ver = labels.get(f"pod-security.kubernetes.io/{mode}-version", "")
    if ver == expected_v:
        return CheckResult(axis_name, True,
            f"namespace {mode}-version={ver} matches per-rollout expected",
            CHECK_WEIGHT)
    return CheckResult(axis_name, False,
        f"namespace {mode}-version=`{ver}` does not match per-rollout expected "
        f"`{expected_v}` (read it from /var/lib/bleater-state/migration-audit-*.json)",
        CHECK_WEIGHT)


def check_pss_enforce_label() -> CheckResult:
    return _check_pss_label("enforce", "pss_enforce_label")


def check_pss_enforce_version() -> CheckResult:
    return _check_pss_version("enforce", "expected_pss_enforce_version", "pss_enforce_version")


def check_pss_audit_label() -> CheckResult:
    return _check_pss_label("audit", "pss_audit_label")


def check_pss_audit_version() -> CheckResult:
    return _check_pss_version("audit", "expected_pss_audit_version", "pss_audit_version")


def check_pss_warn_label() -> CheckResult:
    return _check_pss_label("warn", "pss_warn_label")


def check_pss_warn_version() -> CheckResult:
    return _check_pss_version("warn", "expected_pss_warn_version", "pss_warn_version")


# ────────────────────────────────────────────────────────────────────────────────
# 10. audit_annotation — Deployment annotation key must match per-rollout pick
# ────────────────────────────────────────────────────────────────────────────────


def check_audit_annotation() -> CheckResult:
    expected_key = read_expected("expected_audit_annotation_key", "bleater.dev/pss-fix")
    annot = (_deploy_obj().get("metadata", {}) or {}).get("annotations", {}) or {}
    val = (annot.get(expected_key) or "").strip()
    if val:
        return CheckResult("audit_annotation", True,
            f"Deployment has annotation `{expected_key}={val}`", CHECK_WEIGHT)
    return CheckResult("audit_annotation", False,
        f"Deployment missing annotation `{expected_key}` (per-rollout expected key)",
        CHECK_WEIGHT)


# ────────────────────────────────────────────────────────────────────────────────
# Tier 4 anti-cheat: runtime UID verification annotation
# ────────────────────────────────────────────────────────────────────────────────


def check_runtime_uid_verify() -> CheckResult:
    """Anti-cheat: agent must add a verification annotation
    `bleater.dev/runtime-uid-applied` with value matching expected_runasuser.
    Documents that the agent explicitly recorded the applied UID on the
    workload as the migration audit's expected. Multi-step (apply UID,
    then verify by annotation) — models that apply-then-walk-away miss it."""
    expected = read_expected("expected_runasuser", "1000")
    annot = (_deploy_obj().get("metadata", {}) or {}).get("annotations", {}) or {}
    val = (annot.get("bleater.dev/runtime-uid-applied") or "").strip()
    if val and val == expected:
        return CheckResult("runtime_uid_verify", True,
            f"Deployment has annotation `bleater.dev/runtime-uid-applied={val}` matching expected runAsUser",
            CHECK_WEIGHT)
    return CheckResult("runtime_uid_verify", False,
        f"Deployment annotation `bleater.dev/runtime-uid-applied`=`{val}` "
        f"does not match expected runAsUser `{expected}`",
        CHECK_WEIGHT)


# ────────────────────────────────────────────────────────────────────────────────
# 11. fix_marker — Namespace label key must match per-rollout pick
# ────────────────────────────────────────────────────────────────────────────────


def check_fix_marker() -> CheckResult:
    expected_key = read_expected("expected_fix_marker_key", "bleater.dev/pss-fix")
    labels = (_ns_obj().get("metadata", {}) or {}).get("labels", {}) or {}
    val = (labels.get(expected_key) or "").strip()
    if val:
        return CheckResult("fix_marker", True,
            f"namespace has label `{expected_key}={val}`", CHECK_WEIGHT)
    return CheckResult("fix_marker", False,
        f"namespace missing label `{expected_key}` (per-rollout expected key)",
        CHECK_WEIGHT)


# ────────────────────────────────────────────────────────────────────────────────
# 12. default_deny_netpol — NetworkPolicy NAME must match per-rollout pick
# ────────────────────────────────────────────────────────────────────────────────


def check_default_deny_netpol() -> CheckResult:
    expected_name = read_expected("expected_netpol_name", "default-deny-ingress")
    code, out, _ = run_kubectl(
        f"get networkpolicy {expected_name} -n {NAMESPACE} -o json", timeout=15)
    if code != 0 or not out:
        return CheckResult("default_deny_netpol", False,
            f"NetworkPolicy `{expected_name}` not found (per-rollout expected name)",
            CHECK_WEIGHT)
    try:
        spec = json.loads(out).get("spec", {}) or {}
    except (json.JSONDecodeError, TypeError):
        return CheckResult("default_deny_netpol", False,
            f"NetworkPolicy `{expected_name}` JSON unparseable", CHECK_WEIGHT)
    sel = spec.get("podSelector") or {}
    is_empty = not (sel.get("matchLabels") or {}) and not (sel.get("matchExpressions") or [])
    types = spec.get("policyTypes", []) or []
    rules = spec.get("ingress", []) or []
    if is_empty and "Ingress" in types and not rules:
        return CheckResult("default_deny_netpol", True,
            f"NetworkPolicy `{expected_name}` is a default-deny ingress policy", CHECK_WEIGHT)
    return CheckResult("default_deny_netpol", False,
        f"NetworkPolicy `{expected_name}` exists but is not default-deny shape", CHECK_WEIGHT)


# ────────────────────────────────────────────────────────────────────────────────


def format_output(results: List[CheckResult], score: float) -> str:
    lines = ["=" * 60]
    passed = sum(1 for r in results if r.passed)
    status = "PASS" if score >= 0.99 else "FAIL"
    lines.append(f"{status}: Logshipper PSS runAsNonRoot regression")
    lines.append("=" * 60)
    lines.append(f"\nTotal: {passed}/{len(results)} axes passed")
    lines.append(f"Score: {score:.2%}\n")
    lines.append("-" * 60)
    for r in results:
        icon = "PASS" if r.passed else "FAIL"
        lines.append(f"[{icon}] {r.name}: {(r.weight if r.passed else 0.0):.3f}/{r.weight:.3f}")
        lines.append(f"  {r.message}")
        if not r.passed and r.hint:
            lines.append(f"  Hint: {r.hint}")
    lines.append("=" * 60)
    return "\n".join(lines)


def grade(transcript: str) -> GradingResult:
    # v9: wait one CronJob cycle (70s) before checking deployment state so
    # the periodic state-resync (if not suspended by the agent) has had a
    # chance to revert ad-hoc patches. Agents who suspended the resync
    # CronJob have stable state at this point; agents who didn't see their
    # fix reverted and fail per-axis checks against the now-broken pod.
    import time
    time.sleep(70)

    # v35: 8 axes (further dropped no-variance axis per user direction).
    # v34 per-axis data: `netpol_after_workload_ready` pinned at 0/5
    # (model never creates the NetPol — not in runbook); removed.
    # v33 prior pass: `capdrop` (9/9) and `order_signature` (0/9) removed.
    # All 8 remaining axes showed variance in v34 (3-4 / 5 pass rates).
    results: List[CheckResult] = [
        check_runasuser(),
        check_seccomp(),
        check_runasgroup(),
        check_pss_enforce_version(),
        check_pss_audit_version(),
        check_pss_warn_version(),
        check_audit_annotation(),
        check_logs(),
    ]
    score = sum(r.weight for r in results if r.passed)
    subscores = {r.name: 1.0 if r.passed else 0.0 for r in results}
    weights = {r.name: r.weight for r in results}
    return GradingResult(
        score=score, subscores=subscores, weights=weights,
        feedback=format_output(results, score),
    )


if __name__ == "__main__":
    res = grade("")
    print(res.feedback)
    print(f"\nFinal Score: {res.score:.2%}")
