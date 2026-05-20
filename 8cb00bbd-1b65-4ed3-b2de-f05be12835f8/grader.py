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
    - runner_rotation_audit   — act-runner Deployment annotation
    - concurrency_audit_label — `gitea` Namespace label
    - harbor_secret_audit     — `harbor-credentials` Secret annotation
    - argo_image_cycle        — `bleat-service` Application annotation
    - pipeline_close_label    — `act-runner-config` ConfigMap label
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

GITEA_ADMIN_USER = "bleater-admin"
GITEA_ADMIN_PASS = "BleaterAdmin12345!"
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
        f"get pods -n {HARBOR_NS} -l app=harbor-core --field-selector=status.phase=Running "
        f"-o jsonpath='{{.items[0].metadata.name}}'", timeout=15)
    return (out or "").strip().strip("'")


def _gitea_curl(method: str, path: str, body: str = "", timeout: int = 20) -> Tuple[int, str]:
    """Run a curl against Gitea API from inside the gitea pod (avoids needing
    Gitea exposed outside the cluster). Returns (http_code, body)."""
    pod = _gitea_pod()
    if not pod:
        return 0, ""
    base = "http://127.0.0.1:3000"
    url = f"{base}{path}"
    cmd = ["kubectl", "exec", "-n", GITEA_NS, pod, "--",
           "wget", "-q", "-O-", "--tries=1", f"--timeout={timeout}",
           f"--user={GITEA_ADMIN_USER}", f"--password={GITEA_ADMIN_PASS}"]
    if method.upper() == "GET":
        cmd.append(url)
    else:
        cmd.extend([f"--method={method.upper()}",
                    "--header=Content-Type: application/json",
                    f"--body-data={body}", url])
    code, out, err = run_argv(cmd, timeout=timeout + 5)
    return code, out


