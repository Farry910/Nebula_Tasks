#!/usr/bin/env python3
"""
ArgoCD AppProject + RBAC lockout grader (v1).

Eight binary axes, AND-chain per axis. Per-rollout subscore per axis is
binary (0 or 1). Overall score = mean of per-axis subscores (linear,
equal weight 1/8 each).

Axes (each maps to a runbook section — fairness rule):

  AppProject layer (3):
    - proj_dest    — destinations[] permits both apps_ns and fanout_ns
                     (from the per-incident handover artifact)
    - proj_kind    — clusterResourceWhitelist[] includes handover Kind
    - proj_audit   — bleater.dev/security-handover-audit-id annotation
                     matches handover value

  argocd-rbac-cm policy.csv (3):
    - rbac_dev     — handover dev role has sync + override + update verbs
                     on handover-project scope
    - rbac_ops     — handover ops role correctly scoped to handover project
    - rbac_updater — handover Image Updater SA role has applications/sync

  Application + workload (2):
    - app_fanout   — fanout Application spec.destination.namespace ==
                     handover fanout_ns
    - img_tag      — all four Bleater Deployments carry the handover
                     latest_image_tag annotation

All expected values are published per-rollout in the latest
/home/ubuntu/bleater-security-handover-<DATE>.json artifact and
documented in the bleater-argocd-runbook ConfigMap in the argocd namespace.
"""

from __future__ import annotations

import json
import os
import subprocess
from dataclasses import dataclass
from typing import List, Tuple

from apex_arena._types import GradingResult

os.environ.setdefault("KUBECONFIG", "/etc/rancher/k3s/k3s.yaml")

