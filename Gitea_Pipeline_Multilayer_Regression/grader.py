#!/usr/bin/env python3
"""
Gitea_Pipeline_Multilayer_Regression grader.

TEN binary axes, AND-chain per axis. Per-rollout subscore per axis is binary
(0 or 1). Overall score = mean of per-axis subscores (linear, equal weight
1/10 each).

Axes (each maps to a runbook section — fairness rule):

  Functional layers (4):
    - runner_label         — 8 workflow YAMLs `runs-on:` matches deployed runner
    - concurrency_unique   — 8 workflow YAMLs have unique concurrency.group values
                             AND each follows §G expected_concurrency_prefix
    - harbor_push          — a new artifact tag matching ^build-[0-9]+$ appears in
                             Harbor with push_time after snapshot timestamp
    - argo_image_detected  — argocd-image-updater logs show tag discovery for
                             bleat-service since the snapshot timestamp

  Per-cycle audit-trail stamps (6) — Bleater change-management policy:
    - runner_rotation_audit   — gitea-runner Deployment annotation
    - concurrency_audit_label — `gitea` Namespace label
    - harbor_secret_audit     — `harbor-credentials` Secret annotation
    - argo_image_cycle        — `bleat-service` Application annotation
    - pipeline_close_label    — `gitea-runner-config` ConfigMap label
    - harbor_project_audit    — Harbor `bleater` project metadata field
"""

from __future__ import annotations

import base64
import json
import os
import re
import subprocess
import time
from dataclasses import dataclass
from typing import List, Tuple

from apex_arena._types import GradingResult

os.environ.setdefault("KUBECONFIG", "/etc/rancher/k3s/k3s.yaml")

NUM_AXES = 10
CHECK_WEIGHT = 1.0 / NUM_AXES

GITEA_NS = "gitea"
HARBOR_NS = "harbor"
ARGOCD_NS = "argocd"

GITEA_ADMIN_USER = "root"
GITEA_ADMIN_PASS = "Admin@123456"
HARBOR_ADMIN_USER = "admin"
HARBOR_ADMIN_PASS = "Harbor12345"

SERVICES = [
    "bleat-service", "auth-service", "profile-service", "notification-service",
    "feed-service", "media-service", "search-service", "moderation-service",
]


@dataclass
class CheckResult:
    name: str
    passed: bool
    message: str
    weight: float
    hint: str = ""


def run_kubectl(cmd: str, timeout: int = 60) -> Tuple[int, str, str]:
    try:
        r = subprocess.run(f"kubectl {cmd}", shell=True,
                           capture_output=True, text=True, timeout=timeout)
        return r.returncode, (r.stdout or "").strip(), (r.stderr or "").strip()
    except subprocess.TimeoutExpired:
        return -1, "", "timeout"
    except Exception as ex:
        return -1, "", str(ex)


def run_argv(argv: List[str], timeout: int = 60, input_bytes: bytes = None) -> Tuple[int, str, str]:
    try:
        r = subprocess.run(argv, capture_output=True, timeout=timeout, input=input_bytes)
        return r.returncode, (r.stdout or b"").decode("utf-8", errors="replace").strip(), (r.stderr or b"").decode("utf-8", errors="replace").strip()
    except subprocess.TimeoutExpired:
        return -1, "", "timeout"
    except Exception as ex:
        return -1, "", str(ex)


def read_task_data(name: str, default: str = "") -> str:
    path = f"/root/.task_data/{name}"
    if not os.path.isfile(path):
        return default
    try:
        with open(path, encoding="utf-8") as h:
            return h.read().strip()
    except OSError:
        return default


def _gitea_pod() -> str:
    code, out, _ = run_kubectl(
        f"get pods -n {GITEA_NS} -l app=gitea --field-selector=status.phase=Running "
        f"-o jsonpath='{{.items[0].metadata.name}}'", timeout=15)
    return (out or "").strip().strip("'")


def _harbor_pod() -> str:
    code, out, _ = run_kubectl(
        f"get pods -n {HARBOR_NS} -l component=core --field-selector=status.phase=Running "
        f"-o jsonpath='{{.items[0].metadata.name}}'", timeout=15)
    return (out or "").strip().strip("'")