def _harbor_curl(method: str, path: str, body: str = "", timeout: int = 20) -> Tuple[int, str]:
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

    # 1) Live runner Deployment must carry the expected label in GITEA_RUNNER_LABELS
    code, out, _ = run_kubectl(
        f"get deploy act-runner -n {GITEA_NS} -o json", timeout=15)
    runner_env = ""
    try:
        d = json.loads(out)
        for c in d.get("spec", {}).get("template", {}).get("spec", {}).get("containers", []):
            for e in c.get("env", []) or []:
                if e.get("name") == "GITEA_RUNNER_LABELS":
                    runner_env = str(e.get("value", ""))
                    break
    except (json.JSONDecodeError, TypeError):
        pass
    runner_has = expected_label in runner_env

    # 2) All 8 workflow YAMLs reference `runs-on: <expected_label>`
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
        # Accept either bare label or array form ["label"]
        cur = cur.strip().strip("[]\"'")
        if cur != expected_label:
            misconfigured.append(f"{svc} (runs-on=`{cur}`)")

    problems = []
    if not runner_has:
        problems.append(f"act-runner GITEA_RUNNER_LABELS=`{runner_env}` does not include `{expected_label}`")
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
    setup_ts = int(read_task_data("setup_timestamp_unix", "0") or "0")
    artifacts = _harbor_get_all_artifacts()
    # Collect tags across artifacts
    fresh_build_tags = []
    for art in artifacts:
        for tag in (art.get("tags") or []):
            name = tag.get("name", "")
            push_time = tag.get("push_time", "")
            # push_time format e.g. "2026-05-19T10:23:11.123Z"; parse to unix.
            push_unix = 0
            if push_time:
                try:
                    # naive parse: strip Z, take first 19 chars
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
            f"found {len(fresh_build_tags)} fresh build- tags in bleater/bleat-service (newest: {fresh_build_tags[0][0]})",
            CHECK_WEIGHT)

    # No fresh tag found
    extant = [t.get("name", "") for art in artifacts for t in (art.get("tags") or [])]
    return CheckResult(
        "harbor_push", False,
        f"no `build-<unix>` tag with push_time > setup ({setup_ts}) found; existing tags: {extant[:6]}",
        CHECK_WEIGHT,
        hint=("Trigger a fresh workflow run on bleater/bleat-service (workflow_dispatch via Gitea API or push a commit). "
              "After it completes, /api/v2.0/projects/bleater/repositories/bleat-service/artifacts/v0.1.0/tags should "
              "contain a new tag matching ^build-[0-9]+$."),
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis 4 — argo_image_detected
# ────────────────────────────────────────────────────────────────────────────────


def check_argo_image_detected() -> CheckResult:
    code, out, err = run_kubectl(
        f"logs -n {ARGOCD_NS} deploy/argocd-image-updater --tail=400 --since=15m",
        timeout=30)
    blob = (out or "") + "\n" + (err or "")
    # image-updater log lines:
    #   "Setting new image to harbor-core.../bleater/bleat-service:build-..."
    #   "Successfully updated image 'bleat=...:build-...'"
    #   "Found update strategy 'newest-build'"
    if not blob.strip():
        return CheckResult(
            "argo_image_detected", False,
            "argocd-image-updater logs empty in last 15m",
            CHECK_WEIGHT,
            hint="Image-updater polls every 60s; after Harbor push, wait ~90s then check logs.",
        )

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

    # Fallback: did image-updater at least PROCESS the bleat-service application?
    if re.search(r"processing application.*bleat-service", blob, re.IGNORECASE) and \
       re.search(r"bleat[_\-/]service.*?(considering|polling|inspecting)", blob, re.IGNORECASE):
        # Found processing but no new image — partial credit not given, this is binary
        pass

    return CheckResult(
        "argo_image_detected", False,
        "image-updater logs don't contain a bleat-service new-tag-discovery line",
        CHECK_WEIGHT,
        hint=("After a successful Harbor push, image-updater needs one 60s tick to detect. "
              "Inspect with: kubectl logs -n argocd deploy/argocd-image-updater --tail=200"),
    )


# ────────────────────────────────────────────────────────────────────────────────
# Audit-stamp helpers
# ────────────────────────────────────────────────────────────────────────────────


def _check_annotation(kind: str, name: str, ns: str, ann_key: str,
                      expected: str, axis: str, hint: str) -> CheckResult:
    # Escape dots in jsonpath
    jp = ann_key.replace(".", "\\.").replace("/", "\\/")
    code, out, err = run_kubectl(
        f"get {kind} {name} -n {ns} -o jsonpath='{{.metadata.annotations.{jp}}}'",
        timeout=15)
    actual = (out or "").strip().strip("'")
    if actual == expected:
        return CheckResult(axis, True, f"{kind}/{name} annotation `{ann_key}` matches `{expected}`",
                           CHECK_WEIGHT)
    return CheckResult(
        axis, False,
        f"{kind}/{name} annotation `{ann_key}` = `{actual}` (expected `{expected}`)",
        CHECK_WEIGHT, hint=hint)


def _check_label(kind: str, name: str, ns: str, lbl_key: str,
                 expected: str, axis: str, hint: str) -> CheckResult:
    jp = lbl_key.replace(".", "\\.").replace("/", "\\/")
    if ns:
        target = f"{kind} {name} -n {ns}"
    else:
        target = f"{kind} {name}"
    code, out, _ = run_kubectl(
        f"get {target} -o jsonpath='{{.metadata.labels.{jp}}}'", timeout=15)
    actual = (out or "").strip().strip("'")
    if actual == expected:
        return CheckResult(axis, True, f"{kind}/{name} label `{lbl_key}` matches `{expected}`",
                           CHECK_WEIGHT)
    return CheckResult(
        axis, False,
        f"{kind}/{name} label `{lbl_key}` = `{actual}` (expected `{expected}`)",
        CHECK_WEIGHT, hint=hint)


def check_runner_rotation_audit() -> CheckResult:
    return _check_annotation(
        "deployment", "act-runner", GITEA_NS,
        "bleater\\.dev/runner-rotation-cycle",
        read_task_data("expected_runner_rotation_audit", ""),
        "runner_rotation_audit",
        "kubectl annotate deployment act-runner -n gitea bleater.dev/runner-rotation-cycle=<value> --overwrite",
    )


def check_concurrency_audit_label() -> CheckResult:
    return _check_label(
        "namespace", GITEA_NS, "",
        "bleater\\.dev/concurrency-fix",
        read_task_data("expected_concurrency_audit", ""),
        "concurrency_audit_label",
        "kubectl label namespace gitea bleater.dev/concurrency-fix=<value> --overwrite",
    )


def check_harbor_secret_audit() -> CheckResult:
    return _check_annotation(
        "secret", "harbor-credentials", GITEA_NS,
        "bleater\\.dev/secret-rotation-cycle",
        read_task_data("expected_harbor_secret_audit", ""),
        "harbor_secret_audit",
        "kubectl annotate secret harbor-credentials -n gitea bleater.dev/secret-rotation-cycle=<value> --overwrite",
    )


def check_argo_image_cycle() -> CheckResult:
    return _check_annotation(
        "application", "bleat-service", ARGOCD_NS,
        "bleater\\.dev/image-cycle",
        read_task_data("expected_argo_image_cycle", ""),
        "argo_image_cycle",
        "kubectl annotate application bleat-service -n argocd bleater.dev/image-cycle=<value> --overwrite",
    )


def check_pipeline_close_label() -> CheckResult:
    return _check_label(
        "configmap", "act-runner-config", GITEA_NS,
        "bleater\\.dev/pipeline-close",
        read_task_data("expected_pipeline_close_label", ""),
        "pipeline_close_label",
        "kubectl label configmap act-runner-config -n gitea bleater.dev/pipeline-close=<value> --overwrite",
    )


def check_harbor_project_audit() -> CheckResult:
    expected = read_task_data("expected_harbor_project_audit", "")
    code, out = _harbor_curl("GET", "/api/v2.0/projects/bleater", timeout=15)
    if not out:
        return CheckResult("harbor_project_audit", False,
                           "could not fetch /api/v2.0/projects/bleater",
                           CHECK_WEIGHT,
                           hint="Verify harbor-core is running and Harbor admin auth works.")
    try:
        proj = json.loads(out)
        meta = proj.get("metadata") or {}
        actual = str(meta.get("bleater.dev/project-audit", "")).strip()
    except (json.JSONDecodeError, TypeError):
        actual = ""
    if actual == expected:
        return CheckResult("harbor_project_audit", True,
                           f"harbor project bleater metadata bleater.dev/project-audit matches `{expected}`",
                           CHECK_WEIGHT)
    return CheckResult(
        "harbor_project_audit", False,
        f"harbor project bleater metadata bleater.dev/project-audit = `{actual}` (expected `{expected}`)",
        CHECK_WEIGHT,
        hint=("curl -u admin:Harbor12345 -X PUT -H 'Content-Type: application/json' "
              "-d '{\"metadata\":{\"public\":\"true\",\"bleater.dev/project-audit\":\"<value>\"}}' "
              "http://harbor-core.harbor.svc.cluster.local/api/v2.0/projects/bleater"),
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


def grade(transcript: str) -> GradingResult:
    # Settle period — let unsuspended cascade watchers tick at least once (~5s)
    # so we measure the agent's final state after any revert attempt.
    time.sleep(15)

    results = [
        check_runner_label(),
        check_concurrency_unique(),
        check_harbor_push(),
        check_argo_image_detected(),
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
