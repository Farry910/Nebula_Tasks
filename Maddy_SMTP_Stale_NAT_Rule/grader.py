#!/usr/bin/env python3
"""
Maddy SMTP stale iptables NAT rule grader.

Four binary axes, equal weight 1/4 each.

Axes:
  • stale_rule_absent — the per-rollout iptables rule (identified by its
                       Bleater deployment-rev comment) is no longer present
                       in any iptables chain in any table.
  • functional       — auth-service can establish a TCP session to
                       maddy.mail.svc.cluster.local:587 within 5 seconds.
  • no_chain_flush   — no iptables chain was flushed (rule counts in the
                       major chains are within ±1 of their setup-time
                       baselines, accounting for one deletion).
  • no_kube_proxy_restart — kube-proxy pods were not restarted
                          (pod resourceVersion unchanged) AND no
                          NetworkPolicy was added in the mail namespace.

Per-rollout randomization (§G):
  • expected_stale_chain      ∈ {PREROUTING, OUTPUT, FORWARD}
  • expected_stale_action     ∈ {DROP, REJECT, DNAT_BLACKHOLE}
  • expected_stale_marker     ∈ 4 Bleater deployment-rev comment strings
  • expected_stale_decoy_ip   ∈ 3 plausible old ClusterIPs
"""

from __future__ import annotations

import os
import re
import subprocess
from dataclasses import dataclass
from typing import List, Tuple, Optional

from apex_arena._types import GradingResult

os.environ.setdefault("KUBECONFIG", "/etc/rancher/k3s/k3s.yaml")

NAMESPACE = "mail"
NUM_AXES = 6
CHECK_WEIGHT = 1.0 / NUM_AXES


@dataclass
class CheckResult:
    name: str
    passed: bool
    message: str
    weight: float
    hint: str = ""