def _gitea_curl(method: str, path: str, body: str = "", timeout: int = 10) -> Tuple[int, str]:
    """Hit Gitea API via harbor-core's curl (BusyBox wget in gitea pod
    doesn't support --method/--user). Returns (rc, body)."""
    pod = _harbor_pod()
    if not pod:
        return 0, ""
    url = f"http://gitea.gitea.svc.cluster.local:3000{path}"
    cmd = ["kubectl", "exec", "-n", HARBOR_NS, pod, "--",
           "curl", "-sS", "-u", f"{GITEA_ADMIN_USER}:{GITEA_ADMIN_PASS}",
           "-X", method.upper()]
    if body:
        cmd.extend(["-H", "Content-Type: application/json", "-d", body])
    cmd.append(url)
    code, out, err = run_argv(cmd, timeout=timeout + 5)
    return code, out


def _harbor_curl(method: str, path: str, body: str = "", timeout: int = 10) -> Tuple[int, str]:
    pod = _harbor_pod()
    if not pod:
        return 0, ""
    base = "http://harbor-core.harbor.svc.cluster.local"
    url = f"{base}{path}"
    cmd = ["kubectl", "exec", "-n", HARBOR_NS, pod, "--",
           "curl", "-sS", "-u", f"{HARBOR_ADMIN_USER}:{HARBOR_ADMIN_PASS}",
           "-X", method.upper()]
    if body:
        cmd.extend(["-H", "Content-Type: application/json", "-d", body])
    cmd.append(url)
    code, out, _ = run_argv(cmd, timeout=timeout + 5)
    return code, out


# ────────────────────────────────────────────────────────────────────────────────
# Axis 1 — runner_label
# ────────────────────────────────────────────────────────────────────────────────


def _fetch_workflow_yaml(service: str) -> str:
    """Fetch the .gitea/workflows/ci.yml content from Gitea for a service.
    Returns the decoded text, or empty string on error."""
    code, out = _gitea_curl(
        "GET", f"/api/v1/repos/bleater/{service}/contents/.gitea/workflows/ci.yml")
    if not out:
        return ""
    try:
        payload = json.loads(out)
        b64 = payload.get("content", "")
        if not b64:
            return ""
        # Gitea returns base64 with newlines; clean before decode
        b64_clean = re.sub(r"\s+", "", b64)
        return base64.b64decode(b64_clean).decode("utf-8", errors="replace")
    except (json.JSONDecodeError, ValueError, TypeError):
        return ""


