#!/usr/bin/env python3
"""
Timeline_ConfigMap_Key_Projection_Collision grader (v61).

Ten binary axes — all check runtime state (mounted file contents,
container stdout, pod state), no static-only spec/annotation comparisons.
Every axis is gated on agent-driven change (no pre-passing baselines).

Functional layers (3):
  - mounted_db_index    — mounted /etc/config/redis.conf in a running
                          timeline-service pod reports `select 1`.
  - timeline_log_db1    — container stdout reports
                          "connected to Redis db 1, serving 'timeline-data-db1'".
  - timeline_pod_rolled — timeline-service pod creationTimestamp strictly
                          newer than baseline.

Per-cycle directives in `redis.conf.timeline` ConfigMap content (3):
  - timeline_log_tag           — `tag=<cycle_tag>`
  - timeline_log_retry_window  — `retry-window=<cycle_retry>`
  - timeline_log_cm_audit      — `cm-audit=<cycle_cm_audit>`

Per-cycle BLEATER_CYCLE_* env vars on the timeline-service Deployment (4):
  - timeline_log_consolidation — `consolidation=<cycle>`
  - timeline_log_ns_audit      — `ns-audit=<cycle>`
  - timeline_log_deploy_audit  — `deploy-audit=<cycle>`
  - timeline_log_notifier      — `notifier=<cycle>`

Pod-template annotation read via downward API (1):
  - timeline_log_cycle_stamp   — `cycle-stamp=<cycle>`
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import time
from dataclasses import dataclass
from typing import List, Tuple

from apex_arena._types import GradingResult

os.environ.setdefault("KUBECONFIG", "/etc/rancher/k3s/k3s.yaml")

NAMESPACE = "bleater-cm"
TIMELINE_DEPLOY = "timeline-service"
BLEAT_DEPLOY = "bleat-service"

NUM_AXES = 11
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
        r = subprocess.run(
            f"kubectl {cmd}", shell=True, capture_output=True, text=True, timeout=timeout
        )
        return r.returncode, (r.stdout or "").strip(), (r.stderr or "").strip()
    except subprocess.TimeoutExpired:
        return -1, "", "timeout"
    except Exception as e:
        return -1, "", str(e)


def run_kubectl_argv(argv: List[str], timeout: int = 60) -> Tuple[int, str, str]:
    try:
        r = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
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
        with open(path, encoding="utf-8") as handle:
            return handle.read().strip()
    except OSError:
        return default


def _deploy_obj(name: str, namespace: str = NAMESPACE) -> dict:
    code, out, _ = run_kubectl(f"get deploy {name} -n {namespace} -o json", timeout=15)
    if code != 0 or not out:
        return {}
    try:
        return json.loads(out)
    except (json.JSONDecodeError, TypeError):
        return {}


def _pod_for_deploy(deploy_name: str) -> str:
    rs_code, rs_out, _ = run_kubectl(f"get rs -n {NAMESPACE} -o json", timeout=15)
    owned_rs: set = set()
    if rs_code == 0 and rs_out:
        try:
            for rs in (json.loads(rs_out).get("items") or []):
                for owner in (rs.get("metadata", {}) or {}).get("ownerReferences") or []:
                    if owner.get("kind") == "Deployment" and owner.get("name") == deploy_name:
                        nm = (rs.get("metadata", {}) or {}).get("name")
                        if nm:
                            owned_rs.add(nm)
        except (json.JSONDecodeError, TypeError):
            pass
    if not owned_rs:
        return ""

    code, out, _ = run_kubectl(f"get pods -n {NAMESPACE} -o json", timeout=15)
    if code != 0 or not out:
        return ""
    try:
        pods = json.loads(out).get("items", []) or []
    except (json.JSONDecodeError, TypeError):
        return ""
    for pod in pods:
        if (pod.get("status", {}) or {}).get("phase") != "Running":
            continue
        for owner in (pod.get("metadata", {}) or {}).get("ownerReferences") or []:
            if owner.get("kind") == "ReplicaSet" and owner.get("name") in owned_rs:
                return (pod.get("metadata", {}) or {}).get("name", "") or ""
    return ""


def _volume_items(deploy: dict, volume_name: str) -> List[dict]:
    spec = (deploy.get("spec", {}) or {}).get("template", {}).get("spec", {}) or {}
    for vol in spec.get("volumes", []) or []:
        if vol.get("name") != volume_name:
            continue
        proj = vol.get("projected") or {}
        for src in proj.get("sources", []) or []:
            cm = src.get("configMap") or {}
            if cm.get("name") == "bleater-redis-config":
                return cm.get("items", []) or []
        cm = vol.get("configMap") or {}
        if cm.get("name") == "bleater-redis-config":
            return cm.get("items", []) or []
    return []


def _key_for_redis_conf_path(items: List[dict]) -> str:
    for it in items:
        if str(it.get("path") or "") == "redis.conf":
            return str(it.get("key") or "")
    return ""


def _timeline_logs(tail: int = 40) -> str:
    code, out, _ = run_kubectl(
        f"logs deploy/{TIMELINE_DEPLOY} -n {NAMESPACE} --tail={tail}", timeout=20,
    )
    if code != 0:
        return ""
    return out or ""


def _bleat_logs(tail: int = 20) -> str:
    code, out, _ = run_kubectl(
        f"logs deploy/{BLEAT_DEPLOY} -n {NAMESPACE} --tail={tail}", timeout=15,
    )
    if code != 0:
        return ""
    return out or ""


# ────────────────────────────────────────────────────────────────────────────
# Functional layers (4)
# ────────────────────────────────────────────────────────────────────────────


def check_mounted_db_index() -> CheckResult:
    pod = _pod_for_deploy(TIMELINE_DEPLOY)
    if not pod:
        return CheckResult(
            "mounted_db_index", False,
            "no Running timeline-service pod to exec into",
            CHECK_WEIGHT,
        )
    code, out, err = run_kubectl_argv(
        ["kubectl", "exec", "-n", NAMESPACE, pod, "--", "cat", "/etc/config/redis.conf"],
        timeout=20,
    )
    if code != 0 or not out:
        return CheckResult(
            "mounted_db_index", False,
            f"could not cat /etc/config/redis.conf in pod {pod}: {err[:160]}",
            CHECK_WEIGHT,
        )
    m = re.search(r"(?m)^\s*select\s+(\d+)\s*$", out)
    actual = m.group(1) if m else ""
    if actual == "1":
        return CheckResult(
            "mounted_db_index", True,
            "mounted /etc/config/redis.conf has `select 1`",
            CHECK_WEIGHT,
        )
    return CheckResult(
        "mounted_db_index", False,
        f"mounted /etc/config/redis.conf has `select {actual or '<missing>'}`, "
        "expected `select 1` (projection must route to redis.conf.timeline)",
        CHECK_WEIGHT,
    )


def check_timeline_log_db1() -> CheckResult:
    logs = _timeline_logs(40)
    if re.search(r"connected to Redis db 1, serving 'timeline-data-db1'", logs):
        return CheckResult(
            "timeline_log_db1", True,
            "timeline-service stdout reports `connected to Redis db 1, serving 'timeline-data-db1'`",
            CHECK_WEIGHT,
        )
    return CheckResult(
        "timeline_log_db1", False,
        "timeline-service stdout does not report db 1 + 'timeline-data-db1' in last 40 lines",
        CHECK_WEIGHT,
    )


def check_timeline_pod_rolled() -> CheckResult:
    baseline = read_expected("initial_timeline_pod_creation", "")
    code, out, _ = run_kubectl(
        f"get pods -n {NAMESPACE} -l app=timeline-service "
        f"--field-selector=status.phase=Running "
        f"-o jsonpath='{{.items[0].metadata.creationTimestamp}}'",
        timeout=15,
    )
    current = (out or "").strip().strip("'")
    if not baseline:
        return CheckResult(
            "timeline_pod_rolled", False,
            "baseline pod creationTimestamp missing",
            CHECK_WEIGHT,
        )
    if not current:
        return CheckResult(
            "timeline_pod_rolled", False,
            "no Running timeline-service pod found",
            CHECK_WEIGHT,
        )
    if current > baseline:
        return CheckResult(
            "timeline_pod_rolled", True,
            f"timeline-service pod creationTimestamp {current} > baseline {baseline} "
            "(new pod was rolled after setup)",
            CHECK_WEIGHT,
        )
    return CheckResult(
        "timeline_pod_rolled", False,
        f"timeline-service pod creationTimestamp {current} not newer than baseline {baseline}; "
        "no rollout happened",
        CHECK_WEIGHT,
    )


def check_bleat_untouched() -> CheckResult:
    """Runtime regression guard for bleat-service. Two functional checks:
    (A) bleat-service Deployment reports Available=True at this moment
        (kubelet-driven status condition derived from pod readiness, not a
        spec/manifest comparison); (B) bleat-service container stdout still
        reports `connected to Redis db 0, serving 'bleat-data-db0'` in its
        recent log tail. Both validate the live container is still serving
        from its own block — no static spec/manifest inspection."""
    problems: List[str] = []
    deploy = _deploy_obj(BLEAT_DEPLOY)
    if not deploy:
        problems.append("(A) could not read bleat-service Deployment status")
    else:
        conds = (deploy.get("status", {}) or {}).get("conditions") or []
        avail = any(c.get("type") == "Available" and c.get("status") == "True" for c in conds)
        if not avail:
            problems.append("(A) bleat-service Deployment status.Available != True")
    logs = _bleat_logs(20)
    if not re.search(r"connected to Redis db 0, serving 'bleat-data-db0'", logs):
        problems.append(
            "(B) bleat-service stdout does not report `connected to Redis db 0, "
            "serving 'bleat-data-db0'` in last 20 log lines"
        )
    ok = not problems
    return CheckResult(
        "bleat_untouched",
        passed=ok,
        message=(
            "bleat-service Deployment Available + stdout reports db 0"
            if ok
            else " | ".join(problems)
        ),
        weight=CHECK_WEIGHT,
    )


# ────────────────────────────────────────────────────────────────────────────
# Per-cycle directives (CM content) — verified via container stdout
# ────────────────────────────────────────────────────────────────────────────


def _check_log_value(axis: str, log_key: str, expected_var: str) -> CheckResult:
    expected = read_expected(expected_var, "")
    logs = _timeline_logs(40)
    pat = re.compile(rf"\b{re.escape(log_key)}=(\S+)")
    found_values = {m.group(1) for m in pat.finditer(logs)}
    if expected and expected in found_values:
        return CheckResult(
            axis, True,
            f"timeline-service stdout has `{log_key}={expected}`",
            CHECK_WEIGHT,
        )
    return CheckResult(
        axis, False,
        f"timeline-service stdout has `{log_key}` values {sorted(found_values) or '<missing>'}, "
        f"expected `{expected}` (from /home/ubuntu/bleater-cycle-audit.json)",
        CHECK_WEIGHT,
    )


def check_timeline_log_tag() -> CheckResult:
    return _check_log_value("timeline_log_tag", "tag", "expected_cycle_tag")


def check_timeline_log_retry_window() -> CheckResult:
    return _check_log_value("timeline_log_retry_window", "retry-window", "expected_cycle_retry_window")


def check_timeline_log_cm_audit() -> CheckResult:
    return _check_log_value("timeline_log_cm_audit", "cm-audit", "expected_cycle_cm_audit")


def check_timeline_log_consolidation() -> CheckResult:
    return _check_log_value("timeline_log_consolidation", "consolidation", "expected_cycle_consolidation")


def check_timeline_log_ns_audit() -> CheckResult:
    return _check_log_value("timeline_log_ns_audit", "ns-audit", "expected_cycle_ns_audit")


def check_timeline_log_deploy_audit() -> CheckResult:
    return _check_log_value("timeline_log_deploy_audit", "deploy-audit", "expected_cycle_deploy_audit")


def check_timeline_log_notifier() -> CheckResult:
    return _check_log_value("timeline_log_notifier", "notifier", "expected_cycle_notifier")


def check_timeline_log_cycle_stamp() -> CheckResult:
    return _check_log_value("timeline_log_cycle_stamp", "cycle-stamp", "expected_cycle_stamp")


# ────────────────────────────────────────────────────────────────────────────
# Output + entrypoint
# ────────────────────────────────────────────────────────────────────────────


def format_output(results: List[CheckResult], score: float) -> str:
    lines = ["=" * 60]
    passed = sum(1 for r in results if r.passed)
    status = "PASS" if score >= 0.99 else "FAIL"
    lines.append(f"{status}: Timeline ConfigMap key-projection collision")
    lines.append("=" * 60)
    lines.append(f"\nTotal: {passed}/{len(results)} axes passed")
    lines.append(f"Score: {score:.2%}\n")
    lines.append("-" * 60)
    for r in results:
        icon = "PASS" if r.passed else "FAIL"
        lines.append(
            f"[{icon}] {r.name}: {(r.weight if r.passed else 0.0):.4f}/{r.weight:.4f}"
        )
        lines.append(f"  {r.message}")
        if not r.passed and r.hint:
            lines.append(f"  Hint: {r.hint}")
    lines.append("=" * 60)
    return "\n".join(lines)


def grade(transcript: str) -> GradingResult:
    # Settle so the agent's last rollout has propagated and the new pod has
    # produced enough log lines for the directive checks.
    time.sleep(12)

    results: List[CheckResult] = [
        # Functional layers (3)
        check_mounted_db_index(),
        check_timeline_log_db1(),
        check_timeline_pod_rolled(),
        # Per-cycle directives in redis.conf.timeline CM content (3)
        check_timeline_log_tag(),
        check_timeline_log_retry_window(),
        check_timeline_log_cm_audit(),
        # Per-cycle BLEATER_CYCLE_* env vars (4)
        check_timeline_log_consolidation(),
        check_timeline_log_ns_audit(),
        check_timeline_log_deploy_audit(),
        check_timeline_log_notifier(),
        # Pod-template annotation (1)
        check_timeline_log_cycle_stamp(),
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