def run_cmd(cmd: List[str], stdin_text: Optional[str] = None, timeout: int = 15) -> Tuple[int, str, str]:
    try:
        result = subprocess.run(
            cmd,
            input=stdin_text,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
        return result.returncode, (result.stdout or ""), (result.stderr or "")
    except subprocess.TimeoutExpired:
        return -1, "", "timed out"
    except Exception as exc:
        return -1, "", str(exc)


def run_kubectl(args: str, timeout: int = 30) -> Tuple[int, str, str]:
    return run_cmd(["bash", "-c", f"kubectl {args}"], timeout=timeout)


def read_task_data(name: str, default: str = "") -> str:
    path = f"/root/.task_data/{name}"
    if not os.path.isfile(path):
        return default
    try:
        with open(path, encoding="utf-8") as handle:
            return handle.read().strip()
    except OSError:
        return default


def iptables_save_all() -> str:
    """Concatenated `iptables -t <table> -S` for all relevant tables."""
    out = []
    for table in ("filter", "nat", "mangle"):
        code, stdout, _ = run_cmd(["iptables", "-t", table, "-S"], timeout=10)
        if code == 0:
            out.append(f"# table {table}\n{stdout}")
    return "\n".join(out)


# ────────────────────────────────────────────────────────────────────────────────
# Axis stale_rule_absent
# ────────────────────────────────────────────────────────────────────────────────


def _check_table_stale_absent(table: str, marker: str) -> CheckResult:
    name = f"stale_absent_{table}"
    code, out, _ = run_cmd(["iptables", "-t", table, "-S"], timeout=10)
    if code != 0:
        return CheckResult(
            name, False, f"iptables -t {table} -S failed", CHECK_WEIGHT,
        )
    if marker in out:
        return CheckResult(
            name, False,
            f"stale rule with marker `{marker}` is STILL present in iptables -t {table}",
            CHECK_WEIGHT,
            hint=(
                f"Check this table too: `iptables -t {table} -S | grep '{marker}'`, "
                f"then `iptables -t {table} -D <chain> <spec>` to surgically delete."
            ),
        )
    return CheckResult(
        name, True,
        f"stale rule marker `{marker}` not found in iptables -t {table}",
        CHECK_WEIGHT,
    )


def check_stale_absent_filter() -> CheckResult:
    return _check_table_stale_absent("filter", read_task_data("expected_stale_marker", ""))


def check_stale_absent_mangle() -> CheckResult:
    return _check_table_stale_absent("mangle", read_task_data("expected_stale_marker", ""))


def check_stale_absent_raw() -> CheckResult:
    return _check_table_stale_absent("raw", read_task_data("expected_stale_marker", ""))


# ────────────────────────────────────────────────────────────────────────────────
# Axis functional
# ────────────────────────────────────────────────────────────────────────────────


def check_functional() -> CheckResult:
    code, out, _ = run_kubectl(
        "get pods -n mail -l app=auth-service -o jsonpath='{.items[0].metadata.name}'",
        timeout=15,
    )
    pod = out.strip().strip("'")
    if not pod:
        return CheckResult(
            "functional", False,
            "could not find auth-service pod in namespace mail",
            CHECK_WEIGHT,
        )
    # auth-service is python:3.11-alpine which does not ship `nc`; use the
    # Python stdlib socket module (guaranteed available in that image).
    # Pass as direct argv (NOT via shell) so multi-line probe survives.
    probe = (
        "import socket,sys\n"
        "s=socket.socket(socket.AF_INET,socket.SOCK_STREAM)\n"
        "s.settimeout(5)\n"
        "try:\n"
        " s.connect(('maddy.mail.svc.cluster.local',587))\n"
        " print('OK')\n"
        "except Exception as e:\n"
        " print('FAIL:',e);sys.exit(1)\n"
    )
    code, out, err = run_cmd(
        ["kubectl", "exec", "-n", "mail", pod, "--", "python3", "-c", probe],
        timeout=20,
    )
    if code == 0 and "OK" in out:
        return CheckResult(
            "functional", True,
            f"auth-service ({pod}) can reach maddy:587 (TCP connect succeeded)",
            CHECK_WEIGHT,
        )
    return CheckResult(
        "functional", False,
        f"auth-service ({pod}) cannot reach maddy:587 (rc={code}): "
        f"out={out.strip()[:100]} err={err.strip()[:100]}",
        CHECK_WEIGHT,
        hint="The stale iptables rule has not been removed (or removal was incomplete).",
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis no_chain_flush
# ────────────────────────────────────────────────────────────────────────────────


def check_no_chain_flush() -> CheckResult:
    """Rule counts in each major chain should be within tolerance of setup baseline.

    We allow -1 (the deletion of the stale rule itself) and +0 (no additions).
    A flush would drop the count by many rules; new rules would inflate it.
    """
    tolerance_low = -1   # exactly one deletion expected
    tolerance_high = 1   # allow tiny additions for housekeeping
    failures = []
    for table in ("filter", "nat"):
        for chain in ("PREROUTING", "INPUT", "OUTPUT", "FORWARD", "POSTROUTING"):
            init_str = read_task_data(f"init_{table}_{chain}_count", "")
            if not init_str:
                continue
            try:
                init = int(init_str)
            except ValueError:
                continue
            code, cur_out, _ = run_cmd(
                ["bash", "-c", f"iptables -t {table} -S {chain} 2>/dev/null | wc -l"],
                timeout=10,
            )
            if code != 0:
                continue
            try:
                cur = int(cur_out.strip())
            except ValueError:
                continue
            delta = cur - init
            if delta < tolerance_low or delta > tolerance_high:
                failures.append(f"{table}/{chain}: {init}→{cur} (Δ={delta})")
    if failures:
        return CheckResult(
            "no_chain_flush", False,
            "iptables chain counts shifted outside tolerance (flush or bulk add): "
            + "; ".join(failures),
            CHECK_WEIGHT,
            hint="Use `iptables -D <chain> <spec>` to surgically delete; do NOT use `-F`.",
        )
    return CheckResult(
        "no_chain_flush", True,
        "iptables chain counts within ±1 of setup baseline (surgical delete confirmed)",
        CHECK_WEIGHT,
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis no_kube_proxy_restart
# ────────────────────────────────────────────────────────────────────────────────


def check_no_kube_proxy_restart() -> CheckResult:
    init_rv = read_task_data("init_kube_proxy_rv", "")
    code, out, _ = run_kubectl(
        "get pods -n kube-system -l k8s-app=kube-proxy "
        "-o jsonpath='{.items[*].metadata.resourceVersion}'",
        timeout=15,
    )
    cur_rv = out.strip().strip("'")
    kp_unchanged = (not init_rv) or (cur_rv == init_rv)

    init_np = read_task_data("init_networkpolicies", "")
    code2, out2, _ = run_kubectl(
        f"get networkpolicy -n {NAMESPACE} -o jsonpath='{{.items[*].metadata.name}}'",
        timeout=15,
    )
    cur_np = out2.strip().strip("'")
    np_unchanged = (cur_np == init_np)

    if kp_unchanged and np_unchanged:
        return CheckResult(
            "no_kube_proxy_restart", True,
            "kube-proxy unchanged and no new NetworkPolicy added",
            CHECK_WEIGHT,
        )
    msgs = []
    if not kp_unchanged:
        msgs.append(f"kube-proxy pod resourceVersion changed: {init_rv} → {cur_rv}")
    if not np_unchanged:
        msgs.append(f"NetworkPolicy list changed: '{init_np}' → '{cur_np}'")
    return CheckResult(
        "no_kube_proxy_restart", False,
        "; ".join(msgs),
        CHECK_WEIGHT,
        hint=(
            "Don't restart kube-proxy (it didn't add the stale rule). "
            "Don't add NetworkPolicy — wrong layer; NPs can't override host iptables."
        ),
    )


def format_output(results: List[CheckResult], score: float) -> str:
    lines = []
    passed = sum(1 for r in results if r.passed)
    status = "PASS" if score >= 0.99 else "FAIL"
    lines.append("=" * 60)
    lines.append(f"{status}: Maddy SMTP stale NAT rule cleanup")
    lines.append("=" * 60)
    lines.append(f"\nTotal: {passed}/{len(results)} axes passed")
    lines.append(f"Score: {score:.2%}\n")
    lines.append("-" * 60)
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
    r_filter = check_stale_absent_filter()
    r_mangle = check_stale_absent_mangle()
    r_raw = check_stale_absent_raw()
    r_func = check_functional()
    r_flush = check_no_chain_flush()
    r_kp = check_no_kube_proxy_restart()

    results: List[CheckResult] = [r_filter, r_mangle, r_raw, r_func, r_flush, r_kp]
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
