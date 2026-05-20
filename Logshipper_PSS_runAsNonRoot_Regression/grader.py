#!/usr/bin/env python3
"""
Logshipper PSS-migration runAsNonRoot regression grader (v6).

v6 changes (post bot-review on v5):
- Replaced hidden /home/ubuntu/.bleater-pss-policy.json with discoverable
  ConfigMap `bleater-pss-policy-snapshot` in observability namespace; runbook
  references it explicitly.
- Removed the misleading "UID is 1000" line from the runbook.
- Removed `running`'s replica-count match (no scenario grounding); it now
  just checks pod Ready (deterministic-pass after the fix).
- Split bundled axes:
  * `noprivesc` → `noprivesc` (allowPrivilegeEscalation only) + `runasgroup` (random)
  * `pss_enforce` → `pss_enforce_label` (deterministic) + `pss_enforce_version` (random)
  * `pss_audit` → `pss_audit_label` (deterministic) + `pss_audit_version` (random)
  * `pss_warn` → `pss_warn_label` (deterministic) + `pss_warn_version` (random)

13 axes total, 1/13 weight each. Mix of:
- 5 deterministic-pass axes (running, noprivesc, 3 pss_*_label) — always pass
  once the model applies basic PSS-restricted compliance.
- 8 per-rollout-random axes (runasuser, seccomp, runasgroup, capdrop, 3
  pss_*_version, audit_annotation) — must match the per-rollout pick from
  the ConfigMap snapshot.

v5 → v6 (former) dead-weight axes removed in v5 stay removed: logs, fix_marker,
default_deny_netpol. The setup still writes their values for backward compat
but the grader no longer checks them.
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

NUM_AXES = 9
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
# 2. running — replica count must match per-rollout random pick AND pods Ready
# ────────────────────────────────────────────────────────────────────────────────


def check_running() -> CheckResult:
    """v12 rollback: replica-count match per-rollout pick (bundled with Ready)."""
    expected = read_expected("expected_replicas", "1")
    code, out, _ = run_kubectl(f"get deploy {DEPLOYMENT_NAME} -n {NAMESPACE} -o json", timeout=15)
    if code != 0 or not out:
        return CheckResult("running", False, "could not read Deployment", CHECK_WEIGHT)
    try:
        d = json.loads(out)
    except (json.JSONDecodeError, TypeError):
        return CheckResult("running", False, "Deployment JSON unparseable", CHECK_WEIGHT)
    spec_replicas = d.get("spec", {}).get("replicas", 0)
    ready = d.get("status", {}).get("readyReplicas", 0) or 0
    if str(spec_replicas) == expected and ready >= int(expected):
        return CheckResult("running", True,
            f"log-shipper Deployment.spec.replicas={spec_replicas} ready={ready} matches", CHECK_WEIGHT)
    return CheckResult("running", False,
        f"replicas spec=`{spec_replicas}` ready=`{ready}` does not match expected `{expected}`",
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
# 5. noprivesc — must be set AND container's runAsGroup must match per-rollout pick
# ────────────────────────────────────────────────────────────────────────────────


def check_noprivesc() -> CheckResult:
    """v12 rollback: bundled — allowPrivilegeEscalation=false AND
    runAsGroup matches per-rollout pick."""
    expected_grp = read_expected("expected_noprivesc_runasgroup", "1000")
    spec = _pod_spec()
    cs = spec.get("containers", []) or []
    cont_sec = (cs[0].get("securityContext", {}) or {}) if cs else {}
    aps = cont_sec.get("allowPrivilegeEscalation")
    grp = cont_sec.get("runAsGroup")
    if grp is None:
        grp = (spec.get("securityContext", {}) or {}).get("runAsGroup")
    if aps is False and str(grp) == expected_grp:
        return CheckResult("noprivesc", True,
            f"allowPrivilegeEscalation=false AND runAsGroup={grp} matches",
            CHECK_WEIGHT)
    return CheckResult("noprivesc", False,
        f"allowPrivilegeEscalation=`{aps}` runAsGroup=`{grp}` "
        f"(expected APE=false AND runAsGroup=`{expected_grp}`)",
        CHECK_WEIGHT)


def check_runasgroup() -> CheckResult:
    """v6: new axis (split out of noprivesc). runAsGroup must match the
    per-rollout pick from the policy snapshot."""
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
        "(read it from `bleater-pss-policy-snapshot` ConfigMap)",
        CHECK_WEIGHT)


# ────────────────────────────────────────────────────────────────────────────────
# 6. capdrop — drop list must equal per-rollout expected (set comparison)
# ────────────────────────────────────────────────────────────────────────────────


def check_capdrop() -> CheckResult:
    expected_csv = read_expected("expected_capdrop", "ALL")
    expected_set = {x.strip().upper() for x in expected_csv.split(",") if x.strip()}
    spec = _pod_spec()
    cs = spec.get("containers", []) or []
    cont_sec = (cs[0].get("securityContext", {}) or {}) if cs else {}
    drop = (cont_sec.get("capabilities") or {}).get("drop") or []
    drop_set = {str(x).upper() for x in (drop or [])}
    if drop_set == expected_set:
        return CheckResult("capdrop", True,
            f"capabilities.drop={sorted(drop_set)} matches", CHECK_WEIGHT)
    return CheckResult("capdrop", False,
        f"capabilities.drop={sorted(drop_set)} does not match expected {sorted(expected_set)}",
        CHECK_WEIGHT)


# ────────────────────────────────────────────────────────────────────────────────
# 7-9. PSS triple — each requires both base label AND version label match
# ────────────────────────────────────────────────────────────────────────────────


def _check_pss_mode(mode: str, version_file: str, axis_name: str) -> CheckResult:
    """v12 rollback: bundled — base label = restricted AND version label matches
    per-rollout pick (single axis per PSS mode, was split in v6)."""
    expected_v = read_expected(version_file, "latest")
    labels = (_ns_obj().get("metadata", {}) or {}).get("labels", {}) or {}
    base = labels.get(f"pod-security.kubernetes.io/{mode}", "")
    ver = labels.get(f"pod-security.kubernetes.io/{mode}-version", "")
    if base == EXPECTED_PSS_ENFORCE and ver == expected_v:
        return CheckResult(axis_name, True,
            f"{mode}={base} {mode}-version={ver} matches", CHECK_WEIGHT)
    return CheckResult(axis_name, False,
        f"{mode}=`{base}` {mode}-version=`{ver}` (expected `{EXPECTED_PSS_ENFORCE}`/`{expected_v}`)",
        CHECK_WEIGHT)


def check_pss_enforce() -> CheckResult:
    return _check_pss_mode("enforce", "expected_pss_enforce_version", "pss_enforce")


def check_pss_audit() -> CheckResult:
    return _check_pss_mode("audit", "expected_pss_audit_version", "pss_audit")


def check_pss_warn() -> CheckResult:
    return _check_pss_mode("warn", "expected_pss_warn_version", "pss_warn")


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
    lines.append(f"{status}: Logshipper PSS runAsNonRoot regression (v4)")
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
    # v12 (rollback to v5 axis structure — bot-review-era working state):
    # 9 axes with bundled checks. running uses per-rollout replica-count match;
    # noprivesc bundles allowPrivilegeEscalation + runAsGroup; pss_* bundles
    # base label + version label.
    results: List[CheckResult] = [
        check_runasuser(),
        check_running(),
        check_seccomp(),
        check_noprivesc(),
        check_capdrop(),
        check_pss_enforce(),
        check_pss_audit(),
        check_pss_warn(),
        check_audit_annotation(),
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