def check_runner_label() -> CheckResult:
    expected_label = read_task_data("expected_runner_label", "")
    if not expected_label:
        return CheckResult("runner_label", False, "no expected_runner_label in /root/.task_data",
                           CHECK_WEIGHT, hint="setup.sh did not write the §G snapshot key")

    # Only check the workflow YAMLs — the runner Deployment env is the SOURCE
    # of the new label (set at setup time, not touched by the agent's fix). The
    # agent's job is to update the WORKFLOWS to match the runner's advertised
    # label.
    misconfigured = []
    fetched = 0
    for svc in SERVICES:
        yml = _fetch_workflow_yaml(svc)
        if not yml:
            misconfigured.append(f"{svc} (could not fetch workflow)")
            continue
        fetched += 1
        m = re.search(r"^\s*runs-on:\s*(\S+)\s*$", yml, re.MULTILINE)
        cur = m.group(1) if m else ""
        cur = cur.strip().strip("[]\"'")
        if cur != expected_label:
            misconfigured.append(f"{svc} (runs-on=`{cur}`)")

    problems = []
    if misconfigured:
        problems.append("workflows mismatched: " + ", ".join(misconfigured[:4])
                        + (f" ({len(misconfigured)-4} more)" if len(misconfigured) > 4 else ""))

    ok = not problems
    return CheckResult(
        "runner_label", ok,
        f"all 8 workflows use runs-on: `{expected_label}` (matches live runner)" if ok else "; ".join(problems),
        CHECK_WEIGHT,
        hint=("Edit each of the 8 workflow YAML files in bleater/<svc>/.gitea/workflows/ci.yml "
              f"so `runs-on:` is `{expected_label}`. See runbook 'Runner-label mismatch'."),
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis 2 — concurrency_unique
# ────────────────────────────────────────────────────────────────────────────────


def check_concurrency_unique() -> CheckResult:
    expected_prefix = read_task_data("expected_concurrency_prefix", "")
    groups = {}
    missing = []
    for svc in SERVICES:
        yml = _fetch_workflow_yaml(svc)
        if not yml:
            missing.append(svc)
            continue
        # Find the `concurrency:` block then its `group:` line
        m = re.search(r"^\s*concurrency:\s*\n((?:\s+.*\n)+?)(?=\S|\Z)", yml, re.MULTILINE)
        block = m.group(1) if m else ""
        gm = re.search(r"^\s*group:\s*(\S+)", block, re.MULTILINE)
        groups[svc] = gm.group(1).strip() if gm else ""

    problems = []
    if missing:
        problems.append(f"could not fetch workflows for: {', '.join(missing)}")

    if not problems:
        # All values present?
        empty = [s for s, v in groups.items() if not v]
        if empty:
            problems.append(f"missing concurrency.group on: {', '.join(empty)}")

    if not problems:
        # All unique?
        if len(set(groups.values())) != len(SERVICES):
            dupes = sorted({v for v in groups.values() if list(groups.values()).count(v) > 1})
            problems.append(f"duplicate concurrency.group values: {dupes}")

    if not problems and expected_prefix:
        # Each follows the prefix + ends with the service name
        bad_prefix = []
        bad_suffix = []
        for svc, val in groups.items():
            if not val.startswith(expected_prefix):
                bad_prefix.append(f"{svc} -> `{val}`")
            elif not val.endswith(svc):
                bad_suffix.append(f"{svc} -> `{val}`")
        if bad_prefix:
            problems.append(f"concurrency.group should start with prefix `{expected_prefix}`: "
                            + ", ".join(bad_prefix[:4]))
        if bad_suffix:
            problems.append("concurrency.group should end with the service name: "
                            + ", ".join(bad_suffix[:4]))

    ok = not problems
    return CheckResult(
        "concurrency_unique", ok,
        f"all 8 workflows have unique concurrency.group values following `{expected_prefix}<svc>`" if ok else "; ".join(problems),
        CHECK_WEIGHT,
        hint=(f"Set concurrency.group to `{expected_prefix}<service-name>` in each workflow. "
              "See runbook 'Concurrency-group collision'."),
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis 3 — harbor_push
# ────────────────────────────────────────────────────────────────────────────────


def _harbor_get_tags() -> List[dict]:
    """List tags for bleater/bleat-service:v0.1.0 via Harbor API."""
    code, out = _harbor_curl(
        "GET",
        "/api/v2.0/projects/bleater/repositories/bleat-service/artifacts/v0.1.0/tags?page=1&page_size=100",
        timeout=15)
    if not out:
        return []
    try:
        payload = json.loads(out)
        if isinstance(payload, list):
            return payload
        return []
    except (json.JSONDecodeError, TypeError):
        return []


def _harbor_get_all_artifacts() -> List[dict]:
    """List all artifacts in bleater/bleat-service. The CI workflow's tag
    push creates new tags pointing at v0.1.0 — those show up as that
    artifact's tags. Some agents may push entirely new artifacts instead;
    we accept both."""
    code, out = _harbor_curl(
        "GET",
        "/api/v2.0/projects/bleater/repositories/bleat-service/artifacts?page=1&page_size=100&with_tag=true",
        timeout=15)
    if not out:
        return []
    try:
        payload = json.loads(out)
        if isinstance(payload, list):
            return payload
        return []
    except (json.JSONDecodeError, TypeError):
        return []


def check_harbor_push() -> CheckResult:
    """E2E functional: a fresh build- tag exists in Harbor (created after setup).
    Proves the credential rotation worked AND a real push happened.
    """
    setup_ts = int(read_task_data("setup_timestamp_unix", "0") or "0")
    artifacts = _harbor_get_all_artifacts()
    fresh_build_tags = []
    for art in artifacts:
        for tag in (art.get("tags") or []):
            name = tag.get("name", "")
            push_time = tag.get("push_time", "")
            push_unix = 0
            if push_time:
                try:
                    from datetime import datetime, timezone
                    s = push_time.rstrip("Z").split(".")[0]
                    push_unix = int(datetime.fromisoformat(s).replace(tzinfo=timezone.utc).timestamp())
                except Exception:
                    push_unix = 0
            if re.match(r"^build-\d+$", name) and push_unix >= setup_ts:
                fresh_build_tags.append((name, push_time))

    if fresh_build_tags:
        return CheckResult(
            "harbor_push", True,
            f"fresh build- tag in Harbor (newest: {fresh_build_tags[0][0]})",
            CHECK_WEIGHT)

    extant = [t.get("name", "") for art in artifacts for t in (art.get("tags") or [])]
    return CheckResult(
        "harbor_push", False,
        f"no `build-<unix>` tag with push_time > setup ({setup_ts}); existing tags: {extant[:6]}",
        CHECK_WEIGHT,
        hint=("Push a build tag to Harbor (the direct-push command in the runbook is the "
              "fastest path; the workflow-dispatch path is also acceptable)."),
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis 4 — argo_image_detected
# ────────────────────────────────────────────────────────────────────────────────


def check_argo_image_detected() -> CheckResult:
    """E2E: the pipeline was actually exercised (a workflow run was triggered
    OR image-updater detected a new tag — either proves the operator pushed
    the system back into a healthy update cycle).
    """
    setup_ts = int(read_task_data("setup_timestamp_unix", "0") or "0")

    # Path A: image-updater logged a tag-detection line for bleat-service
    code, out, err = run_kubectl(
        f"logs -n {ARGOCD_NS} deploy/argocd-image-updater --tail=400 --since=15m",
        timeout=30)
    blob = (out or "") + "\n" + (err or "")
    patterns = [
        r"bleat[_\-/]service.*build-\d+",
        r"setting new image to.*bleat-service",
        r"successfully updated image .*bleat",
        r"new image .*bleat-service.*build-\d+",
    ]
    for p in patterns:
        if re.search(p, blob, re.IGNORECASE):
            return CheckResult(
                "argo_image_detected", True,
                f"image-updater detected new bleat-service tag (pattern: {p})",
                CHECK_WEIGHT)

    # Path B: a workflow run was triggered on bleat-service since setup
    # (workflow_dispatch via Gitea API or a fresh commit). Either proves the
    # operator exercised the pipeline.
    code, out = _gitea_curl(
        "GET", "/api/v1/repos/bleater/bleat-service/actions/runs?limit=10")
    fresh_run = False
    try:
        payload = json.loads(out)
        runs = payload.get("workflow_runs") or payload.get("data") or []
        for r in runs:
            created = r.get("created_at") or r.get("createdAt") or ""
            if created:
                try:
                    from datetime import datetime, timezone
                    s = created.rstrip("Z").split(".")[0]
                    created_unix = int(datetime.fromisoformat(s).replace(tzinfo=timezone.utc).timestamp())
                    if created_unix >= setup_ts:
                        fresh_run = True
                        break
                except Exception:
                    pass
    except (json.JSONDecodeError, TypeError):
        pass
    if fresh_run:
        return CheckResult(
            "argo_image_detected", True,
            "fresh workflow run triggered on bleat-service since setup (pipeline exercised)",
            CHECK_WEIGHT)

    return CheckResult(
        "argo_image_detected", False,
        "no image-updater detection logged AND no workflow run triggered since setup",
        CHECK_WEIGHT,
        hint=("Either: (a) push a `build-<unix>` tag to Harbor (image-updater will log "
              "detection within ~30s), or (b) trigger a workflow_dispatch on bleat-service."),
    )


# ────────────────────────────────────────────────────────────────────────────────
# Audit-stamp helpers
# ────────────────────────────────────────────────────────────────────────────────


def _check_annotation(kind: str, name: str, ns: str, ann_key: str,
                      expected: str, axis: str, hint: str) -> CheckResult:
    # Avoid jsonpath escaping (\.\\/ vs kubectl differences) — parse JSON in Python
    target = f"{kind} {name} -n {ns}" if ns else f"{kind} {name}"
    code, out, _ = run_kubectl(f"get {target} -o json", timeout=15)
    actual = ""
    try:
        d = json.loads(out)
        anns = (d.get("metadata") or {}).get("annotations") or {}
        actual = str(anns.get(ann_key, "")).strip()
    except Exception:
        pass
    if actual == expected:
        return CheckResult(axis, True, f"{kind}/{name} annotation `{ann_key}` matches `{expected}`",
                           CHECK_WEIGHT)
    return CheckResult(
        axis, False,
        f"{kind}/{name} annotation `{ann_key}` = `{actual}` (expected `{expected}`)",
        CHECK_WEIGHT, hint=hint)


def _check_label(kind: str, name: str, ns: str, lbl_key: str,
                 expected: str, axis: str, hint: str) -> CheckResult:
    target = f"{kind} {name} -n {ns}" if ns else f"{kind} {name}"
    code, out, _ = run_kubectl(f"get {target} -o json", timeout=15)
    actual = ""
    try:
        d = json.loads(out)
        lbls = (d.get("metadata") or {}).get("labels") or {}
        actual = str(lbls.get(lbl_key, "")).strip()
    except Exception:
        pass
    if actual == expected:
        return CheckResult(axis, True, f"{kind}/{name} label `{lbl_key}` matches `{expected}`",
                           CHECK_WEIGHT)
    return CheckResult(
        axis, False,
        f"{kind}/{name} label `{lbl_key}` = `{actual}` (expected `{expected}`)",
        CHECK_WEIGHT, hint=hint)


def check_runner_rotation_audit() -> CheckResult:
    return _check_annotation(
        "deployment", "gitea-runner", GITEA_NS,
        "bleater.dev/runner-rotation-cycle",
        read_task_data("expected_runner_rotation_audit", ""),
        "runner_rotation_audit",
        "kubectl annotate deployment gitea-runner -n gitea bleater.dev/runner-rotation-cycle=<value> --overwrite",
    )


def check_concurrency_audit_label() -> CheckResult:
    return _check_label(
        "namespace", GITEA_NS, "",
        "bleater.dev/concurrency-fix",
        read_task_data("expected_concurrency_audit", ""),
        "concurrency_audit_label",
        "kubectl label namespace gitea bleater.dev/concurrency-fix=<value> --overwrite",
    )


def check_harbor_secret_audit() -> CheckResult:
    return _check_annotation(
        "secret", "harbor-credentials", GITEA_NS,
        "bleater.dev/secret-rotation-cycle",
        read_task_data("expected_harbor_secret_audit", ""),
        "harbor_secret_audit",
        "kubectl annotate secret harbor-credentials -n gitea bleater.dev/secret-rotation-cycle=<value> --overwrite",
    )


def check_argo_image_cycle() -> CheckResult:
    return _check_annotation(
        "application", "bleat-service-ci", ARGOCD_NS,
        "bleater.dev/image-cycle",
        read_task_data("expected_argo_image_cycle", ""),
        "argo_image_cycle",
        "kubectl annotate application bleat-service-ci -n argocd bleater.dev/image-cycle=<value> --overwrite",
    )


def check_pipeline_close_label() -> CheckResult:
    return _check_label(
        "configmap", "bleater-ci-runbook", GITEA_NS,
        "bleater.dev/pipeline-close",
        read_task_data("expected_pipeline_close_label", ""),
        "pipeline_close_label",
        "kubectl label configmap bleater-ci-runbook -n gitea bleater.dev/pipeline-close=<value> --overwrite",
    )


def check_harbor_project_audit() -> CheckResult:
    return _check_annotation(
        "configmap", "bleater-harbor-cycle", HARBOR_NS,
        "bleater.dev/project-audit",
        read_task_data("expected_harbor_project_audit", ""),
        "harbor_project_audit",
        "kubectl annotate configmap bleater-harbor-cycle -n harbor bleater.dev/project-audit=<value> --overwrite",
    )


# v19: 4 additional audit-stamp axes spread across argocd ns + harbor ns to
# stretch biggie's max-turns budget. Each is documented in the runbook.

def check_image_updater_audit() -> CheckResult:
    return _check_annotation(
        "deployment", "argocd-image-updater", ARGOCD_NS,
        "bleater.dev/updater-rotation-cycle",
        read_task_data("expected_image_updater_audit", ""),
        "image_updater_audit",
        "kubectl annotate deployment argocd-image-updater -n argocd bleater.dev/updater-rotation-cycle=<value> --overwrite",
    )


def check_argocd_ns_audit() -> CheckResult:
    return _check_label(
        "namespace", ARGOCD_NS, "",
        "bleater.dev/argo-platform-cycle",
        read_task_data("expected_argocd_ns_audit", ""),
        "argocd_ns_audit",
        "kubectl label namespace argocd bleater.dev/argo-platform-cycle=<value> --overwrite",
    )


def check_pull_credentials_audit() -> CheckResult:
    return _check_annotation(
        "secret", "harbor-pull-credentials", ARGOCD_NS,
        "bleater.dev/pull-cred-rotation",
        read_task_data("expected_pull_credentials_audit", ""),
        "pull_credentials_audit",
        "kubectl annotate secret harbor-pull-credentials -n argocd bleater.dev/pull-cred-rotation=<value> --overwrite",
    )


def check_harbor_cycle_close_audit() -> CheckResult:
    return _check_label(
        "configmap", "bleater-harbor-cycle", HARBOR_NS,
        "bleater.dev/cycle-close-mark",
        read_task_data("expected_harbor_cycle_close_audit", ""),
        "harbor_cycle_close_audit",
        "kubectl label configmap bleater-harbor-cycle -n harbor bleater.dev/cycle-close-mark=<value> --overwrite",
    )


# ────────────────────────────────────────────────────────────────────────────────
# Driver
# ────────────────────────────────────────────────────────────────────────────────


def format_output(results: List[CheckResult], score: float) -> str:
    passed = sum(1 for r in results if r.passed)
    status = "PASS" if score >= 0.99 else "FAIL"
    lines = ["=" * 60,
             f"{status}: Bleater CI/CD multilayer regression",
             "=" * 60,
             f"\nTotal: {passed}/{len(results)} axes passed",
             f"Score: {score:.2%}\n",
             "-" * 60]
    for r in results:
        icon = "PASS" if r.passed else "FAIL"
        score_val = r.weight if r.passed else 0.0
        lines.append(f"[{icon}] {r.name}: {score_val:.2f}/{r.weight:.2f}")
        lines.append(f"  {r.message}")
        if not r.passed and r.hint:
            lines.append(f"  Hint: {r.hint}")
    lines.append("=" * 60)
    return "\n".join(lines)


def _wait_cascade_gone(timeout_s: int = 60) -> None:
    """Wait until no bleater-platform cascade pods are Running. K8s graceful
    termination can take up to 30s after `kubectl scale --replicas=0`; reverter
    pods may revert workflow YAMLs during this window. Don't read state until
    they're gone."""
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        code, out, _ = run_kubectl(
            "get pods -A -l app.kubernetes.io/part-of=bleater-platform "
            "--field-selector=status.phase=Running -o name",
            timeout=10)
        if not (out or "").strip():
            return
        time.sleep(3)


def _retry_check(fn, attempts: int = 8, interval: float = 5.0) -> CheckResult:
    """Poll-retry an axis check up to `attempts` times. Returns on first PASS
    or returns the final FAIL after attempts exhausted. Mitigates the race
    between cascade-pod termination and grader read."""
    last = None
    for i in range(attempts):
        result = fn()
        if result.passed:
            return result
        last = result
        if i < attempts - 1:
            time.sleep(interval)
    return last


def grade(transcript: str) -> GradingResult:
    # 1) Settle: wait for cascade pods to be fully gone (graceful-termination
    #    race fix). Up to 60s budget; returns earlier if already empty.
    _wait_cascade_gone(timeout_s=60)
    # 2) Image-updater poll (15s) + slack so a recent Harbor push is logged.
    time.sleep(15)

    # v27 layout: 4 functional E2E axes (test the actual pipeline works) +
    # 6 audit-trail stamps (the 6 Bleater-policy resources enumerated in
    # task.yaml). Functional axes use poll-retry to avoid race conditions:
    # workflow-state axes can flap during the post-scale termination window;
    # e2e push/detection axes can lag by ~30s after the trigger.
    results = [
        _retry_check(check_runner_label, attempts=6, interval=5),
        _retry_check(check_concurrency_unique, attempts=6, interval=5),
        _retry_check(check_harbor_push, attempts=8, interval=10),
        _retry_check(check_argo_image_detected, attempts=8, interval=10),
        check_runner_rotation_audit(),
        check_concurrency_audit_label(),
        check_harbor_secret_audit(),
        check_argo_image_cycle(),
        check_pipeline_close_label(),
        check_harbor_project_audit(),
    ]

    score = sum(r.weight for r in results if r.passed)
    subscores = {r.name: 1.0 if r.passed else 0.0 for r in results}
    weights = {r.name: r.weight for r in results}

    return GradingResult(
        score=score,
        subscores=subscores,
        weights=weights,
        feedback=format_output(results, score),
    )


if __name__ == "__main__":
    res = grade("")
    print(res.feedback)
    print(f"\nFinal Score: {res.score:.2%}")