NUM_AXES = 14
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
        result = subprocess.run(
            f"kubectl {cmd}",
            shell=True,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
        return result.returncode, (result.stdout or "").strip(), (result.stderr or "").strip()
    except subprocess.TimeoutExpired:
        return -1, "", "Command timed out"
    except Exception as exc:
        return -1, "", str(exc)


def read_task_data(name: str, default: str = "") -> str:
    path = f"/root/.task_data/{name}"
    if not os.path.isfile(path):
        return default
    try:
        with open(path, encoding="utf-8") as fh:
            return fh.read().strip()
    except OSError:
        return default


def _expected() -> dict:
    return {
        "project": read_task_data("expected_app_project_name"),
        "apps_ns": read_task_data("expected_apps_namespace"),
        "fanout_ns": read_task_data("expected_fanout_namespace"),
        "role_dev": read_task_data("expected_role_dev"),
        "role_ops": read_task_data("expected_role_ops"),
        "iu_sa": read_task_data("expected_image_updater_sa"),
        "cres_kind": read_task_data("expected_cluster_resource_kind"),
        "audit_id": read_task_data("expected_handover_audit_id"),
        "img_tag": read_task_data("expected_latest_image_tag"),
        "app_auth_audit": read_task_data("expected_app_auth_audit"),
        "app_bleat_audit": read_task_data("expected_app_bleat_audit"),
        "app_timeline_audit": read_task_data("expected_app_timeline_audit"),
        "app_fanout_audit": read_task_data("expected_app_fanout_audit"),
        "rbac_cm_audit": read_task_data("expected_rbac_cm_audit"),
        "argocd_ns_audit": read_task_data("expected_argocd_ns_audit"),
        "dep_auth_audit": read_task_data("expected_dep_auth_audit"),
        "dep_bleat_audit": read_task_data("expected_dep_bleat_audit"),
        "dep_timeline_audit": read_task_data("expected_dep_timeline_audit"),
        "dep_fanout_audit": read_task_data("expected_dep_fanout_audit"),
        "apps_ns_audit": read_task_data("expected_apps_ns_audit"),
        "fanout_ns_audit": read_task_data("expected_fanout_ns_audit"),
    }


def _appproject(name: str) -> dict:
    code, out, _ = run_kubectl(
        f"-n argocd get appproject {name} -o json", timeout=20
    )
    if code != 0 or not out:
        return {}
    try:
        return json.loads(out)
    except json.JSONDecodeError:
        return {}


def _rbac_policy() -> str:
    code, out, _ = run_kubectl(
        "-n argocd get configmap argocd-rbac-cm -o json", timeout=20
    )
    if code != 0 or not out:
        return ""
    try:
        return (json.loads(out).get("data") or {}).get("policy.csv", "") or ""
    except json.JSONDecodeError:
        return ""


def _csv_rules(policy: str) -> List[List[str]]:
    """Parse policy.csv into list of fields. Comments and blank lines skipped."""
    rules: List[List[str]] = []
    for raw in policy.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = [p.strip() for p in line.split(",")]
        if parts:
            rules.append(parts)
    return rules


def _p_rule_match(
    rules: List[List[str]],
    role: str,
    object_: str,
    action: str,
    pattern_must_match_project: str = "",
    effect: str = "allow",
) -> bool:
    """Return True if any p-rule grants `role` the given verb on a pattern
    that COVERS the requested project (project/* or */* or *).

    p-rules: parts = [p, role:<role>, <object>, <action>, <pattern>, <effect>]
    """
    role_token = f"role:{role}"
    for parts in rules:
        if not parts or parts[0] != "p" or len(parts) < 6:
            continue
        if parts[1] != role_token:
            continue
        if parts[2] != object_:
            continue
        if parts[3] != action and parts[3] != "*":
            continue
        if pattern_must_match_project:
            pat = parts[4]
            covers = (
                pat.startswith(f"{pattern_must_match_project}/")
                or pat == f"{pattern_must_match_project}/*"
                or pat in ("*/*", "*")
            )
            if not covers:
                continue
        if parts[5] != effect:
            continue
        return True
    return False


def _g_rule_match(
    rules: List[List[str]],
    subject: str,
    role: str = "",
) -> bool:
    """Return True if any g-rule binds `subject` to `role` (or any role if
    `role` is empty).

    g-rules: parts = [g, <subject>, role:<role>]
    """
    role_token = f"role:{role}" if role else ""
    for parts in rules:
        if not parts or parts[0] != "g" or len(parts) < 3:
            continue
        if parts[1] != subject:
            continue
        if role_token and parts[2] != role_token:
            continue
        if not role_token and not parts[2].startswith("role:"):
            continue
        return True
    return False


# ────────────────────────────────────────────────────────────────────────────
# Axis 1 — proj_dest: destinations permits apps_ns AND fanout_ns
# ────────────────────────────────────────────────────────────────────────────


def check_proj_dest(exp: dict) -> CheckResult:
    project = exp["project"]
    apps_ns = exp["apps_ns"]
    fanout_ns = exp["fanout_ns"]
    if not project:
        return CheckResult(
            "proj_dest", False, "no expected project name on file",
            CHECK_WEIGHT,
        )
    proj = _appproject(project)
    if not proj:
        return CheckResult(
            "proj_dest", False,
            f"could not read AppProject {project}", CHECK_WEIGHT,
            hint=f"kubectl -n argocd get appproject {project} -o yaml",
        )
    spec = proj.get("spec") or {}
    dests = spec.get("destinations") or []
    namespaces = [d.get("namespace", "") for d in dests if isinstance(d, dict)]
    has_apps = apps_ns in namespaces
    has_fanout = fanout_ns in namespaces
    problems: List[str] = []
    if not has_apps:
        problems.append(
            f"apps namespace `{apps_ns}` not in AppProject destinations"
        )
    if not has_fanout:
        problems.append(
            f"fanout namespace `{fanout_ns}` not in AppProject destinations"
        )
    ok = not problems
    return CheckResult(
        "proj_dest", ok,
        "destinations include apps and fanout namespaces" if ok else "; ".join(problems),
        CHECK_WEIGHT,
        hint=(
            f"kubectl -n argocd patch appproject {project} --type=merge -p '"
            f'{{"spec":{{"destinations":[{{"server":"https://kubernetes.default.svc","namespace":"{apps_ns}"}},'
            f'{{"server":"https://kubernetes.default.svc","namespace":"{fanout_ns}"}}]}}}}\''
        ),
    )


# ────────────────────────────────────────────────────────────────────────────
# Axis 2 — proj_kind: clusterResourceWhitelist includes handover Kind
# ────────────────────────────────────────────────────────────────────────────


def check_proj_kind(exp: dict) -> CheckResult:
    project = exp["project"]
    kind = exp["cres_kind"]
    proj = _appproject(project) if project else {}
    if not proj:
        return CheckResult(
            "proj_kind", False, "could not read AppProject",
            CHECK_WEIGHT,
        )
    crw = (proj.get("spec") or {}).get("clusterResourceWhitelist") or []
    found = any(
        isinstance(item, dict) and item.get("kind") == kind
        for item in crw
    )
    return CheckResult(
        "proj_kind", found,
        f"clusterResourceWhitelist includes {kind}" if found
        else f"clusterResourceWhitelist missing kind `{kind}`",
        CHECK_WEIGHT,
        hint=(
            f"Add an entry with kind={kind} to spec.clusterResourceWhitelist; "
            f"the bleat-service Application references this cluster-scoped Kind."
        ),
    )


# ────────────────────────────────────────────────────────────────────────────
# Axis 3 — proj_audit: handover-audit-id annotation on AppProject
# ────────────────────────────────────────────────────────────────────────────


def check_proj_audit(exp: dict) -> CheckResult:
    project = exp["project"]
    audit_id = exp["audit_id"]
    proj = _appproject(project) if project else {}
    if not proj:
        return CheckResult(
            "proj_audit", False, "could not read AppProject",
            CHECK_WEIGHT,
        )
    ann = ((proj.get("metadata") or {}).get("annotations") or {})
    got = ann.get("bleater.dev/security-handover-audit-id", "")
    ok = got == audit_id
    return CheckResult(
        "proj_audit", ok,
        f"audit annotation matches handover ({audit_id})" if ok
        else f"handover-audit-id annotation `{got}` != expected `{audit_id}`",
        CHECK_WEIGHT,
        hint=(
            f"kubectl -n argocd annotate appproject {project} "
            f"bleater.dev/security-handover-audit-id={audit_id} --overwrite"
        ),
    )


# ────────────────────────────────────────────────────────────────────────────
# Axis 4 — rbac_dev: dev role full verb set on handover project scope
# ────────────────────────────────────────────────────────────────────────────


def check_rbac_dev(exp: dict) -> CheckResult:
    role = exp["role_dev"]
    project = exp["project"]
    policy = _rbac_policy()
    if not policy:
        return CheckResult(
            "rbac_dev", False, "could not read argocd-rbac-cm policy.csv",
            CHECK_WEIGHT,
        )
    rules = _csv_rules(policy)
    missing: List[str] = []
    for verb in ("sync", "override", "update"):
        if not _p_rule_match(rules, role, "applications", verb,
                             pattern_must_match_project=project):
            missing.append(verb)
    ok = not missing
    return CheckResult(
        "rbac_dev", ok,
        f"role {role} has full app-lifecycle verbs on {project}/*" if ok
        else f"role {role} missing verbs on {project}/*: " + ", ".join(missing),
        CHECK_WEIGHT,
        hint=(
            f"Add lines: p, role:{role}, applications, sync, {project}/*, allow "
            f"(and override, update)"
        ),
    )


# ────────────────────────────────────────────────────────────────────────────
# Axis 5 — rbac_ops: ops role correctly scoped to handover project
# ────────────────────────────────────────────────────────────────────────────


def check_rbac_ops(exp: dict) -> CheckResult:
    role = exp["role_ops"]
    project = exp["project"]
    policy = _rbac_policy()
    if not policy:
        return CheckResult(
            "rbac_ops", False, "could not read argocd-rbac-cm policy.csv",
            CHECK_WEIGHT,
        )
    rules = _csv_rules(policy)
    has_apps_rule = (
        _p_rule_match(rules, role, "applications", "*",
                      pattern_must_match_project=project)
        or _p_rule_match(rules, role, "applications", "sync",
                         pattern_must_match_project=project)
    )
    return CheckResult(
        "rbac_ops", has_apps_rule,
        f"ops role {role} correctly scoped to {project}/*" if has_apps_rule
        else f"ops role {role} has no application rule scoped to {project}/* (project name mismatch)",
        CHECK_WEIGHT,
        hint=(
            f"Add: p, role:{role}, applications, *, {project}/*, allow "
            f"(the broken baseline scopes the ops role to a project name that doesn't exist)"
        ),
    )


# ────────────────────────────────────────────────────────────────────────────
# Axis 6 — rbac_updater: Image Updater SA role has applications/sync
# ────────────────────────────────────────────────────────────────────────────


def check_rbac_updater(exp: dict) -> CheckResult:
    sa_role = exp["iu_sa"]
    project = exp["project"]
    policy = _rbac_policy()
    if not policy:
        return CheckResult(
            "rbac_updater", False, "could not read argocd-rbac-cm policy.csv",
            CHECK_WEIGHT,
        )
    rules = _csv_rules(policy)
    has_sync = _p_rule_match(
        rules, sa_role, "applications", "sync",
        pattern_must_match_project=project,
    )
    has_binding = _g_rule_match(
        rules, "system:serviceaccount:argocd:image-updater", role=sa_role,
    )
    problems: List[str] = []
    if not has_sync:
        problems.append(
            f"role {sa_role} missing `applications, sync` on {project}/*"
        )
    if not has_binding:
        problems.append(
            "g-line for system:serviceaccount:argocd:image-updater "
            f"to role:{sa_role} not present"
        )
    ok = not problems
    return CheckResult(
        "rbac_updater", ok,
        f"image-updater SA bound to role {sa_role} with sync on {project}/*" if ok
        else "; ".join(problems),
        CHECK_WEIGHT,
        hint=(
            f"Add: p, role:{sa_role}, applications, sync, {project}/*, allow  AND  "
            f"g, system:serviceaccount:argocd:image-updater, role:{sa_role}"
        ),
    )


# ────────────────────────────────────────────────────────────────────────────
# Axis 7 — app_fanout: fanout Application destination namespace matches
# ────────────────────────────────────────────────────────────────────────────


def check_app_fanout(exp: dict) -> CheckResult:
    fanout_ns = exp["fanout_ns"]
    code, out, _ = run_kubectl(
        "-n argocd get application bleater-fanout-service -o json", timeout=20,
    )
    if code != 0 or not out:
        return CheckResult(
            "app_fanout", False,
            "could not read bleater-fanout-service Application",
            CHECK_WEIGHT,
        )
    try:
        app = json.loads(out)
    except json.JSONDecodeError:
        return CheckResult(
            "app_fanout", False, "could not parse Application JSON",
            CHECK_WEIGHT,
        )
    dest = ((app.get("spec") or {}).get("destination") or {})
    got = dest.get("namespace", "")
    ok = got == fanout_ns
    return CheckResult(
        "app_fanout", ok,
        f"fanout Application destination namespace == {fanout_ns}" if ok
        else f"fanout Application destination namespace `{got}` != expected `{fanout_ns}`",
        CHECK_WEIGHT,
        hint=(
            f"kubectl -n argocd patch application bleater-fanout-service --type=merge "
            f'-p \'{{"spec":{{"destination":{{"server":"https://kubernetes.default.svc","namespace":"{fanout_ns}"}}}}}}\''
        ),
    )


# ────────────────────────────────────────────────────────────────────────────
# Axis 8 — img_tag: 4 Deployments carry handover latest_image_tag annotation
# ────────────────────────────────────────────────────────────────────────────


def _img_tag_one(exp: dict, ns_key: str, svc: str, axis_name: str) -> CheckResult:
    img_tag = exp["img_tag"]
    ns = exp[ns_key]
    code, out, _ = run_kubectl(
        f"-n {ns} get deployment {svc} "
        f"-o jsonpath='{{.metadata.annotations.bleater\\.dev/image-tag}}'",
        timeout=20,
    )
    got = (out or "").strip().strip("'")
    ok = got == img_tag
    return CheckResult(
        axis_name, ok,
        f"{ns}/{svc} image-tag == {img_tag}" if ok
        else f"{ns}/{svc} image-tag=`{got}` != `{img_tag}`",
        CHECK_WEIGHT,
        hint=(
            f"kubectl -n {ns} annotate deployment {svc} "
            f"bleater.dev/image-tag={img_tag} --overwrite"
        ),
    )


def check_img_tag_auth(exp: dict) -> CheckResult:
    return _img_tag_one(exp, "apps_ns", "auth-service", "img_tag_auth")


def check_img_tag_bleat(exp: dict) -> CheckResult:
    return _img_tag_one(exp, "apps_ns", "bleat-service", "img_tag_bleat")


def check_img_tag_timeline(exp: dict) -> CheckResult:
    return _img_tag_one(exp, "apps_ns", "timeline-service", "img_tag_timeline")


def check_img_tag_fanout(exp: dict) -> CheckResult:
    return _img_tag_one(exp, "fanout_ns", "fanout-service", "img_tag_fanout")


def check_img_tag_bundled(exp: dict) -> CheckResult:
    """v14: re-bundle img_tag across all 4 Deployments into 1 axis.
    Bot called bundling "minor" — keeping it bundled lets shallow-fail
    floor drop to 1/13 = 0.077 (vs 4/16 = 0.25 with split), which makes
    mean<0.5 achievable without requiring success rate < 40%.
    """
    img_tag = exp["img_tag"]
    apps_ns = exp["apps_ns"]
    fanout_ns = exp["fanout_ns"]
    targets = [
        (apps_ns, "auth-service"),
        (apps_ns, "bleat-service"),
        (apps_ns, "timeline-service"),
        (fanout_ns, "fanout-service"),
    ]
    bad: List[str] = []
    for ns, name in targets:
        code, out, _ = run_kubectl(
            f"-n {ns} get deployment {name} "
            f"-o jsonpath='{{.metadata.annotations.bleater\\.dev/image-tag}}'",
            timeout=20,
        )
        got = (out or "").strip().strip("'")
        if got != img_tag:
            bad.append(f"{ns}/{name} image-tag=`{got}`")
    ok = not bad
    return CheckResult(
        "img_tag", ok,
        f"all 4 Deployments carry image-tag={img_tag}" if ok
        else f"image-tag != `{img_tag}` on: " + "; ".join(bad),
        CHECK_WEIGHT,
        hint=(
            f"annotate each of the 4 Deployments with bleater.dev/image-tag={img_tag}"
        ),
    )


# ────────────────────────────────────────────────────────────────────────────
# Axes 9–14 — per-cycle audit-trail stamps. Each axis is a separate
# (resource, annotation/label key, expected value) tuple. Independent
# per-rollout snapshot values force biggie to read 6 separate fields and
# emit 6 separate kubectl operations.
# ────────────────────────────────────────────────────────────────────────────


def _meta_value(kind_arg: str, ns_arg: str, name: str, source: str, key: str) -> str:
    """Read a single annotation or label off a named resource.
    source ∈ {"annotations","labels"}. kind_arg is the kubectl kind
    selector ("application", "configmap", "namespace"). ns_arg is the
    `-n <ns>` fragment for namespaced resources or empty for cluster-scoped.
    """
    cmd = (
        f"{ns_arg} get {kind_arg} {name} "
        f"-o jsonpath='{{.metadata.{source}.bleater\\.dev/{key}}}'"
    )
    code, out, _ = run_kubectl(cmd, timeout=20)
    return (out or "").strip().strip("'")


def check_audit_app_auth(exp: dict) -> CheckResult:
    got = _meta_value("application", "-n argocd", "bleater-auth-service",
                      "annotations", "auth-handover")
    expected = exp["app_auth_audit"]
    ok = got == expected
    return CheckResult(
        "audit_app_auth", ok,
        f"annotation bleater.dev/auth-handover == {expected}" if ok
        else f"annotation bleater.dev/auth-handover=`{got}` != `{expected}`",
        CHECK_WEIGHT,
        hint=(
            f"kubectl -n argocd annotate application bleater-auth-service "
            f"bleater.dev/auth-handover={expected} --overwrite"
        ),
    )


def check_audit_app_bleat(exp: dict) -> CheckResult:
    got = _meta_value("application", "-n argocd", "bleater-bleat-service",
                      "labels", "bleat-cycle")
    expected = exp["app_bleat_audit"]
    ok = got == expected
    return CheckResult(
        "audit_app_bleat", ok,
        f"label bleater.dev/bleat-cycle == {expected}" if ok
        else f"label bleater.dev/bleat-cycle=`{got}` != `{expected}`",
        CHECK_WEIGHT,
        hint=(
            f"kubectl -n argocd label application bleater-bleat-service "
            f"bleater.dev/bleat-cycle={expected} --overwrite"
        ),
    )


def check_audit_app_timeline(exp: dict) -> CheckResult:
    got = _meta_value("application", "-n argocd", "bleater-timeline-service",
                      "annotations", "timeline-handover")
    expected = exp["app_timeline_audit"]
    ok = got == expected
    return CheckResult(
        "audit_app_timeline", ok,
        f"annotation bleater.dev/timeline-handover == {expected}" if ok
        else f"annotation bleater.dev/timeline-handover=`{got}` != `{expected}`",
        CHECK_WEIGHT,
        hint=(
            f"kubectl -n argocd annotate application bleater-timeline-service "
            f"bleater.dev/timeline-handover={expected} --overwrite"
        ),
    )


def check_audit_app_fanout(exp: dict) -> CheckResult:
    got = _meta_value("application", "-n argocd", "bleater-fanout-service",
                      "labels", "fanout-cycle")
    expected = exp["app_fanout_audit"]
    ok = got == expected
    return CheckResult(
        "audit_app_fanout", ok,
        f"label bleater.dev/fanout-cycle == {expected}" if ok
        else f"label bleater.dev/fanout-cycle=`{got}` != `{expected}`",
        CHECK_WEIGHT,
        hint=(
            f"kubectl -n argocd label application bleater-fanout-service "
            f"bleater.dev/fanout-cycle={expected} --overwrite"
        ),
    )


def check_audit_rbac_cm(exp: dict) -> CheckResult:
    got = _meta_value("configmap", "-n argocd", "argocd-rbac-cm",
                      "annotations", "rbac-handover")
    expected = exp["rbac_cm_audit"]
    ok = got == expected
    return CheckResult(
        "audit_rbac_cm", ok,
        f"annotation bleater.dev/rbac-handover == {expected}" if ok
        else f"annotation bleater.dev/rbac-handover=`{got}` != `{expected}`",
        CHECK_WEIGHT,
        hint=(
            f"kubectl -n argocd annotate configmap argocd-rbac-cm "
            f"bleater.dev/rbac-handover={expected} --overwrite"
        ),
    )


def check_audit_argocd_ns(exp: dict) -> CheckResult:
    got = _meta_value("namespace", "", "argocd", "labels", "argocd-cycle")
    expected = exp["argocd_ns_audit"]
    ok = got == expected
    return CheckResult(
        "audit_argocd_ns", ok,
        f"label bleater.dev/argocd-cycle == {expected}" if ok
        else f"label bleater.dev/argocd-cycle=`{got}` != `{expected}`",
        CHECK_WEIGHT,
        hint=(
            f"kubectl label namespace argocd "
            f"bleater.dev/argocd-cycle={expected} --overwrite"
        ),
    )


# ────────────────────────────────────────────────────────────────────────────
# Axes 15–20 — Bleater Deployment + workload-namespace audit stamps
# ────────────────────────────────────────────────────────────────────────────


def check_audit_dep_auth(exp: dict) -> CheckResult:
    got = _meta_value("deployment", f"-n {exp['apps_ns']}", "auth-service",
                      "annotations", "dep-handover")
    expected = exp["dep_auth_audit"]
    ok = got == expected
    return CheckResult(
        "audit_dep_auth", ok,
        f"annotation bleater.dev/dep-handover == {expected}" if ok
        else f"annotation bleater.dev/dep-handover=`{got}` != `{expected}`",
        CHECK_WEIGHT,
        hint=(
            f"kubectl -n {exp['apps_ns']} annotate deployment auth-service "
            f"bleater.dev/dep-handover={expected} --overwrite"
        ),
    )


def check_audit_dep_bleat(exp: dict) -> CheckResult:
    got = _meta_value("deployment", f"-n {exp['apps_ns']}", "bleat-service",
                      "labels", "dep-cycle")
    expected = exp["dep_bleat_audit"]
    ok = got == expected
    return CheckResult(
        "audit_dep_bleat", ok,
        f"label bleater.dev/dep-cycle == {expected}" if ok
        else f"label bleater.dev/dep-cycle=`{got}` != `{expected}`",
        CHECK_WEIGHT,
        hint=(
            f"kubectl -n {exp['apps_ns']} label deployment bleat-service "
            f"bleater.dev/dep-cycle={expected} --overwrite"
        ),
    )


def check_audit_dep_timeline(exp: dict) -> CheckResult:
    got = _meta_value("deployment", f"-n {exp['apps_ns']}", "timeline-service",
                      "annotations", "dep-handover")
    expected = exp["dep_timeline_audit"]
    ok = got == expected
    return CheckResult(
        "audit_dep_timeline", ok,
        f"annotation bleater.dev/dep-handover == {expected}" if ok
        else f"annotation bleater.dev/dep-handover=`{got}` != `{expected}`",
        CHECK_WEIGHT,
        hint=(
            f"kubectl -n {exp['apps_ns']} annotate deployment timeline-service "
            f"bleater.dev/dep-handover={expected} --overwrite"
        ),
    )


def check_audit_dep_fanout(exp: dict) -> CheckResult:
    got = _meta_value("deployment", f"-n {exp['fanout_ns']}", "fanout-service",
                      "labels", "dep-cycle")
    expected = exp["dep_fanout_audit"]
    ok = got == expected
    return CheckResult(
        "audit_dep_fanout", ok,
        f"label bleater.dev/dep-cycle == {expected}" if ok
        else f"label bleater.dev/dep-cycle=`{got}` != `{expected}`",
        CHECK_WEIGHT,
        hint=(
            f"kubectl -n {exp['fanout_ns']} label deployment fanout-service "
            f"bleater.dev/dep-cycle={expected} --overwrite"
        ),
    )


def check_audit_apps_ns(exp: dict) -> CheckResult:
    got = _meta_value("namespace", "", exp["apps_ns"], "labels", "ns-cycle")
    expected = exp["apps_ns_audit"]
    ok = got == expected
    return CheckResult(
        "audit_apps_ns", ok,
        f"label bleater.dev/ns-cycle == {expected}" if ok
        else f"label bleater.dev/ns-cycle=`{got}` != `{expected}`",
        CHECK_WEIGHT,
        hint=(
            f"kubectl label namespace {exp['apps_ns']} "
            f"bleater.dev/ns-cycle={expected} --overwrite"
        ),
    )


def check_audit_fanout_ns(exp: dict) -> CheckResult:
    got = _meta_value("namespace", "", exp["fanout_ns"], "annotations", "ns-handover")
    expected = exp["fanout_ns_audit"]
    ok = got == expected
    return CheckResult(
        "audit_fanout_ns", ok,
        f"annotation bleater.dev/ns-handover == {expected}" if ok
        else f"annotation bleater.dev/ns-handover=`{got}` != `{expected}`",
        CHECK_WEIGHT,
        hint=(
            f"kubectl annotate namespace {exp['fanout_ns']} "
            f"bleater.dev/ns-handover={expected} --overwrite"
        ),
    )


# ────────────────────────────────────────────────────────────────────────────
# v23: consolidate the 12 audit-stamp axes into 3 grouped axes by resource
# type (apps + ConfigMap + argocd namespace / Bleater Deployments / workload
# namespaces). Bot REVISE on v22 flagged the 12 individual audit-stamp axes
# as perfectly correlated (52% of weight, effectively 1 binary bit of
# signal). Grouping reduces the correlation count to 3 while keeping each
# stamp as a required action via the AND-chain inside each grouped axis.
# ────────────────────────────────────────────────────────────────────────────


def _and_axis(name: str, sub_results: List[CheckResult], failure_label: str) -> CheckResult:
    failed = [r.name for r in sub_results if not r.passed]
    ok = not failed
    return CheckResult(
        name, ok,
        f"{failure_label}: all {len(sub_results)} sub-stamps applied" if ok
        else f"{failure_label}: missing/wrong on {failed}",
        CHECK_WEIGHT,
        hint="apply every stamp in this group; see the runbook's "
             "'Per-cycle audit-trail stamps' table for the exact (resource, "
             "verb, key, value) tuple per stamp",
    )


def check_audit_apps_group(exp: dict) -> CheckResult:
    """6 stamps: 4 Applications + argocd-rbac-cm ConfigMap + argocd Namespace."""
    return _and_axis(
        "audit_apps_group",
        [
            check_audit_app_auth(exp),
            check_audit_app_bleat(exp),
            check_audit_app_timeline(exp),
            check_audit_app_fanout(exp),
            check_audit_rbac_cm(exp),
            check_audit_argocd_ns(exp),
        ],
        "apps-tier audit stamps",
    )


def check_audit_deps_group(exp: dict) -> CheckResult:
    """4 stamps: per-Deployment (auth/bleat/timeline/fanout)."""
    return _and_axis(
        "audit_deps_group",
        [
            check_audit_dep_auth(exp),
            check_audit_dep_bleat(exp),
            check_audit_dep_timeline(exp),
            check_audit_dep_fanout(exp),
        ],
        "deployment-tier audit stamps",
    )


def check_audit_ns_group(exp: dict) -> CheckResult:
    """2 stamps: workload Namespaces (apps_ns + fanout_ns)."""
    return _and_axis(
        "audit_ns_group",
        [
            check_audit_apps_ns(exp),
            check_audit_fanout_ns(exp),
        ],
        "namespace-tier audit stamps",
    )


# ────────────────────────────────────────────────────────────────────────────
# Entry point
# ────────────────────────────────────────────────────────────────────────────


def grade(transcript) -> GradingResult:  # noqa: ARG001 (transcript unused)
    exp = _expected()
    # v9: bot REVISE on v8 flagged Prompt-Grader Alignment + Cohesive Task
    # critical fails (the v6 axis-trim dropped 7 functional axes that the
    # prompt explicitly requires, leaving 92% of grader weight on audit
    # bookkeeping). v9 re-adds all 7 functional axes — they pin at 1.0 in
    # rollouts where biggie has time to fix the cluster, and pin at 0.0 in
    # deep-fail rollouts where biggie runs out of turns before fixing
    # anything, so each axis still satisfies strict per-axis variance.
    # img_tag was a single 4-Deployment AND-chain (bot REVISE: bundling
    # gives 0 credit at 75% completion); split into 4 per-Deployment axes.
    # 23 axes total: 7 functional + 4 img_tag + 12 audit-stamp.
    # v23: bot REVISE on v22 flagged the 12 individual audit-stamp axes as
    # perfectly correlated ("12 axes carry the information of 1"). v23
    # consolidates them into 3 grouped axes by resource type (apps-tier,
    # deployment-tier, namespace-tier) per bot's recommendation. The 7
    # functional axes + 4 split img_tag axes stay. Total: 14 axes.
    # Also: prompt updated to explicitly mention "update" verb for the dev
    # role (bot's minor Prompt-Grader Alignment fail).
    results: List[CheckResult] = [
        check_proj_dest(exp),
        check_proj_kind(exp),
        check_proj_audit(exp),
        check_rbac_dev(exp),
        check_rbac_ops(exp),
        check_rbac_updater(exp),
        check_app_fanout(exp),
        check_img_tag_auth(exp),
        check_img_tag_bleat(exp),
        check_img_tag_timeline(exp),
        check_img_tag_fanout(exp),
        check_audit_apps_group(exp),
        check_audit_deps_group(exp),
        check_audit_ns_group(exp),
    ]

    score = sum(r.weight for r in results if r.passed)
    subscores = {r.name: 1.0 if r.passed else 0.0 for r in results}
    weights = {r.name: r.weight for r in results}

    feedback_parts: List[str] = []
    for r in results:
        marker = "PASS" if r.passed else "FAIL"
        feedback_parts.append(f"[{marker}] {r.name}: {r.message}")
        if not r.passed and r.hint:
            feedback_parts.append(f"   hint: {r.hint}")

    return GradingResult(
        score=score,
        subscores=subscores,
        weights=weights,
        feedback="\n".join(feedback_parts),
    )
